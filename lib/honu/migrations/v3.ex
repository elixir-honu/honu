defmodule Honu.Migrations.V3 do
  @moduledoc false

  import Honu.Migrations.Catalog, only: [identifier: 1, qualified: 2]

  alias Honu.Migrations.Catalog
  alias Honu.Migrations.OwnershipAudit

  @blobs "honu_blobs"
  @function "honu_mark_deleted"

  def lock(repo, prefix, names) do
    targets = Enum.map_join([@blobs | names], ", ", &qualified(prefix, &1))
    repo.query!("LOCK TABLE #{targets} IN ACCESS EXCLUSIVE MODE")
  end

  def migrate(repo, prefix, tables, from, to) do
    names = Map.keys(tables)
    links = links!(repo, prefix, names, from)

    if to == 3 do
      OwnershipAudit.check!(repo, prefix, tables, links, :up)
      upgrade_timestamp_precision(repo, prefix, names)
      install(repo, prefix, names)

      for {name, fields} <- tables do
        add_table(repo, prefix, name, fields, links[name].blob_fk)
      end

      verify!(repo, prefix, tables)
    else
      verify_objects!(repo, prefix, tables)
      OwnershipAudit.check!(repo, prefix, tables, links, :down)

      for {name, fields} <- tables do
        remove_table(repo, prefix, name, fields, links[name].blob_fk)
      end

      drop_function(repo, prefix)

      repo.query!("""
      ALTER TABLE #{qualified(prefix, @blobs)}
        DROP COLUMN status, DROP COLUMN attachment_type, DROP COLUMN expires_at, DROP COLUMN operation_id
      """)

      Catalog.verify!(repo, prefix, names, to)
    end
  end

  defp upgrade_timestamp_precision(repo, prefix, names) do
    columns =
      repo.query!(
        """
        SELECT table_name, column_name
        FROM information_schema.columns
        WHERE table_schema = $1 AND table_name = ANY($2)
          AND data_type = 'timestamp without time zone' AND datetime_precision < 6
          AND (column_name IN ('inserted_at', 'updated_at')
               OR (table_name = 'honu_blobs' AND column_name = 'deleted_at'))
        ORDER BY table_name, column_name
        """,
        [prefix, [@blobs | names]]
      )

    for {table, fields} <- Enum.group_by(columns.rows, &hd/1, &List.last/1) do
      changes =
        Enum.map_join(fields, ", ", fn field ->
          "ALTER COLUMN #{identifier(field)} TYPE timestamp without time zone"
        end)

      repo.query!("ALTER TABLE #{qualified(prefix, table)} #{changes}")
    end
  end

  defp links!(repo, prefix, names, version) do
    refs = Catalog.verify!(repo, prefix, names, version)
    on_delete = if version == 3, do: "no action", else: "cascade"

    for {name, keys} <- Enum.group_by(refs, & &1.table), into: %{} do
      blob = Enum.find(keys, &(&1.target == @blobs))
      parent = Enum.find(keys, &(&1.target != @blobs))

      unless parent.on_delete == "cascade" and blob.on_delete == on_delete and
               blob.default_options do
        raise ArgumentError, "review nonstandard foreign key actions on #{prefix}.#{name}"
      end

      {name, %{parent: parent.target, blob_fk: blob.name}}
    end
  end

  def install(repo, prefix, names \\ []) do
    blobs = qualified(prefix, @blobs)

    repo.query!("""
    ALTER TABLE #{blobs}
      ADD COLUMN status text, ADD COLUMN attachment_type text,
      ADD COLUMN expires_at timestamp(6) without time zone, ADD COLUMN operation_id uuid
    """)

    repo.query!("UPDATE #{blobs} SET status = 'deleted' WHERE deleted_at IS NOT NULL")

    for name <- names do
      repo.query!(
        """
        UPDATE #{blobs} b SET status = 'attached', attachment_type = $1
        FROM #{qualified(prefix, name)} a WHERE b.id = a.blob_id
        """,
        [name]
      )
    end

    repo.query!("""
    ALTER TABLE #{blobs}
      ALTER COLUMN status SET NOT NULL,
      ADD CONSTRAINT honu_blob_owner UNIQUE (id, attachment_type),
      ADD CONSTRAINT honu_blob_lifecycle CHECK (
        CASE status
          WHEN 'uploading' THEN attachment_type IS NULL AND deleted_at IS NULL
            AND expires_at IS NOT NULL AND operation_id IS NOT NULL
          WHEN 'staged' THEN attachment_type IS NULL AND deleted_at IS NULL
            AND expires_at IS NOT NULL AND operation_id IS NULL
          WHEN 'attached' THEN attachment_type IS NOT NULL AND attachment_type <> '' AND deleted_at IS NULL
            AND expires_at IS NULL AND operation_id IS NULL
          WHEN 'deleted' THEN attachment_type IS NULL AND deleted_at IS NOT NULL
            AND expires_at IS NULL AND operation_id IS NULL
          WHEN 'purging' THEN attachment_type IS NULL AND deleted_at IS NOT NULL
            AND expires_at IS NOT NULL AND operation_id IS NOT NULL
          ELSE false
        END
      )
    """)

    repo.query!(
      "CREATE INDEX honu_blobs_expiry ON #{blobs} (expires_at, id) WHERE expires_at IS NOT NULL"
    )

    repo.query!(
      "CREATE INDEX honu_blobs_deleted ON #{blobs} (deleted_at, id) WHERE status = 'deleted'"
    )

    body = """
    BEGIN
      IF TG_OP = 'UPDATE' AND NEW.blob_id IS NOT DISTINCT FROM OLD.blob_id THEN
        RETURN NULL;
      END IF;

      UPDATE #{blobs}
      SET status = 'deleted', attachment_type = NULL,
          deleted_at = timezone('UTC', statement_timestamp())
      WHERE id = OLD.blob_id AND attachment_type = OLD.attachment_type AND status = 'attached';

      IF NOT FOUND THEN
        RAISE EXCEPTION 'Honu attachment has no matching owner for blob %', OLD.blob_id;
      END IF;
      RETURN NULL;
    END
    """

    repo.query!("""
    CREATE FUNCTION #{qualified(prefix, @function)}() RETURNS trigger
    LANGUAGE plpgsql SET search_path = pg_catalog AS #{literal(repo, body)}
    """)
  end

  def drop_function(repo, prefix) do
    repo.query!("DROP FUNCTION #{qualified(prefix, @function)}()")
  end

  def add_table(repo, prefix, name, fields, blob_fk \\ nil) do
    table = qualified(prefix, name)
    type = literal(repo, name)
    fk = identifier(blob_fk || "honu_attachment_blob")
    drop = if blob_fk, do: "DROP CONSTRAINT #{fk},", else: ""

    repo.query!("""
    ALTER TABLE #{table}
      #{drop}
      ADD COLUMN attachment_type text NOT NULL DEFAULT #{type},
      ADD CONSTRAINT honu_attachment_type CHECK (attachment_type = #{type}),
      ADD CONSTRAINT honu_attachment_refs CHECK (blob_id IS NOT NULL AND record_id IS NOT NULL),
      ADD CONSTRAINT honu_attachment_fields CHECK (name IN (#{literals(repo, Map.keys(fields))})),
      ADD CONSTRAINT #{fk} FOREIGN KEY (blob_id, attachment_type)
        REFERENCES #{qualified(prefix, @blobs)} (id, attachment_type) ON DELETE NO ACTION NOT DEFERRABLE
    """)

    repo.query!("CREATE UNIQUE INDEX #{identifier(index(name, "blob"))} ON #{table} (blob_id)")

    singular = for {field, :one} <- fields, do: field

    if singular != [] do
      repo.query!("""
      CREATE UNIQUE INDEX #{identifier(index(name, "singular"))}
        ON #{table} (record_id, name) WHERE name IN (#{literals(repo, singular)})
      """)
    end

    repo.query!("""
    CREATE TRIGGER honu_detach AFTER DELETE OR UPDATE OF blob_id ON #{table}
    FOR EACH ROW EXECUTE FUNCTION #{qualified(prefix, @function)}()
    """)
  end

  defp remove_table(repo, prefix, name, fields, blob_fk) do
    table = qualified(prefix, name)
    fk = identifier(blob_fk)

    repo.query!("DROP TRIGGER honu_detach ON #{table}")
    for idx <- indexes(name, fields), do: repo.query!("DROP INDEX #{qualified(prefix, idx)}")

    repo.query!("""
    ALTER TABLE #{table}
      DROP CONSTRAINT #{fk}, DROP CONSTRAINT honu_attachment_refs,
      DROP CONSTRAINT honu_attachment_fields, DROP COLUMN attachment_type,
      ADD CONSTRAINT #{fk} FOREIGN KEY (blob_id)
        REFERENCES #{qualified(prefix, @blobs)} (id) ON DELETE CASCADE
    """)
  end

  defp indexes(name, fields) do
    if :one in Map.values(fields) do
      [index(name, "blob"), index(name, "singular")]
    else
      [index(name, "blob")]
    end
  end

  def index(name, suffix) do
    index = "#{name}_honu_#{suffix}"

    if byte_size(index) > 63 do
      "honu_#{suffix}_" <> Base.encode16(:erlang.md5(name), case: :lower)
    else
      index
    end
  end

  defp literals(repo, values), do: Enum.map_join(Enum.sort(values), ", ", &literal(repo, &1))

  defp literal(repo, value) do
    [[literal]] =
      repo.query!("SELECT pg_catalog.quote_literal($1::text)", [value], log: false).rows

    literal
  end

  def verify!(repo, prefix, tables) do
    links!(repo, prefix, Map.keys(tables), 3)
    verify_objects!(repo, prefix, tables)
  end

  defp verify_objects!(repo, prefix, tables) do
    verify_table!(repo, prefix, @blobs, ["honu_blob_lifecycle", "honu_blob_owner"], [
      "honu_blobs_expiry",
      "honu_blobs_deleted"
    ])

    for {name, fields} <- tables do
      verify_table!(
        repo,
        prefix,
        name,
        ["honu_attachment_type", "honu_attachment_refs", "honu_attachment_fields"],
        indexes(name, fields)
      )

      sql = """
      SELECT 1 FROM pg_catalog.pg_trigger t
      JOIN pg_catalog.pg_proc p ON p.oid = t.tgfoid
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
      WHERE t.tgrelid = $1::text::regclass AND t.tgname = 'honu_detach' AND t.tgenabled IN ('O', 'A')
        AND n.nspname = $2 AND p.proname = 'honu_mark_deleted'
      """

      if repo.query!(sql, [qualified(prefix, name), prefix]).rows == [] do
        raise ArgumentError, "missing or disabled Honu trigger on #{prefix}.#{name}"
      end
    end

    :ok
  end

  defp verify_table!(repo, prefix, name, constraints, indexes) do
    sql = """
    SELECT 'constraint', conname FROM pg_catalog.pg_constraint
    WHERE conrelid = $1::text::regclass AND convalidated
    UNION ALL
    SELECT 'index', c.relname FROM pg_catalog.pg_index i JOIN pg_catalog.pg_class c ON c.oid = i.indexrelid
    WHERE i.indrelid = $1::text::regclass AND i.indisvalid AND ($2 OR i.indisunique)
    """

    installed = repo.query!(sql, [qualified(prefix, name), name == @blobs]).rows
    missing_constraints = constraints -- for(["constraint", value] <- installed, do: value)
    missing_indexes = indexes -- for(["index", value] <- installed, do: value)
    missing = missing_constraints ++ missing_indexes

    if missing != [] do
      raise ArgumentError,
            "missing Honu constraints or indexes on #{prefix}.#{name}: #{inspect(missing)}"
    end
  end
end
