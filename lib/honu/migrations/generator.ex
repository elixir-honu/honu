defmodule Honu.Migrations.Generator do
  @moduledoc false

  alias Honu.Attachments.Blob
  alias Honu.Migrations.Catalog

  def discover(repo, prefix, schemas) do
    tables = tables(schemas)
    {candidates, issues} = Catalog.inspect_tables(repo, prefix, Map.keys(tables))

    tables = Enum.reduce(candidates, tables, &Map.put_new(&2, &1, %{}))
    {tables, issues}
  end

  def tables(schemas) do
    Map.new(specs(schemas), fn {name, opts} -> {name, opts.fields} end)
  end

  def upgrade(tables, from \\ 1) do
    entries =
      tables
      |> Enum.sort()
      |> Enum.map_join(",\n", fn {name, fields} ->
        "    #{inspect(name)} => #{inspect(fields, limit: :infinity, custom_options: [sort_maps: true])}"
      end)

    """
    Honu.Migration.upgrade(
      from: #{from},
      to: 3,
      tables: %{
    #{entries}
      }
    )
    """
    |> format()
  end

  def upgrade_checksums do
    format("Honu.Migration.upgrade(from: 3, to: 4)")
  end

  def upgrade_services(nil), do: format("Honu.Migration.upgrade(from: 4, to: 5)")

  def upgrade_services(name) do
    format("Honu.Migration.upgrade(from: 4, to: 5, service_name: #{inspect(name)})")
  end

  def install(schemas, version \\ 5) do
    statements =
      for {name, spec} <- Enum.sort(specs(schemas)) do
        """
        Honu.Migration.add_table(#{inspect(name)},
          version: #{version},
          parent: #{inspect(spec.parent)},
          type: #{inspect(spec.type)},
          updated_at: #{inspect(spec.updated_at)},
          fields: #{inspect(spec.fields, limit: :infinity, custom_options: [sort_maps: true])}
        )
        """
      end

    ["Honu.Migration.install(version: #{version})" | statements]
    |> Enum.join("\n\n")
    |> format()
  end

  defp format(code) do
    code
    |> Code.format_string!(line_length: 94)
    |> IO.iodata_to_binary()
    |> String.split("\n")
    |> Enum.map_join("\n", fn
      "" -> ""
      line -> "    " <> line
    end)
  end

  defp specs(schemas) do
    for schema <- schemas,
        Code.ensure_loaded?(schema),
        function_exported?(schema, :__schema__, 1),
        field <- schema.__schema__(:associations),
        association = attachment(schema, field),
        association != nil,
        reduce: %{} do
      acc ->
        related = association.related
        table = related.__schema__(:source)
        name = Keyword.fetch!(association.where, :name)
        parent = schema.__schema__(:source)
        type = schema.__schema__(:type, association.owner_key)
        updated_at = :updated_at in related.__schema__(:fields)
        cardinality = association.cardinality

        spec =
          Map.get(acc, table, %{parent: parent, type: type, updated_at: updated_at, fields: %{}})

        if spec.parent != parent or spec.type != type or spec.updated_at != updated_at or
             Map.get(spec.fields, name, cardinality) != cardinality do
          raise ArgumentError, "conflicting attachment declarations for #{table}.#{name}"
        end

        Map.put(acc, table, %{spec | fields: Map.put(spec.fields, name, cardinality)})
    end
  end

  defp attachment(schema, field) do
    declared = function_exported?(schema, :__honu__, 2) && schema.__honu__(:attachment, field)
    declared || plain_attachment(schema.__schema__(:association, field))
  end

  defp plain_attachment(%Ecto.Association.Has{related_key: :record_id, related: related} = assoc) do
    if is_binary(Keyword.get(assoc.where, :name)) and
         match?(%{related: Blob}, related.__schema__(:association, :blob)) do
      assoc
    end
  end

  defp plain_attachment(_), do: nil
end
