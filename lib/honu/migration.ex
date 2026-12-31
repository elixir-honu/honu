defmodule Honu.Migration do
  @moduledoc """
  PostgreSQL migrations for Honu. Use these helpers in an Ecto `change/0`.

  Version 0 means the table is absent. Version 1 is the original unversioned
  schema. Version 2 records the reviewed inventory on the participating tables.
  Version 3 enforces ownership and marks detached blobs for deletion.
  Version 4 prefixes each Base64 checksum with its algorithm.
  Version 5 records the storage service for each blob.
  Run `mix honu.gen.migration` to prepare an upgrade or pass `--install` for a
  fresh database. Review every field and cardinality before migrating.

  Keep the original macros in existing migrations. New migrations use literal
  names so they can be replayed after an application schema changes.
  """

  alias Honu.Migrations.Catalog

  @doc "Reads a table's version in the given repository. Defaults to the blob table."
  def migrated_version(repo, opts \\ []) do
    opts = Keyword.validate!(opts, [:prefix, table: "honu_blobs"])
    Catalog.version(repo, Catalog.prefix(repo, opts[:prefix]), opts[:table])
  end

  @doc false
  def ensure_current!(repo, prefix) do
    version = Catalog.version(repo, prefix, "honu_blobs")

    if version != 5 do
      raise ArgumentError,
            "Honu requires version 5 in #{inspect(repo)} (prefix #{inspect(prefix)}), found #{version}. Run mix honu.gen.migration and migrate before writing or cleaning up"
    end
  end

  if Code.ensure_loaded?(Ecto.Migration) do
    alias Honu.Migrations.Postgres

    @doc """
    Creates the shared blob table. Rolling back removes the empty table.

        Honu.Migration.install(version: 5)
    """
    defdelegate install(opts), to: Postgres

    @doc """
    Creates an attachment table for an existing parent. Use the same version
    as the blob table. Add application columns and indexes with Ecto afterwards.

        Honu.Migration.add_table("honu_post_attachments",
          version: 5,
          parent: "posts",
          type: :binary_id,
          fields: %{"cover" => :one, "images" => :many},
          updated_at: false
        )
    """
    defdelegate add_table(name, opts), to: Postgres

    @doc """
    Version 5 records the verified location of every existing blob. Supply a
    literal name for one location, or a :service_names map from blob UUID
    strings to names for a mixed inventory. With a map, :service_name is
    used only for rollback. Downgrade requires all rows to match it.

        Honu.Migration.upgrade(from: 4, to: 5, service_name: "default")

    Version 4 converts existing MD5 hex to prefixed Base64 during downtime.
    It discovers the attachment tables from the database. Rollback requires
    every blob to have a valid prefixed MD5 checksum.

        Honu.Migration.upgrade(from: 3, to: 4)

    For older installations, migrate to version 3 first. Version 3 locks
    the listed tables during the audit and backfill.

    Rollback restores `:from`. Resolve pending uploads, staged blobs,
    purges and missing owners before rolling back version 3.

        Honu.Migration.upgrade(
          from: 1,
          to: 3,
          tables: %{"honu_post_attachments" => %{"images" => :many}}
        )
    """
    defdelegate upgrade(opts), to: Postgres
  end

  defmacro create_blobs_table(opts \\ []) do
    quote bind_quoted: [opts: opts] do
      create table(:honu_blobs, primary_key: false) do
        add(:id, :binary_id, primary_key: true)
        add(:key, :string, null: false)
        add(:filename, :text, null: false)
        add(:content_type, :string)
        add(:metadata, :map)
        add(:byte_size, :bigint, null: false)
        add(:checksum, :text, null: false)
        add(:deleted_at, Keyword.get(opts, :type, :naive_datetime))

        timestamps(opts)
      end

      create(unique_index(:honu_blobs, [:key]))
    end
  end

  defmacro create_attachments_table(module, opts \\ []) do
    quote bind_quoted: [module: module, opts: opts] do
      table_name_default =
        module
        |> Module.split()
        |> List.last()
        |> Macro.underscore()

      {table_name, opts} = Keyword.pop(opts, :table_name, table_name_default)
      table_name = "honu_#{table_name}_attachments"

      record_table = String.to_atom(module.__schema__(:source))

      create table(table_name, primary_key: false) do
        add(:id, :binary_id, primary_key: true)
        add(:name, :string, null: false)

        add(
          :blob_id,
          references(:honu_blobs, column: :id, type: :binary_id, on_delete: :delete_all)
        )

        reference_opts = Honu.Migration.record_reference_options(module.__schema__(:type, :id))
        add :record_id, references(record_table, reference_opts)

        timestamps(opts)
      end

      create(unique_index(table_name, [:name, :record_id, :blob_id]))
    end
  end

  @doc false
  def record_reference_options(:id), do: [column: :id, on_delete: :delete_all]

  def record_reference_options(:binary_id),
    do: [column: :id, type: :binary_id, on_delete: :delete_all]

  def record_reference_options(type), do: raise("Primary key #{type} not supported.")
end
