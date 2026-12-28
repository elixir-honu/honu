defmodule Honu.MigrationTest do
  use HonuTest.DataCase, async: false

  alias Ecto.Migrator
  alias Honu.Migration
  alias Honu.Migrations.Generator
  alias HonuTest.Book
  alias HonuTest.LegacyBook
  alias HonuTest.User

  @tables %{
    "honu_book_attachments" => %{"cover" => :one, "pages" => :many},
    "honu_user_attachments" => %{"avatar" => :one, "documents" => :many}
  }

  setup_all do
    unless Code.ensure_loaded?(Repo.Migrations.User),
      do: Code.require_file("priv/repo/migrations/00000000000001_user.exs")

    unless Code.ensure_loaded?(Repo.Migrations.Book),
      do: Code.require_file("priv/repo/migrations/00000000000002_book.exs")

    :ok
  end

  setup do
    prefix = "honu_#{System.unique_integer([:positive])}"
    Repo.query!("CREATE SCHEMA #{prefix}")
    opts = [prefix: prefix, migration_lock: false, log: false]
    %{prefix: prefix, opts: opts}
  end

  describe "generation" do
    test "combines reflection with filtered plain Ecto associations" do
      assert Generator.tables([User, Book]) == @tables
      assert Generator.tables([LegacyBook]) == %{"honu_book_attachments" => %{"cover" => :one}}
      assert Generator.tables([LegacyBook, Book, User]) == @tables
    end

    test "a generated install works after its parent schema is removed", context do
      former = Module.concat(__MODULE__, "FormerParent")

      Module.create(
        former,
        quote do
          use Ecto.Schema
          use Honu.Schema

          schema "former_parents" do
            has_one_attached :photo, HonuTest.UserAttachment
          end
        end,
        Macro.Env.location(__ENV__)
      )

      body =
        try do
          Generator.install([former])
        after
          :code.delete(former)
          :code.purge(former)
        end

      refute Code.ensure_loaded?(former)
      refute body =~ "FormerParent"
      assert body =~ ~s("photo" => :one)
      Repo.query!("CREATE TABLE #{context.prefix}.former_parents (id bigint PRIMARY KEY)")
      assert :ok = migrate(context, 1, body)
      assert version(context.prefix, "honu_user_attachments") == 2
    end

    @tag :tmp_dir
    test "dry-run lists the available fields without writing to disk", context do
      legacy(context)

      output =
        ExUnit.CaptureIO.capture_io(fn ->
          Mix.Tasks.Honu.Gen.Migration.run([
            "--dry-run",
            "--prefix",
            context.prefix,
            "--migrations-path",
            context.tmp_dir
          ])
        end)

      assert output =~ ~s("cover" => :one)
      assert output =~ ~s("documents" => :many)
      assert File.ls!(context.tmp_dir) == []
      assert version(context.prefix) == 1
    end

    test "catalog-only tables need a review and missing references stay visible", context do
      legacy(context)
      %{prefix: prefix} = context
      Repo.query!("ALTER TABLE #{prefix}.honu_book_attachments RENAME TO custom_pages")
      {tables, issues} = Generator.discover(Repo, prefix, [Book, User])
      assert tables == Map.put(@tables, "custom_pages", %{})
      assert Enum.any?(issues, &(&1 =~ "custom_pages" and &1 =~ "unexpected"))
      assert Enum.any?(issues, &(&1 =~ "honu_book_attachments" and &1 =~ "missing"))

      assert_raise ArgumentError, ~r/custom_pages/, fn ->
        migrate(context, 3, Generator.upgrade(tables))
      end

      corrected =
        Map.put(
          Map.delete(@tables, "honu_book_attachments"),
          "custom_pages",
          @tables["honu_book_attachments"]
        )

      assert :ok = migrate(context, 3, Generator.upgrade(corrected))
      assert version(prefix, "custom_pages") == 2
    end

    @tag :tmp_dir
    test "the Mix task writes a pinned Ecto migration that can be replayed", context do
      legacy(context)
      %{prefix: prefix, tmp_dir: dir, opts: opts} = context

      editor = System.get_env("ECTO_EDITOR")
      System.delete_env("ECTO_EDITOR")
      if editor, do: on_exit(fn -> System.put_env("ECTO_EDITOR", editor) end)

      Mix.Tasks.Honu.Gen.Migration.run([
        "--repo",
        "HonuTest.Repo",
        "--prefix",
        prefix,
        "--migrations-path",
        dir,
        "--schema",
        "HonuTest.User",
        "--schema",
        "HonuTest.Book"
      ])

      [path] = Path.wildcard(Path.join(dir, "*_upgrade_honu_to_v2.exs"))
      text = File.read!(path)
      assert text =~ "from: 1"
      assert text =~ "to: 2"
      assert text =~ ~s("cover" => :one)
      assert text =~ ~s("documents" => :many)
      refute text =~ "HonuTest.Book"
      refute text =~ "__schema__"
      assert version(prefix) == 1
      [{module, _}] = Code.compile_file(path)

      on_exit(fn ->
        :code.delete(module)
        :code.purge(module)
      end)

      assert :ok = Migrator.up(Repo, 3, module, opts)
      assert version(prefix) == 2
      assert :ok = Migrator.down(Repo, 3, module, opts)
      assert version(prefix) == 1
    end
  end

  describe "upgrade" do
    test "legacy replay, repeated upgrades and downgrade preserve data and comments", context do
      %{prefix: prefix, opts: opts} = context
      assert version(prefix) == 0
      legacy(context)
      assert version(prefix) == 1
      Repo.query!("COMMENT ON TABLE #{prefix}.honu_blobs IS 'customer''s note'")

      Repo.query!(
        "INSERT INTO #{prefix}.users (username, inserted_at, updated_at) VALUES ('Ada', now(), now())"
      )

      Repo.query!("""
      INSERT INTO #{prefix}.honu_blobs (id, key, filename, byte_size, checksum, inserted_at, updated_at)
      VALUES (gen_random_uuid(), 'keep-this-key', 'photo.jpg', 10, 'existing-checksum', now(), now())
      """)

      Repo.query!("""
      INSERT INTO #{prefix}.honu_user_attachments (id, name, blob_id, record_id, inserted_at, updated_at)
      SELECT gen_random_uuid(), 'avatar', b.id, u.id, now(), now()
      FROM #{prefix}.honu_blobs b CROSS JOIN #{prefix}.users u
      """)

      migration = compile_change(Generator.upgrade(@tables))
      assert :ok = Migrator.up(Repo, 3, migration, opts)
      assert :ok = Migrator.up(Repo, 4, migration, opts)
      for table <- ["honu_blobs" | Map.keys(@tables)], do: assert(version(prefix, table) == 2)
      assert version("public") == 1

      assert :ok = Migrator.down(Repo, 4, migration, opts)
      assert :ok = Migrator.down(Repo, 3, migration, opts)
      for table <- ["honu_blobs" | Map.keys(@tables)], do: assert(version(prefix, table) == 1)

      assert Repo.query!("SELECT obj_description('#{prefix}.honu_blobs'::regclass)").rows == [
               ["customer's note"]
             ]

      assert Repo.query!("""
             SELECT u.username, a.name, b.key, b.checksum
             FROM #{prefix}.users u
             JOIN #{prefix}.honu_user_attachments a ON a.record_id = u.id
             JOIN #{prefix}.honu_blobs b ON a.blob_id = b.id
             """).rows == [["Ada", "avatar", "keep-this-key", "existing-checksum"]]

      assert :ok = Migrator.up(Repo, 3, migration, opts)
      assert version(prefix) == 2
    end

    test "unexpected, missing, unvalidated and cross-schema references abort together", context do
      legacy(context)
      %{prefix: prefix} = context

      Repo.query!(
        "ALTER TABLE #{prefix}.honu_book_attachments DROP CONSTRAINT honu_book_attachments_blob_id_fkey"
      )

      Repo.query!("CREATE TABLE #{prefix}.other (blob_id uuid)")

      Repo.query!(
        "ALTER TABLE #{prefix}.other ADD CONSTRAINT old_link FOREIGN KEY (blob_id) REFERENCES #{prefix}.honu_blobs(id) NOT VALID"
      )

      Repo.query!("CREATE SCHEMA #{prefix}_other")

      Repo.query!(
        "CREATE TABLE #{prefix}_other.files (blob_id uuid REFERENCES #{prefix}.honu_blobs(id))"
      )

      error =
        assert_raise ArgumentError, fn -> migrate(context, 3, Generator.upgrade(@tables)) end

      assert error.message =~ "missing"
      assert error.message =~ "honu_book_attachments"
      assert error.message =~ "unexpected"
      assert error.message =~ "unvalidated"
      assert error.message =~ "old_link"
      assert error.message =~ "cross-schema"
      assert error.message =~ "#{prefix}_other.files"
      assert version(prefix) == 1
      assert version(prefix, "other") == 1
      assert version(prefix, "honu_user_attachments") == 1
    end

    test "checks both column lists of a composite foreign key", context do
      legacy(context)
      %{prefix: prefix} = context
      Repo.query!("ALTER TABLE #{prefix}.honu_blobs ADD UNIQUE (id, key)")
      Repo.query!("ALTER TABLE #{prefix}.honu_book_attachments ADD COLUMN storage_key varchar")

      Repo.query!("""
      ALTER TABLE #{prefix}.honu_book_attachments
        ADD CONSTRAINT inconsistent_link FOREIGN KEY (blob_id, storage_key)
        REFERENCES #{prefix}.honu_blobs(id, key)
      """)

      error =
        assert_raise ArgumentError, fn -> migrate(context, 3, Generator.upgrade(@tables)) end

      assert error.message =~ "inconsistent_link"
      assert error.message =~ "storage_key"
      assert version(prefix) == 1
    end

    test "duplicate foreign keys are reported before any table changes", context do
      legacy(context)
      %{prefix: prefix} = context

      Repo.query!(
        "ALTER TABLE #{prefix}.honu_user_attachments ADD CONSTRAINT duplicate_blob FOREIGN KEY (blob_id) REFERENCES #{prefix}.honu_blobs(id)"
      )

      assert_raise ArgumentError, ~r/duplicate.*honu_user_attachments.blob_id/, fn ->
        migrate(context, 3, Generator.upgrade(@tables))
      end

      assert version(prefix) == 1
    end

    test "a version on the blob table alone does not certify the other tables", context do
      legacy(context)
      %{prefix: prefix} = context
      Repo.query!("COMMENT ON TABLE #{prefix}.honu_blobs IS 'Honu v2'")

      assert_raise ArgumentError, ~r/honu_user_attachments=1/, fn ->
        migrate(context, 3, Generator.upgrade(@tables))
      end

      assert version(prefix) == 2
      assert version(prefix, "honu_user_attachments") == 1
    end

    test "a missing blob table cannot become a fresh installation by accident", context do
      assert_raise ArgumentError, ~r/missing .*honu_blobs/, fn ->
        migrate(context, 1, Generator.upgrade(%{}))
      end

      assert version(context.prefix) == 0
    end

    test "a foreign key to a different column cannot substitute for blob_id", context do
      legacy(context)
      %{prefix: prefix} = context
      Repo.query!("ALTER TABLE #{prefix}.honu_user_attachments RENAME COLUMN blob_id TO other_id")

      assert_raise ArgumentError, ~r/other_id/, fn ->
        migrate(context, 3, Generator.upgrade(@tables))
      end
    end

    test "unrecognized targets and invalid fields cannot change the installation", context do
      legacy(context)

      for {to, fields} <- [{3, %{"avatar" => :one}}, {2, %{"avatar" => :unknown}}] do
        assert_raise ArgumentError, fn ->
          migrate(
            context,
            3,
            "Honu.Migration.upgrade(from: 1, to: #{to}, tables: %{\"honu_user_attachments\" => #{inspect(fields)}})"
          )
        end
      end

      assert version(context.prefix) == 1
    end
  end

  describe "installation" do
    test "refuses to roll back creation of a table containing attachments", context do
      %{prefix: prefix, opts: opts} = context
      Repo.query!("CREATE TABLE #{prefix}.users (id bigint PRIMARY KEY)")
      install = compile_change(Generator.install([User]))
      assert :ok = Migrator.up(Repo, 1, install, opts)

      Repo.query!(
        "INSERT INTO #{prefix}.honu_user_attachments (id, name, inserted_at, updated_at) VALUES (gen_random_uuid(), 'avatar', now(), now())"
      )

      assert_raise ArgumentError, ~r/nonempty table/, fn ->
        Migrator.down(Repo, 1, install, opts)
      end

      assert version(prefix) == 2
      assert Repo.query!("SELECT name FROM #{prefix}.honu_user_attachments").rows == [["avatar"]]
    end

    test "creates the base tables and adds a UUID table later with literal configuration",
         context do
      %{prefix: prefix, opts: opts} = context
      Repo.query!("CREATE TABLE #{prefix}.users (id bigint PRIMARY KEY)")
      Repo.query!("CREATE TABLE #{prefix}.assets (id uuid PRIMARY KEY)")
      install = compile_change(Generator.install([User]))
      assert :ok = Migrator.up(Repo, 1, install, opts)
      assert version(prefix) == 2
      assert version(prefix, "honu_user_attachments") == 2

      add =
        compile_change("""
        Honu.Migration.add_table("custom_assets", version: 2, parent: "assets", type: :binary_id,
          updated_at: false, fields: %{"photo" => :one})
        """)

      assert :ok = Migrator.up(Repo, 2, add, opts)
      assert version(prefix, "custom_assets") == 2

      columns =
        Repo.query!(
          "SELECT column_name, data_type FROM information_schema.columns WHERE table_schema = $1 AND table_name = 'custom_assets'",
          [prefix]
        ).rows

      assert ["record_id", "uuid"] in columns
      refute Enum.any?(columns, fn [name, _] -> name == "updated_at" end)
      assert :ok = Migrator.down(Repo, 2, add, opts)
      assert version(prefix, "custom_assets") == 0
      assert :ok = Migrator.down(Repo, 1, install, opts)
      assert version(prefix) == 0
    end
  end

  defp legacy(%{opts: opts}) do
    assert :ok = Migrator.up(Repo, 1, Repo.Migrations.User, opts)
    assert :ok = Migrator.up(Repo, 2, Repo.Migrations.Book, opts)
  end

  defp version(prefix, table \\ "honu_blobs") do
    Migration.migrated_version(Repo, prefix: prefix, table: table)
  end

  defp migrate(%{opts: opts}, version, change) do
    Migrator.up(Repo, version, compile_change(change), opts)
  end

  defp compile_change(body) do
    name = Module.concat(__MODULE__, "Migration#{System.unique_integer([:positive])}")

    [{module, _}] =
      Code.compile_string("""
      defmodule #{inspect(name)} do
        use Ecto.Migration

        def change do
          #{body}
        end
      end
      """)

    on_exit(fn ->
      :code.delete(module)
      :code.purge(module)
    end)

    module
  end
end
