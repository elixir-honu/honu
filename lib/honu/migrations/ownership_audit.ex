defmodule Honu.Migrations.OwnershipAudit do
  @moduledoc false

  import Honu.Migrations.Catalog, only: [qualified: 2]

  def check!(repo, prefix, tables, links, direction) do
    blobs = qualified(prefix, "honu_blobs")

    if direction == :down do
      reject!(
        repo,
        "SELECT id::text FROM #{blobs} WHERE status NOT IN ('attached', 'deleted') LIMIT 1",
        [],
        "cannot downgrade #{blobs} with an upload, staged blob or purge in progress"
      )
    end

    for {name, fields} <- tables do
      table = qualified(prefix, name)
      parent = qualified(prefix, Map.fetch!(links, name).parent)
      check_table!(repo, table, fields, blobs, parent)
    end

    owners =
      [
        "SELECT NULL::uuid AS blob_id WHERE false"
        | for(name <- Map.keys(tables), do: "SELECT blob_id FROM #{qualified(prefix, name)}")
      ]
      |> Enum.join(" UNION ALL ")

    sql = """
    SELECT b.id::text,
           CASE WHEN count(o.blob_id) > 1 THEN 'multiple owners'
                WHEN b.deleted_at IS NOT NULL THEN 'deletion mark on a referenced blob'
                ELSE 'ambiguous orphan' END
    FROM #{blobs} b LEFT JOIN (#{owners}) o ON o.blob_id = b.id
    GROUP BY b.id
    HAVING count(o.blob_id) <> CASE WHEN b.deleted_at IS NULL THEN 1 ELSE 0 END
    LIMIT 1
    """

    case repo.query!(sql).rows do
      [] ->
        :ok

      [[id, reason]] ->
        action = if direction == :down, do: "downgrade", else: "upgrade"
        raise ArgumentError, "cannot #{action} #{blobs}, #{reason} for blob #{id}"
    end
  end

  defp check_table!(repo, table, fields, blobs, parent) do
    reject!(
      repo,
      """
      SELECT a.id::text FROM #{table} a
      LEFT JOIN #{blobs} b ON a.blob_id = b.id
      LEFT JOIN #{parent} p ON a.record_id = p.id
      WHERE b.id IS NULL OR p.id IS NULL LIMIT 1
      """,
      [],
      "invalid reference on #{table}"
    )

    reject!(
      repo,
      """
      SELECT id::text FROM #{table} WHERE name IS NULL OR name <> ALL($1::text[]) LIMIT 1
      """,
      [Map.keys(fields)],
      "unknown field on #{table}"
    )

    singular = for {name, :one} <- fields, do: name

    if singular != [] do
      reject!(
        repo,
        """
        SELECT record_id::text FROM #{table} WHERE name = ANY($1::text[])
        GROUP BY record_id, name HAVING count(*) > 1 LIMIT 1
        """,
        [singular],
        "duplicate singular field on #{table} for parent"
      )
    end
  end

  defp reject!(repo, sql, params, reason) do
    case repo.query!(sql, params).rows do
      [] -> :ok
      [[id]] -> raise ArgumentError, "#{reason} #{id}"
    end
  end
end
