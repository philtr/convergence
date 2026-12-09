defmodule Convergence.Sync.Datasets do
  @moduledoc """
  Stores private and shared datasets and applies record mutations in revision order.
  """

  import Ecto.Query

  alias Convergence.Repo

  alias Convergence.Sync.{
    AgentGrants,
    AgentMutationReceipt,
    Auth,
    Dataset,
    Email,
    Invitation,
    Membership,
    MutationReceipt,
    Record,
    RecordSearch,
    SchemaManifest,
    SchemaManifests
  }

  alias Convergence.Sync.Auth.User

  @roles ~w(owner editor viewer)
  @invitation_roles ~w(editor viewer)
  @max_counter 9_223_372_036_854_775_807
  @max_record_bytes 32_768
  @max_mutations 50
  @invitation_days 7

  def list(scope) do
    Repo.transact(fn ->
      ensure_private_dataset(scope)

      datasets =
        Repo.all(
          from d in Dataset,
            join: m in Membership,
            on: m.dataset_key == d.key and m.user_id == ^scope.user_id,
            left_join: s in SchemaManifest,
            on: s.dataset_key == d.key,
            where: d.app_id == ^scope.app_id and is_nil(d.archived_at),
            order_by: [desc_nulls_last: d.private_owner_id, asc: d.id],
            select: {d, m.role, s.version, s.minimum_client_schema_version}
        )

      {:ok,
       Enum.map(datasets, fn {dataset, role, version, minimum} ->
         dataset |> dataset_json(role) |> put_schema_metadata(version, minimum)
       end)}
    end)
  end

  def create(scope, %{"id" => id, "root" => root}) do
    with {:ok, id} <- uuid(id),
         {:ok, root} <- validate_put(root) do
      Repo.transact(fn ->
        attrs = %{
          key: Ecto.UUID.generate(),
          app_id: scope.app_id,
          id: id,
          cursor: 1,
          creator_id: scope.user_id,
          creation_hash: payload_hash(root),
          root_collection: root.collection,
          root_record_id: root.record_id
        }

        case Repo.insert_all(Dataset, [attrs], on_conflict: :nothing, returning: true) do
          {1, [dataset]} ->
            Repo.insert!(%Membership{
              dataset_key: dataset.key,
              user_id: scope.user_id,
              role: "owner"
            })

            write_record(dataset.key, root, 1)
            {:ok, dataset_json(dataset, "owner")}

          {0, []} ->
            retry_create(scope, attrs)
        end
      end)
    end
  end

  def create(_scope, _params), do: {:error, :invalid_request}

  def pull(scope, id, params) do
    with {:ok, cursor, limit} <- validate_pull(params),
         {:ok, client_version} <- validate_client_schema_version(params, :query) do
      with_dataset(scope, id, @roles, :read, fn dataset, _role ->
        with :ok <- SchemaManifests.require_client_version(dataset, client_version) do
          pull_records(dataset, cursor, limit)
        end
      end)
    end
  end

  def push(scope, id, params) do
    with {:ok, mutations} <- validate_mutations(params),
         {:ok, client_version} <- validate_client_schema_version(params, :body) do
      with_dataset(scope, id, ~w(owner editor), :write, fn dataset, _role ->
        with :ok <- SchemaManifests.require_client_version(dataset, client_version) do
          receipt_scope = {MutationReceipt, [dataset_key: dataset.key, user_id: scope.user_id]}
          apply_mutations(dataset, receipt_scope, mutations)
        end
      end)
    end
  end

  @doc false
  def pull_records(dataset, params) do
    with {:ok, cursor, limit} <- validate_pull(params) do
      pull_records(dataset, cursor, limit)
    end
  end

  @doc false
  def search_records(dataset, params) do
    with {:ok, results} <- RecordSearch.search(dataset, params) do
      {:ok, Map.update!(results, "records", fn records -> Enum.map(records, &record_json/1) end)}
    end
  end

  @doc false
  def fetch_record(dataset, collection, record_id) do
    with {:ok, key} <-
           validate_record_key(%{"collection" => collection, "record_id" => record_id}) do
      case Repo.get_by(Record,
             dataset_key: dataset.key,
             collection: key.collection,
             record_id: key.record_id
           ) do
        nil -> {:error, :not_found}
        record -> {:ok, record_json(record)}
      end
    end
  end

  @doc false
  def push_agent_records(dataset, grant, params) do
    with {:ok, mutations} <- validate_mutations(params) do
      if grant.allow_delete or not Enum.any?(mutations, & &1.deleted) do
        manifest = SchemaManifests.for_dataset(dataset)

        apply_mutations(
          dataset,
          {AgentMutationReceipt, [grant_id: grant.id]},
          mutations,
          manifest
        )
      else
        {:error, :forbidden}
      end
    end
  end

  def delete(scope, id) do
    with_entity(scope, id, ["owner"], :write, fn dataset, _role ->
      update!(dataset, %{archived_at: now()})
      {:ok, nil}
    end)
  end

  def invite(scope, id, %{"email" => email, "role" => role}) when role in @invitation_roles do
    with {:ok, email} <- Auth.normalize_email(email) do
      with_entity(scope, id, ["owner"], :write, fn dataset, _role ->
        create_invitation(scope, dataset, email, role)
      end)
    end
  end

  def invite(_scope, _id, _params), do: {:error, :invalid_request}

  def invitations(scope) do
    rows =
      Repo.all(
        from i in pending_invitations(),
          join: d in Dataset,
          on: d.key == i.dataset_key,
          where: d.app_id == ^scope.app_id and i.email == ^scope.email and is_nil(d.archived_at),
          order_by: [asc: i.expires_at, asc: i.id],
          select: {i, d.id}
      )

    {:ok, Enum.map(rows, fn {invite, dataset_id} -> invitation_json(invite, dataset_id) end)}
  end

  def dataset_invitations(scope, id) do
    with_entity(scope, id, ["owner"], :read, fn dataset, _role ->
      invitations =
        Repo.all(
          from i in pending_invitations(),
            where: i.dataset_key == ^dataset.key,
            order_by: [asc: i.expires_at, asc: i.id]
        )

      {:ok, Enum.map(invitations, &invitation_json(&1, dataset.id))}
    end)
  end

  def accept(scope, invite_id) do
    with {:ok, invite_id} <- lookup_uuid(invite_id) do
      Repo.transact(fn ->
        query =
          from i in Invitation,
            join: d in Dataset,
            on: d.key == i.dataset_key,
            where:
              d.app_id == ^scope.app_id and is_nil(d.archived_at) and i.id == ^invite_id and
                i.email == ^scope.email,
            select: i.dataset_key

        with dataset_key when not is_nil(dataset_key) <- Repo.one(query),
             %Dataset{} = dataset <- lock_active_dataset(dataset_key) do
          invite = Repo.get!(Invitation, invite_id)
          accept_invitation(scope, dataset, invite)
        else
          nil -> {:error, :not_found}
        end
      end)
    end
  end

  def revoke(scope, id, invite_id) do
    with {:ok, invite_id} <- lookup_uuid(invite_id) do
      with_entity(scope, id, ["owner"], :write, fn dataset, _role ->
        case Repo.get_by(pending_invitations(), id: invite_id, dataset_key: dataset.key) do
          %Invitation{} = invite ->
            update!(invite, %{revoked_at: now()})
            {:ok, nil}

          nil ->
            {:error, :not_found}
        end
      end)
    end
  end

  def members(scope, id) do
    with_entity(scope, id, @roles, :read, fn dataset, _role ->
      rows =
        Repo.all(
          from m in Membership,
            join: u in User,
            on: u.id == m.user_id,
            where: m.dataset_key == ^dataset.key and u.app_id == ^scope.app_id,
            order_by: [asc: u.email],
            select: {m, u.email}
        )

      {:ok, Enum.map(rows, fn {member, email} -> member_json(member, email) end)}
    end)
  end

  def update_member(scope, id, user_id, %{"role" => role}) when role in @roles do
    with {:ok, user_id} <- lookup_uuid(user_id) do
      with_entity(scope, id, ["owner"], :write, fn dataset, _role ->
        with {:ok, member} <- get_member(dataset.key, user_id),
             :ok <- allow_role_change(dataset, member, role) do
          maybe_revoke_agent_grants(member, role)
          member = update!(member, %{role: role})

          email = Repo.one!(from u in User, where: u.id == ^user_id, select: u.email)

          {:ok, member_json(member, email)}
        end
      end)
    end
  end

  def update_member(_scope, _id, _user_id, _params), do: {:error, :invalid_request}

  def remove_member(scope, id, user_id) do
    with {:ok, user_id} <- lookup_uuid(user_id) do
      with_entity(scope, id, @roles, :write, fn dataset, role ->
        with :ok <- allow_member_removal(scope, user_id, role),
             {:ok, member} <- get_member(dataset.key, user_id),
             :ok <- allow_role_change(dataset, member, nil) do
          maybe_revoke_agent_grants(member, nil)
          Repo.delete!(member)
          {:ok, nil}
        end
      end)
    end
  end

  @doc false
  def with_owner(scope, id, lock, fun) do
    with_dataset(scope, id, ["owner"], lock, fn dataset, _role -> fun.(dataset) end)
  end

  defp retry_create(scope, attrs) do
    dataset =
      Repo.one(
        from d in Dataset,
          where:
            d.app_id == ^scope.app_id and d.id == ^attrs.id and d.creator_id == ^scope.user_id and
              d.creation_hash == ^attrs.creation_hash and is_nil(d.archived_at),
          lock: "FOR SHARE"
      )

    with %Dataset{} <- dataset,
         {:ok, member} <- get_member(dataset.key, scope.user_id) do
      {:ok, dataset_json(dataset, member.role)}
    else
      _ -> {:error, :dataset_exists}
    end
  end

  defp ensure_private_dataset(scope) do
    attrs = %{
      key: Ecto.UUID.generate(),
      app_id: scope.app_id,
      id: Ecto.UUID.generate(),
      private_owner_id: scope.user_id
    }

    case Repo.insert_all(Dataset, [attrs],
           on_conflict: :nothing,
           conflict_target: [:app_id, :private_owner_id]
         ) do
      {1, _} ->
        Repo.insert!(%Membership{dataset_key: attrs.key, user_id: scope.user_id, role: "owner"})

      {0, _} ->
        :ok
    end
  end

  defp with_entity(scope, id, roles, lock, fun) do
    with_dataset(scope, id, roles, lock, fn
      %Dataset{private_owner_id: nil} = dataset, role -> fun.(dataset, role)
      _dataset, _role -> {:error, :forbidden}
    end)
  end

  defp with_dataset(scope, id, roles, lock_clause, fun) do
    with {:ok, id} <- lookup_uuid(id) do
      Repo.transact(fn ->
        dataset =
          from(d in Dataset,
            where: d.app_id == ^scope.app_id and d.id == ^id and is_nil(d.archived_at)
          )
          |> lock_dataset(lock_clause)
          |> Repo.one()

        with %Dataset{} <- dataset,
             {:ok, member} <- get_member(dataset.key, scope.user_id) do
          if member.role in roles, do: fun.(dataset, member.role), else: {:error, :forbidden}
        else
          nil -> {:error, :not_found}
          {:error, :not_found} = error -> error
        end
      end)
    end
  end

  @doc false
  def lock_active_dataset(dataset_key, lock_clause \\ :write) do
    from(d in Dataset, where: d.key == ^dataset_key and is_nil(d.archived_at))
    |> lock_dataset(lock_clause)
    |> Repo.one()
  end

  defp lock_dataset(query, :read), do: lock(query, "FOR SHARE")
  defp lock_dataset(query, :write), do: lock(query, "FOR UPDATE")

  defp validate_pull(params) when is_map(params) do
    with {:ok, cursor} <- counter(Map.get(params, "cursor", 0), 0, @max_counter),
         {:ok, limit} <- counter(Map.get(params, "limit", 100), 1, 500) do
      {:ok, cursor, limit}
    end
  end

  defp validate_pull(_params), do: {:error, :invalid_request}

  defp validate_client_schema_version(params, source) do
    case Map.fetch(params, "client_schema_version") do
      :error ->
        {:ok, nil}

      {:ok, version} when source == :query or is_integer(version) ->
        counter(version, 1, @max_counter)

      _ ->
        {:error, :invalid_request}
    end
  end

  defp pull_records(dataset, cursor, limit) do
    records =
      Repo.all(
        from r in Record,
          where: r.dataset_key == ^dataset.key and r.revision > ^cursor,
          order_by: r.revision,
          limit: ^(limit + 1)
      )

    {page, rest} = Enum.split(records, limit)
    next_cursor = page |> List.last() |> record_cursor(cursor)

    {:ok,
     %{
       "cursor" => next_cursor,
       "has_more" => rest != [],
       "records" => Enum.map(page, &record_json/1)
     }}
  end

  defp apply_mutations(dataset, receipt_scope, mutations, manifest \\ nil) do
    initial = {:ok, [], dataset.cursor}

    result =
      Enum.reduce_while(mutations, initial, fn mutation, {:ok, results, cursor} ->
        case apply_mutation(dataset, receipt_scope, mutation, cursor, manifest) do
          {:ok, result, cursor} -> {:cont, {:ok, [result | results], cursor}}
          {:error, _} = error -> {:halt, error}
        end
      end)

    with {:ok, results, cursor} <- result do
      if cursor != dataset.cursor, do: update!(dataset, %{cursor: cursor})
      {:ok, %{"results" => Enum.reverse(results)}}
    end
  end

  defp apply_mutation(dataset, {receipt, scope}, mutation, cursor, manifest) do
    key = [mutation_id: mutation.mutation_id] ++ scope
    request_hash = payload_hash(mutation)

    case Repo.get_by(receipt, key) do
      %{request_hash: ^request_hash, result: result} ->
        {:ok, result, cursor}

      nil ->
        with {:ok, result, cursor} <- apply_new_mutation(dataset, mutation, cursor, manifest) do
          attrs = key ++ [request_hash: request_hash, result: result]
          insert_receipt(receipt, attrs, result, mutation)
          {:ok, result, cursor}
        end

      _receipt ->
        {:error, :idempotency_conflict}
    end
  end

  defp insert_receipt(
         AgentMutationReceipt,
         attrs,
         %{"status" => "applied", "record" => %{"revision" => revision}},
         mutation
       ) do
    audit = [
      applied_at: now(),
      operation: if(mutation.deleted, do: "delete", else: "put"),
      collection: mutation.collection,
      record_id: mutation.record_id,
      revision: revision
    ]

    Repo.insert!(struct!(AgentMutationReceipt, attrs ++ audit))
  end

  defp insert_receipt(receipt, attrs, _result, _mutation) do
    Repo.insert!(struct!(receipt, attrs))
  end

  defp apply_new_mutation(dataset, mutation, cursor, manifest) do
    if mutation.deleted and mutation.collection == dataset.root_collection and
         mutation.record_id == dataset.root_record_id do
      {:error, :invalid_request}
    else
      record =
        Repo.get_by(Record,
          dataset_key: dataset.key,
          collection: mutation.collection,
          record_id: mutation.record_id
        )

      if record_cursor(record, nil) == mutation.expected_revision and
           (record != nil or !mutation.deleted) do
        with :ok <- SchemaManifests.validate_write(manifest, mutation, record) do
          revision = cursor + 1
          record = write_record(dataset.key, mutation, revision)
          {:ok, mutation_result(mutation, "applied", record), revision}
        end
      else
        {:ok, mutation_result(mutation, "conflict", record), cursor}
      end
    end
  end

  defp mutation_result(mutation, status, record) do
    %{
      "mutation_id" => mutation.mutation_id,
      "status" => status,
      "record" => record_json(record)
    }
  end

  defp write_record(dataset_key, attrs, revision) do
    Repo.insert!(
      %Record{
        dataset_key: dataset_key,
        collection: attrs.collection,
        record_id: attrs.record_id,
        revision: revision,
        deleted: attrs.deleted,
        data: attrs.data
      },
      conflict_target: [:dataset_key, :collection, :record_id],
      on_conflict: {:replace, [:revision, :deleted, :data]}
    )
  end

  defp validate_mutations(%{"mutations" => mutations})
       when is_list(mutations) and length(mutations) in 1..@max_mutations do
    result =
      Enum.reduce_while(mutations, {:ok, []}, fn mutation, {:ok, acc} ->
        case validate_mutation(mutation) do
          {:ok, mutation} -> {:cont, {:ok, [mutation | acc]}}
          {:error, _} = error -> {:halt, error}
        end
      end)

    with {:ok, mutations} <- result, do: {:ok, Enum.reverse(mutations)}
  end

  defp validate_mutations(_params), do: {:error, :invalid_request}

  defp validate_mutation(%{"mutation_id" => id, "expected_revision" => expected} = params)
       when is_nil(expected) or (is_integer(expected) and expected in 1..@max_counter) do
    with {:ok, id} <- uuid(id),
         {:ok, operation} <- validate_operation(params) do
      {:ok, Map.merge(operation, %{mutation_id: id, expected_revision: expected})}
    end
  end

  defp validate_mutation(_params), do: {:error, :invalid_request}

  defp validate_operation(%{"operation" => "put"} = params), do: validate_put(params)

  defp validate_operation(%{"operation" => "delete"} = params) do
    with nil <- Map.get(params, "data"),
         {:ok, key} <- validate_record_key(params) do
      {:ok, Map.merge(key, %{deleted: true, data: nil})}
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp validate_operation(_params), do: {:error, :invalid_request}

  defp validate_put(%{"data" => data} = params) when is_map(data) and not is_struct(data) do
    with {:ok, key} <- validate_record_key(params),
         {:ok, json} when byte_size(json) <= @max_record_bytes <- Jason.encode(data),
         true <- null_byte_free?(data) do
      {:ok, Map.merge(key, %{deleted: false, data: data})}
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp validate_put(_params), do: {:error, :invalid_request}

  defp validate_record_key(%{"collection" => collection, "record_id" => id}) do
    with true <- valid_collection_name?(collection),
         {:ok, id} <- uuid(id) do
      {:ok, %{collection: collection, record_id: id}}
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp validate_record_key(_params), do: {:error, :invalid_request}

  @doc false
  def valid_collection_name?(collection)
      when is_binary(collection) and byte_size(collection) in 1..100 do
    String.valid?(collection) and String.trim(collection) != "" and
      not String.contains?(collection, <<0>>)
  end

  def valid_collection_name?(_collection), do: false

  defp create_invitation(scope, dataset, email, role) do
    already_member? =
      Repo.exists?(
        from m in Membership,
          join: u in User,
          on: u.id == m.user_id,
          where: m.dataset_key == ^dataset.key and u.email == ^email
      )

    if already_member? or
         Repo.exists?(
           from i in pending_invitations(),
             where: i.dataset_key == ^dataset.key and i.email == ^email
         ) do
      {:error, :invitation_exists}
    else
      with :ok <- Auth.rate_limit_invite(scope.app_id, scope.user_id) do
        invite =
          Repo.insert!(%Invitation{
            dataset_key: dataset.key,
            email: email,
            role: role,
            expires_at: DateTime.add(now(), @invitation_days, :day)
          })

        case Email.invitation(email, scope.app_id, scope.email) do
          {:ok, _} -> {:ok, invitation_json(invite, dataset.id)}
          {:error, _} -> {:error, :delivery_failed}
        end
      end
    end
  end

  defp pending_invitations do
    from i in Invitation,
      where: is_nil(i.accepted_at) and is_nil(i.revoked_at) and i.expires_at > ^now()
  end

  defp accept_invitation(_scope, _dataset, %Invitation{accepted_at: accepted})
       when not is_nil(accepted),
       do: {:error, :not_found}

  defp accept_invitation(_scope, _dataset, %Invitation{revoked_at: revoked})
       when not is_nil(revoked),
       do: {:error, :not_found}

  defp accept_invitation(scope, dataset, invite) do
    accepted_at = now()

    if DateTime.compare(invite.expires_at, accepted_at) == :gt do
      Repo.insert!(
        %Membership{dataset_key: dataset.key, user_id: scope.user_id, role: invite.role},
        conflict_target: [:dataset_key, :user_id],
        on_conflict: :nothing
      )

      {:ok, member} = get_member(dataset.key, scope.user_id)
      update!(invite, %{accepted_at: accepted_at})
      {:ok, dataset_json(dataset, member.role)}
    else
      {:error, :invitation_expired}
    end
  end

  defp get_member(dataset_key, user_id) do
    case Repo.get_by(Membership, dataset_key: dataset_key, user_id: user_id) do
      nil -> {:error, :not_found}
      member -> {:ok, member}
    end
  end

  defp allow_role_change(dataset, %Membership{role: "owner"}, role) when role != "owner" do
    owners =
      Repo.aggregate(
        from(m in Membership, where: m.dataset_key == ^dataset.key and m.role == "owner"),
        :count
      )

    if owners == 1, do: {:error, :last_owner}, else: :ok
  end

  defp allow_role_change(_dataset, _member, _role), do: :ok

  defp maybe_revoke_agent_grants(%Membership{role: "owner"} = member, role)
       when role != "owner" do
    AgentGrants.revoke_issuer(member.dataset_key, member.user_id)
  end

  defp maybe_revoke_agent_grants(_member, _role), do: :ok

  defp allow_member_removal(_scope, _user_id, "owner"), do: :ok
  defp allow_member_removal(%{user_id: user_id}, user_id, _role), do: :ok
  defp allow_member_removal(_scope, _user_id, _role), do: {:error, :forbidden}

  defp dataset_json(dataset, role) do
    %{
      "id" => dataset.id,
      "kind" => if(dataset.private_owner_id, do: "private", else: "entity"),
      "cursor" => dataset.cursor,
      "role" => role,
      "root" => root_json(dataset)
    }
  end

  defp put_schema_metadata(json, nil, nil), do: json
  defp put_schema_metadata(json, version, nil), do: Map.put(json, "schema_version", version)

  defp put_schema_metadata(json, version, minimum) do
    Map.merge(json, %{"schema_version" => version, "minimum_client_schema_version" => minimum})
  end

  defp root_json(%Dataset{private_owner_id: nil} = dataset),
    do: %{"collection" => dataset.root_collection, "record_id" => dataset.root_record_id}

  defp root_json(_dataset), do: nil

  defp record_json(nil), do: nil

  defp record_json(record) do
    %{
      "collection" => record.collection,
      "record_id" => record.record_id,
      "data" => record.data,
      "revision" => record.revision,
      "deleted" => record.deleted
    }
  end

  defp record_cursor(nil, fallback), do: fallback
  defp record_cursor(record, _fallback), do: record.revision

  defp invitation_json(invite, dataset_id) do
    %{
      "id" => invite.id,
      "dataset_id" => dataset_id,
      "email" => invite.email,
      "role" => invite.role,
      "expires_at" => DateTime.to_iso8601(invite.expires_at)
    }
  end

  defp member_json(member, email),
    do: %{"user_id" => member.user_id, "email" => email, "role" => member.role}

  defp uuid(value) when is_binary(value) and byte_size(value) == 36 do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :invalid_request}
    end
  end

  defp uuid(_value), do: {:error, :invalid_request}

  @doc false
  def lookup_uuid(value) do
    case uuid(value) do
      {:ok, _} = result -> result
      {:error, _} -> {:error, :not_found}
    end
  end

  @doc false
  def counter(value, min, max) when is_integer(value) and value >= min and value <= max,
    do: {:ok, value}

  def counter(value, min, max) when is_binary(value) and byte_size(value) <= 19 do
    case Integer.parse(value) do
      {number, ""} -> counter(number, min, max)
      _ -> {:error, :invalid_request}
    end
  end

  def counter(_value, _min, _max), do: {:error, :invalid_request}

  defp payload_hash(payload),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(payload, [:deterministic]))

  defp null_byte_free?(value) when is_binary(value), do: not String.contains?(value, <<0>>)
  defp null_byte_free?(value) when is_list(value), do: Enum.all?(value, &null_byte_free?/1)

  defp null_byte_free?(value) when is_map(value) do
    Enum.all?(value, fn {key, entry} -> null_byte_free?(key) and null_byte_free?(entry) end)
  end

  defp null_byte_free?(_value), do: true

  defp update!(struct, changes), do: struct |> Ecto.Changeset.change(changes) |> Repo.update!()
  defp now, do: DateTime.utc_now(:second)
end
