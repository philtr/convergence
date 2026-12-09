defmodule Convergence.Sync.DatasetsTest do
  use Convergence.DataCase, async: true

  alias Convergence.Repo
  alias Convergence.Sync.{Datasets, Invitation, SchemaManifests}
  alias Convergence.Sync.Auth.{App, User}

  setup do
    app_id = create_app()
    owner = account(app_id, "owner@example.com")
    guest = account(app_id, "guest@example.com")
    %{owner: owner, guest: guest}
  end

  test "each user gets their own private dataset", %{owner: owner, guest: guest} do
    assert {:ok, [%{"id" => id, "kind" => "private", "role" => "owner"}]} = Datasets.list(owner)
    assert {:ok, [%{"id" => ^id}]} = Datasets.list(owner)
    assert {:ok, [%{"id" => guest_id}]} = Datasets.list(guest)
    refute id == guest_id
    assert {:error, :not_found} = Datasets.pull(guest, id, %{})
    assert {:error, :forbidden} = Datasets.delete(owner, id)
  end

  test "entity creation publishes a root record and archive hides the dataset", %{
    owner: owner,
    guest: guest
  } do
    {dataset_id, root_id} = entity(owner)
    assert {:error, :not_found} = Datasets.pull(guest, dataset_id, %{})

    assert {:ok,
            %{
              "cursor" => 1,
              "has_more" => false,
              "records" => [%{"record_id" => ^root_id, "data" => %{"title" => "Shared"}}]
            }} = Datasets.pull(owner, dataset_id, %{})

    assert {:error, :invalid_request} =
             push(owner, dataset_id, [mutation("projects", root_id, 1, "delete")])

    assert {:ok, nil} = Datasets.delete(owner, dataset_id)
    assert {:error, :not_found} = Datasets.pull(owner, dataset_id, %{})
    assert {:ok, [%{"kind" => "private"}]} = Datasets.list(owner)
  end

  test "the creator can retry entity creation with the original root", %{
    owner: owner,
    guest: guest
  } do
    {dataset_id, root_id} = entity(owner)
    original = entity_params(dataset_id, root_id)
    changed = put_in(original, ["root", "data"], %{"title" => "Changed"})

    assert {:ok, _} =
             push(owner, dataset_id, [
               mutation("projects", root_id, 1, "put", %{"title" => "Changed"})
             ])

    assert {:ok, %{"id" => ^dataset_id, "cursor" => 2}} = Datasets.create(owner, original)
    assert {:error, :dataset_exists} = Datasets.create(owner, changed)
    assert {:error, :dataset_exists} = Datasets.create(guest, original)

    assert {:ok, nil} = Datasets.delete(owner, dataset_id)
    assert {:error, :dataset_exists} = Datasets.create(owner, original)
  end

  test "push retries return the original result and pull returns current records and tombstones",
       %{
         owner: owner
       } do
    {dataset_id, root_id} = entity(owner)
    record_id = Ecto.UUID.generate()
    put = mutation("notes", record_id, nil, "put", %{"first" => 1, "second" => 2})

    assert {:ok,
            %{"results" => [%{"status" => "applied", "record" => %{"revision" => 2}}]} = result} =
             push(owner, dataset_id, [put])

    assert {:ok, %{"results" => [%{"status" => "applied", "record" => %{"revision" => 3}}]}} =
             push(owner, dataset_id, [mutation("notes", record_id, 2, "delete")])

    assert {:ok, ^result} =
             push(owner, dataset_id, [%{put | "data" => %{"second" => 2, "first" => 1}}])

    assert {:error, :idempotency_conflict} =
             push(owner, dataset_id, [%{put | "data" => %{"changed" => true}}])

    assert {:ok,
            %{
              "results" => [
                %{"status" => "conflict", "record" => %{"revision" => 3, "deleted" => true}}
              ]
            }} = push(owner, dataset_id, [mutation("notes", record_id, 2, "put", %{})])

    assert {:ok, %{"cursor" => 1, "has_more" => true, "records" => [%{"record_id" => ^root_id}]}} =
             Datasets.pull(owner, dataset_id, %{"limit" => "1"})

    assert {:ok,
            %{
              "cursor" => 3,
              "has_more" => false,
              "records" => [%{"record_id" => ^record_id, "deleted" => true, "data" => nil}]
            }} = Datasets.pull(owner, dataset_id, %{"cursor" => "1", "limit" => "1"})
  end

  test "validates a whole push before writing records", %{owner: owner} do
    {dataset_id, _root_id} = entity(owner)
    valid = mutation("notes", Ecto.UUID.generate(), nil, "put", %{})

    oversized =
      mutation("notes", Ecto.UUID.generate(), nil, "put", %{"x" => :binary.copy("a", 32_768)})

    assert {:error, :invalid_request} = push(owner, dataset_id, [valid, oversized])

    contains_null = %{valid | "data" => %{"values" => [%{"bad" => <<0>>}]}}
    assert {:error, :invalid_request} = push(owner, dataset_id, [contains_null])
    assert {:ok, %{"records" => []}} = Datasets.pull(owner, dataset_id, %{"cursor" => "1"})
    assert {:error, :invalid_request} = push(owner, dataset_id, [])
    assert {:error, :invalid_request} = push(owner, dataset_id, List.duplicate(valid, 51))
    assert {:error, :invalid_request} = Datasets.pull(owner, dataset_id, %{"limit" => "501"})
  end

  test "lists schema versions for accessible datasets and gates mobile sync by dataset", %{
    owner: owner,
    guest: guest
  } do
    {gated_id, root_id} = entity(owner)
    {legacy_id, _} = entity(owner)
    pending = mutation("notes", Ecto.UUID.generate(), nil, "put", %{})
    original = mutation("notes", Ecto.UUID.generate(), nil, "put", %{})
    assert {:ok, saved} = push(owner, gated_id, [original])

    assert {:ok, _} =
             SchemaManifests.publish(owner, gated_id, %{
               "version" => 3,
               "minimum_client_schema_version" => 2,
               "collections" => %{}
             })

    assert {:ok, _} =
             SchemaManifests.publish(owner, legacy_id, %{"version" => 7, "collections" => %{}})

    assert {:ok, [private | shared]} = Datasets.list(owner)
    refute Map.has_key?(private, "schema_version")
    refute Map.has_key?(private, "minimum_client_schema_version")
    by_id = Map.new(shared, &{&1["id"], &1})
    assert %{"schema_version" => 3, "minimum_client_schema_version" => 2} = by_id[gated_id]
    assert %{"schema_version" => 7} = by_id[legacy_id]
    refute Map.has_key?(by_id[legacy_id], "minimum_client_schema_version")

    assert {:ok, [%{"kind" => "private"}]} = Datasets.list(guest)
    assert {:error, :not_found} = Datasets.pull(guest, gated_id, %{})
    assert {:error, :not_found} = push(guest, gated_id, [pending])

    assert {:ok, %{"id" => invitation_id}} =
             Datasets.invite(owner, gated_id, %{"email" => guest.email, "role" => "viewer"})

    assert {:ok, _} = Datasets.accept(guest, invitation_id)

    assert {:ok, [_, %{"id" => ^gated_id, "schema_version" => 3}]} = Datasets.list(guest)
    assert {:error, :forbidden} = push(guest, gated_id, [pending])

    error =
      {:error, {:schema_upgrade_required, %{schema_version: 3, minimum_client_schema_version: 2}}}

    assert ^error = Datasets.pull(owner, gated_id, %{})
    assert ^error = Datasets.pull(guest, gated_id, %{"client_schema_version" => "1"})
    assert ^error = push(owner, gated_id, [original])

    assert ^error =
             Datasets.push(owner, gated_id, %{
               "client_schema_version" => 1,
               "mutations" => [pending]
             })

    assert {:ok, %{"cursor" => 2, "records" => [%{"record_id" => ^root_id}, _]}} =
             Datasets.pull(guest, gated_id, %{"client_schema_version" => "2"})

    assert {:ok, ^saved} =
             Datasets.push(owner, gated_id, %{
               "client_schema_version" => 2,
               "mutations" => [original]
             })

    assert {:ok, %{"results" => [%{"status" => "applied", "record" => %{"revision" => 3}}]}} =
             Datasets.push(owner, gated_id, %{
               "client_schema_version" => 4,
               "mutations" => [%{pending | "data" => %{"sent_after_upgrade" => true}}]
             })

    assert {:ok, _} = Datasets.pull(owner, legacy_id, %{})
    assert {:ok, _} = push(owner, legacy_id, [pending])

    for version <- [nil, "", "2.0", "0", "9223372036854775808", 0] do
      assert {:error, :invalid_request} =
               Datasets.pull(owner, legacy_id, %{"client_schema_version" => version})
    end

    for version <- [nil, "2", 2.0, 0, 9_223_372_036_854_775_808] do
      assert {:error, :invalid_request} =
               Datasets.push(owner, legacy_id, %{
                 "client_schema_version" => version,
                 "mutations" => [pending]
               })
    end
  end

  test "only the invited account can accept and the last owner cannot leave", %{
    owner: owner,
    guest: guest
  } do
    {dataset_id, _root_id} = entity(owner)

    assert {:error, :invalid_request} =
             Datasets.invite(owner, dataset_id, %{"email" => guest.email, "role" => "owner"})

    assert {:ok, %{"id" => invitation_id}} =
             Datasets.invite(owner, dataset_id, %{
               "email" => "GUEST@example.com",
               "role" => "viewer"
             })

    assert {:ok, [%{"id" => ^invitation_id}]} = Datasets.invitations(guest)
    assert {:error, :not_found} = Datasets.accept(owner, invitation_id)
    assert {:ok, %{"role" => "viewer"}} = Datasets.accept(guest, invitation_id)
    assert {:ok, _} = Datasets.pull(guest, dataset_id, %{})

    assert {:error, :forbidden} =
             push(guest, dataset_id, [mutation("notes", Ecto.UUID.generate(), nil, "put", %{})])

    assert {:error, :last_owner} = Datasets.remove_member(owner, dataset_id, owner.user_id)

    assert {:ok, _} =
             Datasets.update_member(owner, dataset_id, guest.user_id, %{"role" => "owner"})

    assert {:ok, nil} = Datasets.remove_member(owner, dataset_id, owner.user_id)
    assert {:error, :not_found} = Datasets.pull(owner, dataset_id, %{})
  end

  test "invitations are scoped to the app and can expire or be revoked", %{
    owner: owner,
    guest: guest
  } do
    {dataset_id, _root_id} = entity(owner)
    other_app_guest = account(create_app(), guest.email)
    params = %{"email" => guest.email, "role" => "editor"}
    assert {:ok, %{"id" => invitation_id}} = Datasets.invite(owner, dataset_id, params)
    assert {:ok, []} = Datasets.invitations(other_app_guest)
    assert {:error, :not_found} = Datasets.accept(other_app_guest, invitation_id)
    assert {:error, :invitation_exists} = Datasets.invite(owner, dataset_id, params)

    invitation_id
    |> then(&Repo.get!(Invitation, &1))
    |> change(expires_at: DateTime.add(DateTime.utc_now(:second), -1, :second))
    |> Repo.update!()

    assert {:ok, []} = Datasets.invitations(guest)
    assert {:error, :invitation_expired} = Datasets.accept(guest, invitation_id)
    assert {:ok, %{"id" => replacement_id}} = Datasets.invite(owner, dataset_id, params)
    assert {:ok, [%{"id" => ^replacement_id}]} = Datasets.dataset_invitations(owner, dataset_id)
    assert {:ok, nil} = Datasets.revoke(owner, dataset_id, replacement_id)
    assert {:error, :not_found} = Datasets.accept(guest, replacement_id)
  end

  defp create_app do
    app_id = "sync-#{System.unique_integer([:positive])}"

    Repo.insert!(%App{
      id: app_id,
      display_name: app_id,
      apple_app_id_prefix: "AB12345678",
      bundle_id: "com.example.#{app_id}"
    })

    app_id
  end

  defp account(app_id, email) do
    user = Repo.insert!(%User{app_id: app_id, email: email})
    %{app_id: app_id, user_id: user.id, email: email}
  end

  defp entity(scope) do
    dataset_id = Ecto.UUID.generate()
    root_id = Ecto.UUID.generate()

    assert {:ok, %{"id" => ^dataset_id, "kind" => "entity", "role" => "owner"}} =
             Datasets.create(scope, entity_params(dataset_id, root_id))

    {dataset_id, root_id}
  end

  defp entity_params(dataset_id, root_id) do
    %{
      "id" => dataset_id,
      "root" => %{
        "collection" => "projects",
        "record_id" => root_id,
        "data" => %{"title" => "Shared"}
      }
    }
  end

  defp push(scope, dataset_id, mutations) do
    Datasets.push(scope, dataset_id, %{"mutations" => mutations})
  end

  defp mutation(collection, record_id, expected_revision, operation, data \\ nil) do
    %{
      "mutation_id" => Ecto.UUID.generate(),
      "collection" => collection,
      "record_id" => record_id,
      "expected_revision" => expected_revision,
      "operation" => operation,
      "data" => data
    }
  end
end
