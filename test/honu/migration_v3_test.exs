defmodule Honu.MigrationV3Test do
  use HonuTest.MigrationCase, async: false

  alias Honu.Migrations.Generator
  alias HonuTest.Book
  alias HonuTest.User

  @moduletag :commit
  @books "honu_book_attachments"
  @users "honu_user_attachments"

  describe "a populated installation" do
    setup context do
      legacy(context)
      %{prefix: prefix} = context
      Repo.query!("INSERT INTO #{prefix}.users (inserted_at, updated_at) VALUES (now(), now())")
      Repo.query!("INSERT INTO #{prefix}.books (inserted_at, updated_at) VALUES (now(), now())")
      %{upgrade: compile_change(Generator.upgrade(tables()))}
    end

    test "upgrades existing timestamps without adding missing ones or changing unrelated columns",
         context do
      %{prefix: prefix, opts: opts, upgrade: upgrade} = context

      Repo.query!(
        "ALTER TABLE #{prefix}.#{@users} DROP COLUMN updated_at, ADD COLUMN reviewed_at timestamp(0)"
      )

      assert :ok = Migrator.up(Repo, 3, upgrade, opts)

      assert precisions(prefix, "honu_blobs") == %{
               "inserted_at" => 6,
               "updated_at" => 6,
               "deleted_at" => 6,
               "expires_at" => 6
             }

      assert precisions(prefix, @users) == %{"inserted_at" => 6, "reviewed_at" => 0}
      assert precisions(prefix, @books) == %{"inserted_at" => 6, "updated_at" => 6}
      assert precisions(prefix, "users") == %{"inserted_at" => 0, "updated_at" => 0}
    end

    test "preserves data, application indexes and deletion times across replay", context do
      %{prefix: prefix, opts: opts, upgrade: upgrade} = context
      page = blob(prefix)
      avatar = blob(prefix)
      removed = blob(prefix)
      attach(prefix, @books, "pages", page)
      attach(prefix, @users, "avatar", avatar)
      Repo.query!("UPDATE #{prefix}.#{@books} SET page_number = 17")

      Repo.query!(
        "UPDATE #{prefix}.honu_blobs SET deleted_at = '2025-01-02 03:04:05' WHERE id = $1",
        [removed]
      )

      Repo.query!("COMMENT ON TABLE #{prefix}.#{@books} IS 'page numbers'")

      Repo.query!(
        "ALTER TABLE #{prefix}.#{@books} RENAME CONSTRAINT honu_book_attachments_blob_id_fkey TO page_blob"
      )

      before = rows(prefix)

      assert :ok = Migrator.up(Repo, 3, upgrade, opts)
      assert :ok = Migrator.up(Repo, 4, upgrade, opts)
      assert state(prefix, page) == ["attached", @books, nil]
      assert state(prefix, avatar) == ["attached", @users, nil]
      assert state(prefix, removed) == ["deleted", nil, ~U[2025-01-02 03:04:05.000000Z]]
      assert rows(prefix) == before
      assert Repo.query!("SELECT page_number FROM #{prefix}.#{@books}").rows == [[17]]

      assert Repo.query!("SELECT obj_description('#{prefix}.#{@books}'::regclass)").rows == [
               ["Honu v3\npage numbers"]
             ]

      assert version(prefix) == 3
      assert version("public") == 5

      assert :ok = Migrator.down(Repo, 4, upgrade, opts)
      assert :ok = Migrator.down(Repo, 3, upgrade, opts)
      assert version(prefix) == 1
      assert rows(prefix) == before

      assert Repo.query!("SELECT obj_description('#{prefix}.#{@books}'::regclass)").rows == [
               ["page numbers"]
             ]

      assert :ok = Migrator.up(Repo, 3, upgrade, opts)
      another = blob(prefix, @books)
      attach(prefix, @books, "pages", another)

      assert_error(:unique_violation, fn ->
        Repo.query!("UPDATE #{prefix}.#{@books} SET page_number = 17 WHERE blob_id = $1", [
          another
        ])
      end)
    end

    test "ordinary Ecto preloads recognize attachments created before the upgrade", context do
      %{prefix: prefix, opts: opts, upgrade: upgrade} = context
      avatar = blob(prefix)
      page = blob(prefix)
      attach(prefix, @users, "avatar", avatar)
      attach(prefix, @books, "pages", page)

      assert :ok = Migrator.up(Repo, 3, upgrade, opts)

      Repo.query!("UPDATE #{prefix}.honu_blobs SET checksum = md5(key)")
      upgrade_from_v3(context)
      user = Repo.one!(User, prefix: prefix) |> Repo.preload(avatar: :blob)
      book = Repo.one!(Book, prefix: prefix) |> Repo.preload(pages: :blob)
      assert Honu.attached?(user.avatar)
      assert Honu.attached?(book.pages)
      assert user.avatar.blob.id == Ecto.UUID.load!(avatar)
      assert user.avatar.blob.attachment_type == @users
      assert [entry] = book.pages
      assert entry.blob.id == Ecto.UUID.load!(page)
      assert entry.blob.attachment_type == @books
    end

    test "the generator uses the installed version and can return to version 2", context do
      %{prefix: prefix, opts: opts} = context

      assert :ok =
               migrate(
                 context,
                 3,
                 "Honu.Migration.upgrade(from: 1, to: 2, tables: #{inspect(tables())})"
               )

      args = ["--dry-run", "--prefix", prefix]
      body = ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Honu.Gen.Migration.run(args) end)
      assert body =~ "from: 2"
      assert body =~ "to: 3"
      upgrade = compile_change(body)
      assert precisions(prefix, @books) == %{"inserted_at" => 0, "updated_at" => 0}
      assert :ok = Migrator.up(Repo, 4, upgrade, opts)
      assert precisions(prefix, @books) == %{"inserted_at" => 6, "updated_at" => 6}

      next = ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Honu.Gen.Migration.run(args) end)
      assert next =~ "Honu.Migration.upgrade(from: 3, to: 4)"

      assert :ok = Migrator.down(Repo, 4, upgrade, opts)
      assert version(prefix) == 2
      assert version(prefix, @books) == 2
      assert precisions(prefix, @books) == %{"inserted_at" => 6, "updated_at" => 6}
    end

    test "rejects ambiguous orphans, contradictory marks and owners in two tables", context do
      %{prefix: prefix} = context
      id = blob(prefix)
      refuse(context, ~r/orphan/)
      attach(prefix, @books, "pages", id)
      Repo.query!("UPDATE #{prefix}.honu_blobs SET deleted_at = now()")
      refuse(context, ~r/deletion mark/)
      Repo.query!("UPDATE #{prefix}.honu_blobs SET deleted_at = NULL")
      attach(prefix, @users, "avatar", id)
      refuse(context, ~r/multiple owners/)
      assert length(rows(prefix)) == 1
    end

    test "rejects missing references, undeclared fields and duplicate singular fields", context do
      %{prefix: prefix} = context
      attach(prefix, @books, "pages", nil)
      refuse(context, ~r/invalid reference/)
      Repo.query!("DELETE FROM #{prefix}.#{@books}")
      attach(prefix, @users, "portrait", blob(prefix))
      refuse(context, ~r/unknown field/)
      Repo.query!("UPDATE #{prefix}.#{@users} SET name = 'avatar'")
      attach(prefix, @users, "avatar", blob(prefix))
      refuse(context, ~r/duplicate singular/)
    end

    test "locks every attachment table before checking for orphans", context do
      %{prefix: prefix, opts: opts} = context
      blob(prefix)

      upgrade =
        compile_change("""
        execute("SET LOCAL lock_timeout = '100ms'", "SELECT 1")
        #{Generator.upgrade(tables())}
        """)

      Postgrex.transaction(observer(), fn conn ->
        Postgrex.query!(conn, "LOCK TABLE #{prefix}.#{@users} IN ROW EXCLUSIVE MODE", [])
        assert_error(:lock_not_available, fn -> Migrator.up(Repo, 3, upgrade, opts) end)
      end)

      refuse(context, ~r/orphan/)
    end

    test "replay checks for a disabled trigger or a missing index", context do
      %{prefix: prefix, opts: opts, upgrade: upgrade} = context
      assert :ok = Migrator.up(Repo, 3, upgrade, opts)
      Repo.query!("ALTER TABLE #{prefix}.#{@books} DISABLE TRIGGER honu_detach")

      assert_raise ArgumentError, ~r/disabled Honu trigger/, fn ->
        Migrator.up(Repo, 4, upgrade, opts)
      end

      Repo.query!("ALTER TABLE #{prefix}.#{@books} ENABLE TRIGGER honu_detach")
      Repo.query!("DROP INDEX #{prefix}.#{@books}_honu_singular")

      assert_raise ArgumentError, ~r/honu_singular/, fn ->
        Migrator.up(Repo, 4, upgrade, opts)
      end
    end

    test "a failure after backfill rolls back DDL, records and version markers", context do
      %{prefix: prefix, upgrade: upgrade, opts: opts} = context
      attach(prefix, @books, "cover", blob(prefix))
      before = rows(prefix)
      Repo.query!("ALTER TABLE #{prefix}.#{@users} ADD COLUMN attachment_type text")
      assert_error(:duplicate_column, fn -> Migrator.up(Repo, 3, upgrade, opts) end)
      assert version(prefix) == 1
      assert version(prefix, @books) == 1
      assert rows(prefix) == before
      Repo.query!("ALTER TABLE #{prefix}.#{@users} DROP COLUMN attachment_type")
      assert :ok = Migrator.up(Repo, 3, upgrade, opts)
    end

    test "downgrade refuses leases, staged uploads and stranded claims", context do
      %{prefix: prefix, upgrade: upgrade, opts: opts} = context
      assert :ok = Migrator.up(Repo, 3, upgrade, opts)
      id = blob(prefix, @users)

      for {status, attrs} <- [
            {"uploading",
             "attachment_type = NULL, expires_at = now(), operation_id = gen_random_uuid()"},
            {"purging", "deleted_at = now()"},
            {"staged", "deleted_at = NULL, operation_id = NULL"},
            {"attached", "attachment_type = '#{@users}', expires_at = NULL"}
          ] do
        Repo.query!("UPDATE #{prefix}.honu_blobs SET status = '#{status}', #{attrs}")

        assert_raise ArgumentError, ~r/cannot downgrade/, fn ->
          Migrator.down(Repo, 3, upgrade, opts)
        end

        assert version(prefix) == 3
        assert [^status, _, _] = state(prefix, id)
      end

      attach(prefix, @users, "avatar", id)
      assert :ok = Migrator.down(Repo, 3, upgrade, opts)
      Repo.query!("DELETE FROM #{prefix}.honu_blobs")
      assert Repo.query!("SELECT id FROM #{prefix}.#{@users}").rows == []
    end
  end

  describe "database enforcement" do
    setup %{prefix: prefix} = context do
      Repo.query!("CREATE TABLE #{prefix}.users (id bigint PRIMARY KEY)")
      Repo.query!("CREATE TABLE #{prefix}.books (id bigint PRIMARY KEY)")
      Repo.query!("INSERT INTO #{prefix}.users VALUES (1)")
      Repo.query!("INSERT INTO #{prefix}.books VALUES (1)")
      assert :ok = migrate(context, 1, Generator.install([Book, User], 3))
      :ok
    end

    test "a fresh installation uses microsecond precision for blobs and attachments", %{
      prefix: prefix
    } do
      assert precisions(prefix, "honu_blobs") == %{
               "inserted_at" => 6,
               "updated_at" => 6,
               "deleted_at" => 6,
               "expires_at" => 6
             }

      assert precisions(prefix, @users) == %{"inserted_at" => 6, "updated_at" => 6}
    end

    test "enforces one owner within and across tables and protects referenced blobs", %{
      prefix: prefix
    } do
      id = blob(prefix, @books)
      attach(prefix, @books, "cover", id)
      assert_error(:unique_violation, fn -> attach(prefix, @books, "pages", id) end)
      assert_error(:foreign_key_violation, fn -> attach(prefix, @users, "avatar", id) end)

      assert_error(:unique_violation, fn ->
        attach(prefix, @books, "cover", blob(prefix, @books))
      end)

      assert_error(:foreign_key_violation, fn ->
        Repo.query!("DELETE FROM #{prefix}.honu_blobs WHERE id = $1", [id])
      end)

      assert_error(:foreign_key_violation, fn ->
        Repo.query!(
          "UPDATE #{prefix}.honu_blobs SET status = 'deleted', attachment_type = NULL, deleted_at = now() WHERE id = $1",
          [id]
        )
      end)

      assert state(prefix, id) == ["attached", @books, nil]
    end

    test "rejects inconsistent statuses and missing references", %{prefix: prefix} do
      id = blob(prefix, @users)

      for change <- [
            "status = 'missing'",
            "attachment_type = NULL",
            "deleted_at = now()",
            "operation_id = gen_random_uuid()",
            "expires_at = now()",
            "status = 'staged', attachment_type = NULL",
            "status = 'uploading', attachment_type = NULL, expires_at = now()",
            "status = 'purging', attachment_type = NULL, deleted_at = now()"
          ] do
        assert_error(:check_violation, fn ->
          Repo.query!("UPDATE #{prefix}.honu_blobs SET #{change}")
        end)
      end

      assert_error(:check_violation, fn -> attach(prefix, @users, "avatar", nil) end)
      attach(prefix, @users, "avatar", id)

      assert_error(:check_violation, fn ->
        Repo.query!("UPDATE #{prefix}.#{@users} SET record_id = NULL")
      end)

      assert_error(:check_violation, fn ->
        Repo.query!("UPDATE #{prefix}.#{@users} SET attachment_type = '#{@books}'")
      end)
    end

    test "a second connection observes the deletion mark only after commit", %{prefix: prefix} do
      id = blob(prefix, @users)
      attach(prefix, @users, "avatar", id)
      conn = observer()

      read = fn ->
        Postgrex.query!(
          conn,
          """
          SELECT b.status, a.name FROM #{prefix}.honu_blobs b
          LEFT JOIN #{prefix}.#{@users} a ON a.blob_id = b.id WHERE b.id = $1
          """,
          [id]
        ).rows
      end

      assert {:ok, :detached} =
               Repo.transact(fn ->
                 Repo.query!("DELETE FROM #{prefix}.#{@users} WHERE blob_id = $1", [id])
                 assert ["deleted", nil, %DateTime{}] = state(prefix, id)
                 assert read.() == [["attached", "avatar"]]
                 {:ok, :detached}
               end)

      assert read.() == [["deleted", nil]]
    end

    test "a real replacement marks only the old blob and rolls back with its attachment", %{
      prefix: prefix
    } do
      old = blob(prefix, @books)
      new = blob(prefix, @books)
      attach(prefix, @books, "pages", old)
      Repo.query!("UPDATE #{prefix}.#{@books} SET blob_id = blob_id, updated_at = now()")
      assert state(prefix, old) == ["attached", @books, nil]

      replace = fn -> Repo.query!("UPDATE #{prefix}.#{@books} SET blob_id = $1", [new]) end

      assert {:error, :undo} =
               Repo.transact(fn ->
                 replace.()
                 assert ["deleted", nil, %DateTime{}] = state(prefix, old)
                 {:error, :undo}
               end)

      assert state(prefix, old) == ["attached", @books, nil]
      assert Repo.query!("SELECT blob_id FROM #{prefix}.#{@books}").rows == [[old]]
      replace.()
      assert ["deleted", nil, %DateTime{}] = state(prefix, old)
      assert state(prefix, new) == ["attached", @books, nil]
    end

    test "bulk and parent deletes mark each old blob in the same transaction", %{prefix: prefix} do
      ids =
        for _ <- 1..3 do
          id = blob(prefix, @books)
          attach(prefix, @books, "pages", id)
          id
        end

      avatar = blob(prefix, @users)
      attach(prefix, @users, "avatar", avatar)

      assert {:error, :undo} =
               Repo.transact(fn ->
                 Repo.query!("DELETE FROM #{prefix}.users")
                 assert ["deleted", nil, %DateTime{}] = state(prefix, avatar)
                 {:error, :undo}
               end)

      assert state(prefix, avatar) == ["attached", @users, nil]
      assert %{num_rows: 3} = Repo.query!("DELETE FROM #{prefix}.#{@books}")
      for id <- ids, do: assert(["deleted", nil, %DateTime{}] = state(prefix, id))
      assert state(prefix, avatar) == ["attached", @users, nil]
      Repo.query!("DELETE FROM #{prefix}.users")
      assert ["deleted", nil, %DateTime{}] = state(prefix, avatar)
    end

    test "a later UUID table uses the same function and handles quoted field names", context do
      %{prefix: prefix} = context
      Repo.query!("CREATE TABLE #{prefix}.assets (id uuid PRIMARY KEY)")
      Repo.query!("INSERT INTO #{prefix}.assets VALUES (gen_random_uuid())")

      assert :ok =
               migrate(context, 2, """
               Honu.Migration.add_table("custom_assets", version: 3, parent: "assets", type: :binary_id,
                 updated_at: false, fields: %{"owner's photo" => :one})
               """)

      assert Repo.query!("""
             SELECT count(*), count(DISTINCT t.tgfoid)
             FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
             WHERE c.relnamespace = '#{prefix}'::regnamespace AND NOT t.tgisinternal
             """).rows == [[3, 1]]

      assert precisions(prefix, "custom_assets") == %{"inserted_at" => 6}
      id = blob(prefix, "custom_assets")

      Repo.query!(
        """
        INSERT INTO #{prefix}.custom_assets (id, name, record_id, blob_id, inserted_at)
        SELECT gen_random_uuid(), 'owner''s photo', id, $1, now() FROM #{prefix}.assets
        """,
        [id]
      )

      Repo.query!("DELETE FROM #{prefix}.assets")
      assert ["deleted", nil, %DateTime{}] = state(prefix, id)
    end
  end

  defp precisions(prefix, table) do
    result =
      Repo.query!(
        """
        SELECT column_name, datetime_precision
        FROM information_schema.columns
        WHERE table_schema = $1 AND table_name = $2 AND data_type = 'timestamp without time zone'
        """,
        [prefix, table]
      )

    Map.new(result.rows, fn [field, precision] -> {field, precision} end)
  end

  defp observer do
    opts = Keyword.take(Repo.config(), [:hostname, :port, :username, :password, :database])
    start_supervised!({Postgrex, opts})
  end

  defp tables, do: Generator.tables([Book, User])

  defp refuse(%{prefix: prefix, opts: opts, upgrade: upgrade}, message) do
    assert_raise ArgumentError, message, fn -> Migrator.up(Repo, 3, upgrade, opts) end
    assert version(prefix) == 1
  end

  defp assert_error(code, fun) do
    error = assert_raise Postgrex.Error, fun
    assert error.postgres.code == code
  end

  defp rows(prefix) do
    Repo.query!(
      "SELECT id, key, filename, checksum, deleted_at::timestamp(6), updated_at::timestamp(6) FROM #{prefix}.honu_blobs ORDER BY id"
    ).rows
  end

  defp state(prefix, id) do
    [row] =
      Repo.query!(
        "SELECT status, attachment_type, deleted_at AT TIME ZONE 'UTC' FROM #{prefix}.honu_blobs WHERE id = $1",
        [id]
      ).rows

    row
  end

  defp blob(prefix, owner \\ nil) do
    {columns, values, params} =
      if owner do
        {", status, attachment_type", ", 'attached', $1", [owner]}
      else
        {"", "", []}
      end

    [[id]] =
      Repo.query!(
        """
        INSERT INTO #{prefix}.honu_blobs (id, key, filename, byte_size, checksum, inserted_at, updated_at#{columns})
        VALUES (gen_random_uuid(), gen_random_uuid()::text, 'photo.jpg', 10, 'checksum', now(), now()#{values})
        RETURNING id
        """,
        params
      ).rows

    id
  end

  defp attach(prefix, table, name, id) do
    Repo.query!(
      """
      INSERT INTO #{prefix}.#{table} (id, name, blob_id, record_id, inserted_at, updated_at)
      VALUES (gen_random_uuid(), $1, $2, 1, now(), now())
      """,
      [name, id]
    )
  end
end
