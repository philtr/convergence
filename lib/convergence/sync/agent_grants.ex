defmodule Convergence.Sync.AgentGrants do
  @moduledoc """
  Issues dataset access tokens and records the changes made with them.
  """

  import Ecto.Query

  alias Convergence.Repo

  alias Convergence.Sync.{
    AgentGrant,
    AgentMutationReceipt,
    Dataset,
    Datasets,
    Membership,
    SchemaManifests
  }

  @token_prefix "cv_agent_"
  @default_expiry_days 30
  @max_expiry_days 90
  @max_revision 9_223_372_036_854_775_807
  @last_used_interval_seconds 60

  def create(scope, dataset_id, %{"name" => name} = params) do
    days = Map.get(params, "expires_in_days", @default_expiry_days)
    allow_delete = Map.get(params, "allow_delete", false)

    with {:ok, name} <- validate_name(name),
         true <- is_integer(days) and days in 1..@max_expiry_days and is_boolean(allow_delete) do
      Datasets.with_owner(scope, dataset_id, :write, fn dataset ->
        secret = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
        token = @token_prefix <> secret

        grant =
          Repo.insert!(%AgentGrant{
            dataset_key: dataset.key,
            issuer_id: scope.user_id,
            name: name,
            token_hash: digest(token),
            allow_delete: allow_delete,
            expires_at: DateTime.add(now(), days, :day)
          })

        {:ok, Map.put(metadata(grant), :token, token)}
      end)
    else
      _ -> {:error, :invalid_request}
    end
  end

  def create(_scope, _dataset_id, _params), do: {:error, :invalid_request}

  def list(scope, dataset_id) do
    Datasets.with_owner(scope, dataset_id, :read, fn dataset ->
      grants =
        Repo.all(
          from g in AgentGrant,
            where: g.dataset_key == ^dataset.key,
            order_by: [asc: g.name, asc: g.id]
        )

      {:ok, Enum.map(grants, &metadata/1)}
    end)
  end

  def revoke(scope, dataset_id, grant_id) do
    with {:ok, grant_id} <- Datasets.lookup_uuid(grant_id) do
      Datasets.with_owner(scope, dataset_id, :write, fn dataset ->
        case Repo.get_by(AgentGrant, id: grant_id, dataset_key: dataset.key) do
          %AgentGrant{revoked_at: nil} = grant ->
            grant |> Ecto.Changeset.change(revoked_at: now()) |> Repo.update!()
            {:ok, nil}

          %AgentGrant{} ->
            {:ok, nil}

          nil ->
            {:error, :not_found}
        end
      end)
    end
  end

  def audit(scope, dataset_id, grant_id, params) when is_map(params) do
    with {:ok, grant_id} <- Datasets.lookup_uuid(grant_id),
         {:ok, cursor} <- audit_cursor(Map.get(params, "cursor")),
         {:ok, limit} <- Datasets.counter(Map.get(params, "limit", 100), 1, 500) do
      Datasets.with_owner(scope, dataset_id, :read, fn dataset ->
        case Repo.get_by(AgentGrant, id: grant_id, dataset_key: dataset.key) do
          %AgentGrant{} = grant -> {:ok, audit_page(grant, cursor, limit)}
          nil -> {:error, :not_found}
        end
      end)
    end
  end

  def audit(_scope, _dataset_id, _grant_id, _params), do: {:error, :invalid_request}

  def authenticate(@token_prefix <> secret = token) when byte_size(secret) == 43 do
    case Repo.get_by(AgentGrant, token_hash: digest(token)) do
      %AgentGrant{} = grant ->
        with_active_grant(grant, :read, fn _dataset, active_grant, now ->
          {:ok, record_use(active_grant, now)}
        end)

      nil ->
        {:error, :unauthorized}
    end
  end

  def authenticate(_token), do: {:error, :unauthorized}

  def pull(grant, params) do
    with_active_grant(grant, :read, fn dataset, _grant, _now ->
      Datasets.pull_records(dataset, params)
    end)
  end

  def search(grant, params) do
    with_active_grant(grant, :read, fn dataset, _grant, _now ->
      Datasets.search_records(dataset, params)
    end)
  end

  def fetch(grant, collection, record_id) do
    with_active_grant(grant, :read, fn dataset, _grant, _now ->
      Datasets.fetch_record(dataset, collection, record_id)
    end)
  end

  def describe_schema(grant, collection) do
    with_active_grant(grant, :read, fn dataset, _grant, _now ->
      SchemaManifests.describe(dataset, collection)
    end)
  end

  def push(grant, params) do
    with_active_grant(grant, :write, fn dataset, grant, _now ->
      Datasets.push_agent_records(dataset, grant, params)
    end)
  end

  @doc false
  def revoke_issuer(dataset_key, issuer_id) do
    Repo.update_all(
      from(g in AgentGrant,
        where:
          g.dataset_key == ^dataset_key and g.issuer_id == ^issuer_id and is_nil(g.revoked_at)
      ),
      set: [revoked_at: now()]
    )
  end

  defp with_active_grant(%AgentGrant{} = grant, lock, fun) do
    Repo.transact(fn ->
      # Revocation, membership changes, and archiving take the same dataset lock.
      with %Dataset{} = dataset <- Datasets.lock_active_dataset(grant.dataset_key, lock),
           now = now(),
           %AgentGrant{} = active_grant <- get_active_grant(grant, now) do
        fun.(dataset, active_grant, now)
      else
        nil -> {:error, :unauthorized}
      end
    end)
  end

  defp with_active_grant(_grant, _lock, _fun), do: {:error, :unauthorized}

  defp get_active_grant(grant, now) do
    Repo.one(
      from g in AgentGrant,
        join: m in Membership,
        on: m.dataset_key == g.dataset_key and m.user_id == g.issuer_id,
        where:
          g.id == ^grant.id and g.dataset_key == ^grant.dataset_key and
            g.token_hash == ^grant.token_hash and is_nil(g.revoked_at) and g.expires_at > ^now and
            m.role == "owner"
    )
  end

  defp record_use(grant, now) do
    cutoff = DateTime.add(now, -@last_used_interval_seconds, :second)

    if is_nil(grant.last_used_at) or DateTime.before?(grant.last_used_at, cutoff) do
      Repo.update_all(
        from(g in AgentGrant,
          where: g.id == ^grant.id and (is_nil(g.last_used_at) or g.last_used_at < ^cutoff)
        ),
        set: [last_used_at: now]
      )

      %{grant | last_used_at: now}
    else
      grant
    end
  end

  defp audit_page(grant, cursor, limit) do
    receipts =
      from(r in AgentMutationReceipt,
        where: r.grant_id == ^grant.id and not is_nil(r.revision),
        order_by: [desc: r.revision],
        limit: ^(limit + 1),
        select:
          map(r, [:mutation_id, :applied_at, :operation, :collection, :record_id, :revision])
      )
      |> before_revision(cursor)
      |> Repo.all()

    {page, rest} = Enum.split(receipts, limit)
    has_more = rest != []

    %{
      entries: Enum.map(page, &Map.merge(&1, %{grant_id: grant.id, grant_name: grant.name})),
      has_more: has_more,
      next_cursor: if(has_more, do: List.last(page).revision)
    }
  end

  defp before_revision(query, nil), do: query
  defp before_revision(query, cursor), do: where(query, [r], r.revision < ^cursor)

  defp audit_cursor(nil), do: {:ok, nil}
  defp audit_cursor(cursor), do: Datasets.counter(cursor, 1, @max_revision)

  defp validate_name(name) when is_binary(name) and byte_size(name) in 1..100 do
    with true <- String.valid?(name) and not String.contains?(name, <<0>>),
         name when name != "" <- String.trim(name) do
      {:ok, name}
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp validate_name(_name), do: {:error, :invalid_request}

  defp metadata(grant) do
    Map.take(grant, [:id, :name, :allow_delete, :expires_at, :last_used_at, :revoked_at])
  end

  defp digest(token), do: :crypto.hash(:sha256, token)
  defp now, do: DateTime.utc_now(:second)
end
