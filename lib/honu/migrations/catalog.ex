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

  def inspect_tables(repo, prefix, tables) do
    sql = """
    SELECT src_ns.nspname, src.relname, fk.conname, dest_ns.nspname, dest.relname,
           ARRAY(SELECT a.attname::text FROM unnest(fk.conkey) WITH ORDINALITY AS k(num, pos)
                 JOIN pg_catalog.pg_attribute a ON a.attrelid = src.oid AND a.attnum = k.num
                 ORDER BY k.pos),
           ARRAY(SELECT a.attname::text FROM unnest(fk.confkey) WITH ORDINALITY AS k(num, pos)
                 JOIN pg_catalog.pg_attribute a ON a.attrelid = dest.oid AND a.attnum = k.num
                 ORDER BY k.pos),
           fk.convalidated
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

    rows = repo.query!(sql, [prefix, tables], log: false).rows

    candidates =
      for [^prefix, table, _, ^prefix, @blobs, _, _, _] <- rows, uniq: true, do: table

    problems = Enum.flat_map(rows, &reference_issues(&1, prefix, tables))

    keys =
      for [^prefix, table, _, ^prefix, target, [column], ["id"], _] <- rows,
          (column == "blob_id" and target == @blobs) or
            (column == "record_id" and target != @blobs),
          do: {table, column}

    counts = Enum.frequencies(keys)

    missing_or_duplicate =
      for table <- tables,
          column <- ["blob_id", "record_id"],
          count = Map.get(counts, {table, column}, 0),
          count != 1 do
        reason = if count == 0, do: "missing", else: "duplicate"
        "#{reason} reference for #{prefix}.#{table}.#{column}"
      end

    {candidates, problems ++ missing_or_duplicate}
  end

  defp reference_issues(
         [schema, table, constraint, target_schema, target, columns, keys, valid],
         prefix,
         tables
       ) do
    if target == @blobs or "blob_id" in columns or "record_id" in columns do
      name = "#{schema}.#{table} (#{constraint})"

      expected =
        case columns do
          ["blob_id"] -> target == @blobs and keys == ["id"]
          ["record_id"] -> target != @blobs and keys == ["id"]
          _ -> false
        end

      for {true, reason} <- [
            {schema != prefix or target_schema != prefix, "cross-schema reference"},
            {table not in tables or schema != prefix, "unexpected reference"},
            {not valid, "unvalidated reference"},
            {not expected,
             "unexpected column mapping #{inspect(columns)} -> #{target}.#{inspect(keys)}"}
          ],
          do: "#{reason} on #{name}"
    else
      []
    end
  end

  def verify!(repo, prefix, tables) do
    if version(repo, prefix, @blobs) == 0 do
      raise ArgumentError, "missing #{prefix}.honu_blobs, use install/1 for a fresh database"
    end

    {_, problems} = inspect_tables(repo, prefix, tables)

    if problems != [] do
      raise ArgumentError,
            "Honu migration inventory differs from PostgreSQL\n" <> Enum.join(problems, "\n")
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
    WHERE n.nspname = $1 AND c.relname = $2 AND c.relkind = 'r'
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
