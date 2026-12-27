defmodule Honu.Migration do
  defmacro create_blobs_table do
    quote do
      create table(:honu_blobs, primary_key: false) do
        add(:id, :binary_id, primary_key: true)
        add(:key, :string, null: false)
        add(:filename, :text, null: false)
        add(:content_type, :string)
        add(:metadata, :map)
        add(:byte_size, :bigint, null: false)
        add(:checksum, :text, null: false)
        add(:deleted_at, :naive_datetime)

        timestamps()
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
