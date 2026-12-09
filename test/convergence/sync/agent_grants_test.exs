defmodule Convergence.Sync.AgentGrantsTest do
  use Convergence.DataCase, async: true

  alias Convergence.Repo
  alias Convergence.Sync.{AgentGrant, AgentGrants, Datasets, SchemaManifests}
  alias Convergence.Sync.Auth.{App, User}

  setup do
    app_id = create_app()
    owner = account(app_id, "owner@example.com")
    guest = account(app_id, "guest@example.com")
    {dataset_id, root_id} = entity(owner)
    %{owner: owner, guest: guest, dataset_id: dataset_id, root_id: root_id}
  end

  test "owners see grant metadata and receive the token only at creation", %{
    owner: owner,
    guest: guest,
    dataset_id: dataset_id
  } do
    add_member(owner, guest, dataset_id, "editor")

    assert {:error, :forbidden} = issue(guest, dataset_id)
    assert {:error, :forbidden} = AgentGrants.list(guest, dataset_id)

    other_app = account(create_app(), owner.email)
    assert {:error, :not_found} = issue(other_app, dataset_id)

    for attrs <- [
          %{"name" => "  "},
          %{"name" => "name\0"},
          %{"expires_in_days" => 0},
          %{"expires_in_days" => 91},
          %{"allow_delete" => "true"}
        ] do
      assert {:error, :invalid_request} = issue(owner, dataset_id, attrs)
    end

    assert {:ok,
            %{id: id, token: token, name: "Worker", allow_delete: false, expires_at: expires}} =
             issue(owner, dataset_id)

    assert DateTime.diff(expires, DateTime.utc_now(:second), :day) in 29..30
    assert Repo.get!(AgentGrant, id).token_hash == :crypto.hash(:sha256, token)

    assert {:ok, [%{id: ^id, last_used_at: nil} = listed]} = AgentGrants.list(owner, dataset_id)
    refute Map.has_key?(listed, :token)
    refute Map.has_key?(listed, :token_hash)
    assert {:error, :unauthorized} = AgentGrants.authenticate("unknown")
    assert {:ok, %AgentGrant{id: ^id}} = AgentGrants.authenticate(token)
    assert {:ok, [%{id: ^id, last_used_at: %DateTime{}}]} = AgentGrants.list(owner, dataset_id)

    assert {:ok, [%{"id" => private_id} | _]} = Datasets.list(owner)
    assert {:ok, %{id: private_grant_id}} = issue(owner, private_id)
    assert {:error, :not_found} = AgentGrants.revoke(owner, dataset_id, private_grant_id)
    assert {:error, :not_found} = AgentGrants.audit(owner, dataset_id, private_grant_id, %{})
  end

  test "agent reads and writes are tied to one dataset and delete is opt-in", %{
    owner: owner,
    dataset_id: dataset_id,
    root_id: root_id
  } do
    {_, grant} = issued(owner, dataset_id)
    {_, other_root_id} = entity(owner)
    assert {:ok, %{"records" => [%{"record_id" => ^root_id}]}} = AgentGrants.pull(grant, %{})
    assert {:ok, %{"record_id" => ^root_id}} = AgentGrants.fetch(grant, "projects", root_id)
    assert {:error, :not_found} = AgentGrants.fetch(grant, "projects", other_root_id)
    assert {:error, :invalid_request} = AgentGrants.fetch(grant, "", root_id)

    record = Ecto.UUID.generate()
    put = mutation(record)
    assert {:ok, %{"results" => [%{"status" => "applied"}]}} = push(grant, [put])

    delete = %{
      mutation(record)
      | "operation" => "delete",
        "expected_revision" => 2,
        "data" => nil
    }

    assert {:error, :forbidden} = push(grant, [mutation(Ecto.UUID.generate()), delete])
    assert {:ok, %{"records" => []}} = AgentGrants.pull(grant, %{"cursor" => 2})

    {%{id: deleting_grant_id}, deleting_grant} =
      issued(owner, dataset_id, %{"allow_delete" => true})

    assert {:ok, %{"results" => [%{"status" => "applied"}]}} = push(deleting_grant, [delete])

    assert {:ok, %{"record_id" => ^record, "deleted" => true}} =
             AgentGrants.fetch(deleting_grant, "notes", record)

    root_delete = %{
      delete
      | "mutation_id" => Ecto.UUID.generate(),
        "collection" => "projects",
        "record_id" => root_id,
        "expected_revision" => 1
    }

    assert {:error, :invalid_request} = push(deleting_grant, [root_delete])

    assert {:ok, %{entries: [%{operation: "delete", record_id: ^record, revision: 3}]}} =
             AgentGrants.audit(owner, dataset_id, deleting_grant_id, %{})
  end

  test "applied changes are audited and mutation IDs are scoped to the grant", %{
    owner: owner,
    guest: guest,
    dataset_id: dataset_id
  } do
    {%{id: id}, grant} = issued(owner, dataset_id)
    {_, second_grant} = issued(owner, dataset_id)
    first_id = Ecto.UUID.generate()
    first = mutation(first_id)
    second = mutation(Ecto.UUID.generate())

    assert {:ok, %{"results" => [%{"status" => "applied"}, %{"status" => "applied"}]} = original} =
             push(grant, [first, second])

    assert {:ok, ^original} = push(grant, [first, second])

    failed_id = Ecto.UUID.generate()
    changed = %{first | "data" => %{"changed" => true}}
    assert {:error, :idempotency_conflict} = push(grant, [mutation(failed_id), changed])
    assert {:error, :not_found} = AgentGrants.fetch(grant, "notes", failed_id)

    other = %{first | "record_id" => Ecto.UUID.generate()}
    assert {:ok, %{"results" => [%{"status" => "applied"}]}} = push(second_grant, [other])

    assert {:ok, %{"results" => [%{"status" => "applied"}]}} =
             Datasets.push(owner, dataset_id, %{
               "mutations" => [%{first | "record_id" => Ecto.UUID.generate()}]
             })

    assert {:ok, %{"results" => [%{"status" => "conflict"}]}} =
             push(grant, [mutation(first_id)])

    assert {:error, :not_found} = AgentGrants.audit(guest, dataset_id, id, %{})
    assert {:ok, nil} = AgentGrants.revoke(owner, dataset_id, id)

    assert {:ok, %{entries: [%{revision: 3}], has_more: true, next_cursor: 3}} =
             AgentGrants.audit(owner, dataset_id, id, %{"limit" => "1"})

    assert {:ok,
            %{
              entries: [
                %{
                  grant_id: ^id,
                  grant_name: "Worker",
                  applied_at: %DateTime{},
                  operation: "put",
                  collection: "notes",
                  record_id: ^first_id,
                  revision: 2
                } = entry
              ],
              has_more: false,
              next_cursor: nil
            }} = AgentGrants.audit(owner, dataset_id, id, %{"cursor" => "3"})

    refute Map.has_key?(entry, :result)
    refute Map.has_key?(entry, :data)
  end

  test "manifests are versioned per dataset and available through active grants", %{
    owner: owner,
    guest: guest,
    dataset_id: dataset_id
  } do
    {other_id, _} = entity(owner)
    {_, other_grant} = issued(owner, other_id)
    {%{id: id}, grant} = issued(owner, dataset_id)
    add_member(owner, guest, dataset_id, "editor")
    initial = manifest()

    assert {:ok, nil} = SchemaManifests.get(owner, dataset_id)
    assert {:ok, %{"manifest" => nil}} = AgentGrants.describe_schema(grant, nil)
    assert {:error, :not_found} = AgentGrants.describe_schema(grant, "notes")
    assert {:error, :forbidden} = SchemaManifests.get(guest, dataset_id)
    assert {:error, :forbidden} = SchemaManifests.publish(guest, dataset_id, initial)

    foreign_owner = account(create_app(), owner.email)
    assert {:error, :not_found} = SchemaManifests.publish(foreign_owner, dataset_id, initial)
    assert {:ok, ^initial} = SchemaManifests.publish(owner, dataset_id, initial)
    assert {:ok, ^initial} = SchemaManifests.publish(owner, dataset_id, initial)
    assert {:ok, ^initial} = SchemaManifests.get(owner, dataset_id)
    assert {:ok, %{"manifest" => ^initial}} = AgentGrants.describe_schema(grant, nil)
    assert {:error, :not_found} = AgentGrants.describe_schema(grant, "missing")
    assert {:ok, %{"manifest" => nil}} = AgentGrants.describe_schema(other_grant, nil)

    other =
      put_in(initial["collections"]["projects"], %{
        "description" => "Projects",
        "schema" => %{"type" => "object"}
      })

    assert {:error, :schema_version_conflict} = SchemaManifests.publish(owner, dataset_id, other)

    replacement = %{other | "version" => 2}
    assert {:ok, ^replacement} = SchemaManifests.publish(owner, dataset_id, replacement)

    assert {:error, :schema_version_conflict} =
             SchemaManifests.publish(owner, dataset_id, initial)

    narrowed = %{initial | "version" => 2}
    assert {:ok, %{"manifest" => ^narrowed}} = AgentGrants.describe_schema(grant, "notes")

    assert {:ok, nil} = AgentGrants.revoke(owner, dataset_id, id)
    assert {:error, :unauthorized} = AgentGrants.describe_schema(grant, nil)
  end

  test "manifest validation keeps malformed and oversized content out of storage", %{
    owner: owner,
    dataset_id: dataset_id
  } do
    initial = manifest()
    collection = initial["collections"]["notes"]

    for {invalid, path} <- [
          {%{initial | "version" => "1"}, "/version"},
          {%{initial | "version" => 9_223_372_036_854_775_808}, "/version"},
          {%{initial | "collections" => []}, "/collections"},
          {%{initial | "collections" => %{" " => collection}}, "/collections"},
          {%{initial | "collections" => Map.new(1..51, &{"notes#{&1}", collection})},
           "/collections"},
          {put_in(initial["collections"]["notes"]["description"], String.duplicate("x", 2_049)),
           "/collections/notes/description"},
          {put_in(initial["collections"]["notes"]["relationship"], %{}),
           "/collections/notes/relationship"},
          {put_in(initial["collections"]["notes"]["schema"], %{"type" => "string"}),
           "/collections/notes/schema/type"},
          {put_in(initial["collections"]["notes"]["example"], %{"title" => 42}),
           "/collections/notes/example/title"},
          {put_in(initial["collections"]["notes"]["example"], %{"title" => "\0"}), ""},
          {put_in(initial["collections"]["notes"]["example"], %{
             "title" => String.duplicate("x", 65_536)
           }), ""}
        ] do
      assert {:error, {:invalid_manifest, %{path: ^path, code: code}}} =
               SchemaManifests.publish(owner, dataset_id, invalid)

      assert is_binary(code)
    end

    assert {:ok, nil} = SchemaManifests.get(owner, dataset_id)
  end

  test "the minimum client schema version is optional and can only increase on a newer manifest",
       %{
         owner: owner,
         dataset_id: dataset_id
       } do
    initial = manifest()
    assert {:ok, ^initial} = SchemaManifests.publish(owner, dataset_id, initial)
    with_floor = Map.put(initial, "minimum_client_schema_version", 1)

    assert {:error, :schema_version_conflict} =
             SchemaManifests.publish(owner, dataset_id, with_floor)

    breaking = %{with_floor | "version" => 3, "minimum_client_schema_version" => 2}
    assert {:ok, ^breaking} = SchemaManifests.publish(owner, dataset_id, breaking)
    assert {:ok, ^breaking} = SchemaManifests.publish(owner, dataset_id, breaking)

    assert {:ok, ^breaking} =
             SchemaManifests.publish(owner, dataset_id, %{initial | "version" => 3})

    higher_floor = %{breaking | "minimum_client_schema_version" => 3}

    assert {:error, :schema_version_conflict} =
             SchemaManifests.publish(owner, dataset_id, higher_floor)

    lowered_floor = %{breaking | "version" => 4, "minimum_client_schema_version" => 1}

    assert {:error, :schema_version_conflict} =
             SchemaManifests.publish(owner, dataset_id, lowered_floor)

    inherited = %{breaking | "version" => 4}

    assert {:ok, ^inherited} =
             SchemaManifests.publish(owner, dataset_id, %{initial | "version" => 4})

    raised = %{higher_floor | "version" => 5}
    assert {:ok, ^raised} = SchemaManifests.publish(owner, dataset_id, raised)

    for floor <- [nil, 0, "3", 3.0, 7] do
      invalid = %{raised | "version" => 6, "minimum_client_schema_version" => floor}

      assert {:error, {:invalid_manifest, %{path: "/minimum_client_schema_version"}}} =
               SchemaManifests.publish(owner, dataset_id, invalid)
    end

    assert {:ok, ^raised} = SchemaManifests.get(owner, dataset_id)

    {_, grant} = issued(owner, dataset_id)
    assert {:ok, %{"manifest" => ^raised}} = AgentGrants.describe_schema(grant, "notes")
    assert {:ok, %{"records" => [_]}} = AgentGrants.pull(grant, %{})

    assert {:ok, %{"results" => [%{"status" => "applied"}]}} =
             push(grant, [mutation(Ecto.UUID.generate())])
  end

  test "retrying the same manifest preserves large exponent-form numbers", %{
    owner: owner,
    dataset_id: dataset_id
  } do
    sample = %{"title" => "Note", "sequence" => 1.0000000000000002e20}
    initial = put_in(manifest()["collections"]["notes"]["example"], sample)

    assert {:ok, ^initial} = SchemaManifests.publish(owner, dataset_id, initial)
    assert {:ok, ^initial} = SchemaManifests.get(owner, dataset_id)
    assert {:ok, ^initial} = SchemaManifests.publish(owner, dataset_id, initial)
  end

  test "manifest JSON depth is bounded even for free-form example data", %{
    owner: owner,
    dataset_id: dataset_id
  } do
    deep = Enum.reduce(1..49, %{}, fn _, child -> %{"nested" => child} end)
    example = %{"title" => "Example note", "nested" => deep}
    invalid = put_in(manifest()["collections"]["notes"]["example"], example)

    assert {:error, {:invalid_manifest, %{path: "", code: "invalid_json"}}} =
             SchemaManifests.publish(owner, dataset_id, invalid)
  end

  test "agent schema checks apply after revision checks and before records and receipts change",
       %{
         owner: owner,
         dataset_id: dataset_id
       } do
    {%{id: grant_id}, grant} = issued(owner, dataset_id)
    {_, deleting_grant} = issued(owner, dataset_id, %{"allow_delete" => true})
    legacy_id = Ecto.UUID.generate()
    legacy = %{mutation(legacy_id) | "data" => %{"before_schema" => true}}
    assert {:ok, %{"results" => [%{"status" => "applied"}]} = original} = push(grant, [legacy])

    assert {:ok, _} = SchemaManifests.publish(owner, dataset_id, manifest())
    assert {:ok, ^original} = push(grant, [legacy])

    stale = %{mutation(legacy_id) | "data" => %{"title" => 42}}
    assert {:ok, %{"results" => [%{"status" => "conflict"}]}} = push(grant, [stale])

    assert {:error, {:schema_validation_failed, %{path: "", code: "unknown_collection"}}} =
             push(grant, [%{mutation(Ecto.UUID.generate()) | "collection" => "other"}])

    valid_id = Ecto.UUID.generate()
    valid = mutation(valid_id)
    invalid = %{mutation(Ecto.UUID.generate()) | "data" => %{"title" => 42}}

    assert {:error,
            {:schema_validation_failed, %{collection: "notes", path: "/title", code: "type"}}} =
             push(grant, [valid, invalid])

    assert {:error, :not_found} = AgentGrants.fetch(grant, "notes", valid_id)

    assert {:ok, %{entries: [%{revision: 2}]}} =
             AgentGrants.audit(owner, dataset_id, grant_id, %{})

    assert {:ok, %{"results" => [%{"status" => "applied", "record" => %{"revision" => 3}}]}} =
             push(grant, [valid])

    record = Ecto.UUID.generate()
    original_data = %{"title" => "Notes", "order" => 1}

    assert {:ok, %{"results" => [%{"status" => "applied", "record" => %{"revision" => 4}}]}} =
             Datasets.push(owner, dataset_id, %{
               "mutations" => [%{mutation(record) | "data" => original_data}]
             })

    update = %{mutation(record) | "expected_revision" => 4, "data" => %{"title" => "New title"}}

    readonly =
      {:error,
       {:schema_validation_failed, %{collection: "notes", path: "/order", code: "readOnly"}}}

    assert ^readonly = push(grant, [update])
    assert ^readonly = push(grant, [put_in(update["data"]["order"], 2)])
    assert ^readonly = push(grant, [%{mutation(Ecto.UUID.generate()) | "data" => original_data}])

    assert {:ok, %{"results" => [%{"status" => "applied", "record" => %{"revision" => 5}}]}} =
             push(grant, [put_in(update["data"]["order"], 1)])

    mobile_data = %{"title" => 42}
    mobile_update = %{mutation(record) | "expected_revision" => 5, "data" => mobile_data}

    assert {:ok,
            %{
              "results" => [
                %{"status" => "applied", "record" => %{"revision" => 6, "data" => ^mobile_data}}
              ]
            }} = Datasets.push(owner, dataset_id, %{"mutations" => [mobile_update]})

    delete = %{
      mutation(legacy_id)
      | "operation" => "delete",
        "expected_revision" => 2,
        "data" => nil
    }

    assert {:error, :forbidden} = push(grant, [delete])
    assert {:ok, %{"results" => [%{"status" => "applied"}]}} = push(deleting_grant, [delete])
  end

  test "revocation, expiry, and archiving invalidate authenticated grants", %{
    owner: owner,
    dataset_id: dataset_id,
    root_id: root_id
  } do
    {%{id: id, token: token}, grant} = issued(owner, dataset_id)
    assert {:ok, nil} = AgentGrants.revoke(owner, dataset_id, id)
    assert {:ok, nil} = AgentGrants.revoke(owner, dataset_id, id)
    assert {:error, :unauthorized} = AgentGrants.authenticate(token)
    assert {:error, :unauthorized} = AgentGrants.pull(grant, %{})

    {%{id: id, token: token}, grant} = issued(owner, dataset_id)

    AgentGrant
    |> Repo.get!(id)
    |> change(expires_at: DateTime.add(DateTime.utc_now(:second), -1, :second))
    |> Repo.update!()

    assert {:error, :unauthorized} = AgentGrants.authenticate(token)
    assert {:error, :unauthorized} = AgentGrants.fetch(grant, "projects", root_id)

    {%{token: token}, grant} = issued(owner, dataset_id)
    assert {:ok, nil} = Datasets.delete(owner, dataset_id)
    assert {:error, :unauthorized} = AgentGrants.authenticate(token)
    assert {:error, :unauthorized} = push(grant, [mutation(Ecto.UUID.generate())])
  end

  test "losing owner access permanently revokes an issuer's grants", %{
    owner: owner,
    guest: guest,
    dataset_id: dataset_id
  } do
    add_member(owner, guest, dataset_id, "editor")

    assert {:ok, _} =
             Datasets.update_member(owner, dataset_id, guest.user_id, %{"role" => "owner"})

    {%{id: id, token: token}, grant} = issued(owner, dataset_id)
    {%{token: guest_token}, _} = issued(guest, dataset_id)

    assert {:ok, _} =
             Datasets.update_member(guest, dataset_id, owner.user_id, %{"role" => "viewer"})

    assert {:error, :unauthorized} = AgentGrants.pull(grant, %{})
    assert {:ok, _} = AgentGrants.authenticate(guest_token)

    assert {:ok, _} =
             Datasets.update_member(guest, dataset_id, owner.user_id, %{"role" => "owner"})

    assert {:error, :unauthorized} = AgentGrants.authenticate(token)

    {%{token: removed_token}, _} = issued(owner, dataset_id)
    assert {:ok, nil} = Datasets.remove_member(guest, dataset_id, owner.user_id)
    assert {:error, :unauthorized} = AgentGrants.authenticate(removed_token)
    assert {:ok, grants} = AgentGrants.list(guest, dataset_id)
    assert %{revoked_at: %DateTime{}} = Enum.find(grants, &(&1.id == id))
  end

  defp create_app do
    app_id = "grants-#{System.unique_integer([:positive])}"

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

  defp entity(owner) do
    dataset_id = Ecto.UUID.generate()
    root_id = Ecto.UUID.generate()

    assert {:ok, _} =
             Datasets.create(owner, %{
               "id" => dataset_id,
               "root" => %{"collection" => "projects", "record_id" => root_id, "data" => %{}}
             })

    {dataset_id, root_id}
  end

  defp add_member(owner, guest, dataset_id, role) do
    assert {:ok, %{"id" => invitation_id}} =
             Datasets.invite(owner, dataset_id, %{"email" => guest.email, "role" => role})

    assert {:ok, _} = Datasets.accept(guest, invitation_id)
  end

  defp issue(owner, dataset_id, attrs \\ %{}) do
    AgentGrants.create(owner, dataset_id, Map.merge(%{"name" => "Worker"}, attrs))
  end

  defp issued(owner, dataset_id, attrs \\ %{}) do
    assert {:ok, %{token: token} = metadata} = issue(owner, dataset_id, attrs)
    assert {:ok, grant} = AgentGrants.authenticate(token)
    {metadata, grant}
  end

  defp mutation(record_id) do
    %{
      "mutation_id" => Ecto.UUID.generate(),
      "collection" => "notes",
      "record_id" => record_id,
      "expected_revision" => nil,
      "operation" => "put",
      "data" => %{"title" => "A private record"}
    }
  end

  defp manifest do
    %{
      "version" => 1,
      "collections" => %{
        "notes" => %{
          "description" => "Notes",
          "relationship" => "Each note belongs to one project.",
          "example" => %{"title" => "First note"},
          "schema" => %{
            "type" => "object",
            "properties" => %{
              "title" => %{"type" => "string"},
              "order" => %{"type" => "integer", "readOnly" => true}
            },
            "required" => ["title"]
          }
        }
      }
    }
  end

  defp push(grant, mutations), do: AgentGrants.push(grant, %{"mutations" => mutations})
end
