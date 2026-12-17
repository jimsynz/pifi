defmodule PiFi.Repo.Migrations.NameTheCacheService do
  @moduledoc """
  Moves `cache_entries` to the blob table of `ash_storage` dd6a99b.

  - **A row names its service, and no longer carries the options of one.**
    `service_name` held the module `AshStorage.Service.Disk`, and `service_opts` held
    the root of the cache. Every row of this table is a file under that root, so every
    row becomes `cache`, which `PiFi.Cache.Entry` declares, and `service_opts` goes.
  - **A variant row needs a status to be in `variants`.** Every variant here is a
    thumbnail that `PiFi.Artwork` wrote whole, so each one is `ready`. Without that
    `PiFi.Artwork.serve_thumbnail/1` finds none, and every thumbnail is made again.
  - `ash_storage` replaces `analyzers`, and `analysis` arrives. Nothing here declares an
    analyzer, so `analyzers` holds nothing to copy.
  - `pending_variants` goes. Nothing here declares a variant that `ash_storage`
    generates, so no row waits for one.

  The `down` puts back the module and the root, which it derives from the database
  the way the old `PiFi.Cache.directory/0` did.
  """

  use Ecto.Migration

  def up do
    alter table(:cache_entries) do
      add :analysis, :map, null: false, default: %{}
      add :ash_storage, :map, null: false, default: %{}
      add :variant_status, :text
    end

    execute "UPDATE cache_entries SET service_name = 'cache'"

    execute "UPDATE cache_entries SET variant_status = 'ready' WHERE variant_of_blob_id IS NOT NULL"

    alter table(:cache_entries) do
      remove :service_opts
      remove :analyzers
      remove :pending_variants
    end
  end

  def down do
    alter table(:cache_entries) do
      add :pending_variants, :boolean, null: false, default: false
      add :analyzers, :map, default: %{}
      add :service_opts, :map, default: %{}
    end

    flush()

    repo().query!(
      """
      UPDATE cache_entries
      SET service_name = 'Elixir.AshStorage.Service.Disk', service_opts = json_object('root', ?1)
      """,
      [cache_directory()]
    )

    alter table(:cache_entries) do
      remove :variant_status
      remove :ash_storage
      remove :analysis
    end
  end

  defp cache_directory do
    repo().config()
    |> Keyword.fetch!(:database)
    |> Path.dirname()
    |> Path.join("cache")
    |> Path.expand()
  end
end
