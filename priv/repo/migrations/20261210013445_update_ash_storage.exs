defmodule PiFi.Repo.Migrations.UpdateAshStorage do
  @moduledoc """
  Moves `cache_entries` to the blob table of `ash_storage` 1.0.

  `state` replaces `pending_purge`, and it isn't a rename: a row that waited for a
  purge becomes `purging`, and every other row is `stored`. The two unique indexes
  can't fail on an existing database. `key` is `<namespace>/<entry_key>`, which the
  `namespace_entry_key` identity already keeps unique, and `PiFi.Artwork` writes one
  thumbnail for each picture under a key made from the key of that picture.
  """

  use Ecto.Migration

  def up do
    alter table(:cache_entries) do
      add :state, :text, null: false, default: "stored"
    end

    execute "UPDATE cache_entries SET state = 'purging' WHERE pending_purge"

    alter table(:cache_entries) do
      remove :pending_purge
    end

    create unique_index(:cache_entries, [:service_name, :key],
             name: "cache_entries_unique_key_index"
           )

    create unique_index(:cache_entries, [:variant_of_blob_id, :variant_name, :variant_digest],
             name: "cache_entries_unique_variant_index"
           )
  end

  def down do
    drop_if_exists unique_index(
                     :cache_entries,
                     [:variant_of_blob_id, :variant_name, :variant_digest],
                     name: "cache_entries_unique_variant_index"
                   )

    drop_if_exists unique_index(:cache_entries, [:service_name, :key],
                     name: "cache_entries_unique_key_index"
                   )

    alter table(:cache_entries) do
      add :pending_purge, :boolean, null: false, default: false
    end

    execute "UPDATE cache_entries SET pending_purge = true WHERE state = 'purging'"

    alter table(:cache_entries) do
      remove :state
    end
  end
end
