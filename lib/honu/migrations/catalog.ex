defmodule Honu.Migrations.Catalog do
  @moduledoc false

  @blobs "honu_blobs"

  def prefix(repo, requested) do
    unless repo.__adapter__() == Ecto.Adapters.Postgres do
      raise ArgumentError, "Honu versioned migrations require PostgreSQL"
    end

    to_string(requested || repo.config()[:migration_default_prefix] || current_schema(repo))
  end

  defp current_schema(repo) do
    [[schema]] = repo.query!("SELECT current_schema()", [], log: false).rows
    schema || raise ArgumentError, "no current PostgreSQL schema, specify a migration prefix"
  end

  def qualified(prefix, table), do: identifier(prefix) <> "." <> identifier(table)

  def identifier(name), do: "\"" <> String.replace(name, "\"", "\"\"") <> "\""

  def inspect_tables(repo, prefix, tables) do
    version = version(repo, prefix, @blobs)
    {candidates, issues, _} = inventory(repo, prefix, tables, version)
    {candidates, issues}
  end

  def verify!(repo, prefix, tables, version \\ nil) do
    version = version || version(repo, prefix, @blobs)

    if version == 0 do
      raise ArgumentError, "missing #{prefix}.honu_blobs, use install/1 for a fresh database"
    end

    {_, problems, references} = inventory(repo, prefix, tables, version)

    if problems != [] do
      raise ArgumentError,
            "Honu migration inventory differs from PostgreSQL\n" <> Enum.join(problems, "\n")
    end

    references
  end

  defp inventory(repo, prefix, tables, version) do
    references = references(repo, prefix, tables)
    problems = Enum.flat_map(references, &reference_issues(&1, prefix, tables, version))

    keys =
      for ref <- references,
          ref.schema == prefix and ref.target_schema == prefix and expected?(ref, version),
          do: {ref.table, hd(ref.columns)}

    counts = Enum.frequencies(keys)

    missing_or_duplicate =
      for table <- tables,
          column <- ["blob_id", "record_id"],
          count = Map.get(counts, {table, column}, 0),
          count != 1 do
        reason = if count == 0, do: "missing", else: "duplicate"
        "#{reason} reference for #{prefix}.#{table}.#{column}"
      end

    {candidates(references, prefix), problems ++ missing_or_duplicate, references}
  end

  # Version 4 and later need only the tables that reference honu_blobs, without any
  # application schemas. Verify both foreign keys after collecting the names.
  def attachment_tables!(repo, prefix) do
    names = repo |> references(prefix, []) |> candidates(prefix)
    verify!(repo, prefix, names)
    names
  end

  defp candidates(references, prefix) do
    for %{schema: ^prefix, table: table, target_schema: ^prefix, target: @blobs} <- references,
        uniq: true,
        do: table
  end

  defp reference_issues(ref, prefix, tables, version) do
    name = "#{ref.schema}.#{ref.table} (#{ref.name})"

    for {true, reason} <- [
          {ref.schema != prefix or ref.target_schema != prefix, "cross-schema reference"},
          {ref.table not in tables or ref.schema != prefix, "unexpected reference"},
          {not ref.valid, "unvalidated reference"},
          {not expected?(ref, version),
           "unexpected column mapping #{inspect(ref.columns)} -> #{ref.target}.#{inspect(ref.keys)}"}
        ],
        do: "#{reason} on #{name}"
  end

  defp expected?(%{columns: ["record_id"], keys: ["id"], target: target}, _),
    do: target != @blobs

  defp expected?(
         %{
           columns: ["blob_id", "attachment_type"],
           keys: ["id", "attachment_type"],
           target: @blobs
         },
         version
       ),
       do: version in [3, 4, 5]

  defp expected?(%{columns: ["blob_id"], keys: ["id"], target: @blobs}, version),
    do: version in [1, 2]

  defp expected?(_, _), do: false

  defp references(repo, prefix, tables) do
    sql = """
    SELECT src_ns.nspname, src.relname, fk.conname, dest_ns.nspname, dest.relname,
           ARRAY(SELECT a.attname::text FROM unnest(fk.conkey) WITH ORDINALITY AS k(num, pos)
                 JOIN pg_catalog.pg_attribute a ON a.attrelid = src.oid AND a.attnum = k.num
                 ORDER BY k.pos),
           ARRAY(SELECT a.attname::text FROM unnest(fk.confkey) WITH ORDINALITY AS k(num, pos)
                 JOIN pg_catalog.pg_attribute a ON a.attrelid = dest.oid AND a.attnum = k.num
                 ORDER BY k.pos),
           fk.convalidated,
           CASE fk.confdeltype WHEN 'a' THEN 'no action' WHEN 'c' THEN 'cascade' END,
           fk.confupdtype = 'a' AND NOT fk.condeferrable AND fk.confmatchtype = 's'
    FROM pg_catalog.pg_constraint fk
    JOIN pg_catalog.pg_class src ON src.oid = fk.conrelid
    JOIN pg_catalog.pg_namespace src_ns ON src_ns.oid = src.relnamespace
    JOIN pg_catalog.pg_class dest ON dest.oid = fk.confrelid
    JOIN pg_catalog.pg_namespace dest_ns ON dest_ns.oid = dest.relnamespace
    WHERE fk.contype = 'f'
      AND ((dest_ns.nspname = $1 AND dest.relname = 'honu_blobs')
        OR (src_ns.nspname = $1 AND src.relname = ANY($2::text[])))
    ORDER BY src_ns.nspname, src.relname, fk.conname
    """

    for [schema, table, name, target_schema, target, columns, keys, valid, delete, defaults] <-
          repo.query!(sql, [prefix, tables], log: false).rows,
        target == @blobs or "blob_id" in columns or "record_id" in columns do
      %{
        schema: schema,
        table: table,
        name: name,
        target_schema: target_schema,
        target: target,
        columns: columns,
        keys: keys,
        valid: valid,
        on_delete: delete,
        default_options: defaults
      }
    end
  end

  def version(repo, prefix, table) do
    {version, _} = metadata(repo, prefix, table)
    version
  end

  def metadata(repo, prefix, table) do
    sql = """
    SELECT pg_catalog.obj_description(c.oid, 'pg_class')
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = COALESCE($1::name, current_schema()) AND c.relname = $2 AND c.relkind = 'r'
    """

    case repo.query!(sql, [prefix, table], log: false).rows do
      [] ->
        {0, nil}

      [["Honu v" <> tag]] ->
        case Integer.parse(tag) do
          {version, ""} -> {version, nil}
          {version, "\n" <> comment} -> {version, comment}
          _ -> raise ArgumentError, "unrecognized Honu version on #{prefix}.#{table}"
        end

      [[comment]] ->
        {1, comment}
    end
  end

  def mark(repo, prefix, table, version, original) do
    comment =
      if version == 1,
        do: original,
        else: Enum.join(["Honu v#{version}" | List.wrap(original)], "\n")

    sql = "SELECT pg_catalog.format('COMMENT ON TABLE %I.%I IS %L', $1::text, $2::text, $3::text)"
    [[statement]] = repo.query!(sql, [prefix, table, comment], log: false).rows
    repo.query!(statement, [], log: false)
    :ok
  end
end
