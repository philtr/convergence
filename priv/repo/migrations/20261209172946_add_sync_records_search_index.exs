defmodule Convergence.Repo.Migrations.AddSyncRecordsSearchIndex do
  use Ecto.Migration

  def change do
    create index(
             :sync_records,
             [~s|jsonb_to_tsvector('pg_catalog.simple'::regconfig, data, '["string"]'::jsonb)|],
             name: :sync_records_search_index,
             using: :gin,
             where: "NOT deleted"
           )
  end
end
