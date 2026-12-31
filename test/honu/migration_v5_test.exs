defmodule Honu.MigrationV5Test do
  use HonuTest.MigrationCase, async: false

  alias Honu.Migrations.Catalog
  alias Honu.Migrations.Generator

  @moduletag :commit

  setup %{prefix: prefix} = context do
    Repo.query!("CREATE TABLE #{prefix}.parents (id bigint PRIMARY KEY)")

    assert :ok =
             migrate(context, 1, """
             Honu.Migration.install(version: 4)
             Honu.Migration.add_table("assets", version: 4, parent: "parents", type: :id,
               fields: %{"cover" => :one})
             """)

    Catalog.mark(Repo, prefix, "assets", 4, "custom")
    Catalog.mark(Repo, prefix, "honu_blobs", 4, "original")
    :ok
  end

  test "old schemas fail before reservation, cleanup or a claim", %{prefix: prefix} do
    for run <- [
          fn -> Honu.upload_blob("test/support/images/elixir.png", prefix: prefix) end,
          fn -> Honu.Tide.run(Repo, prefix: prefix) end,
          fn ->
            Honu.purge_blob(%Honu.Attachments.Blob{id: Ecto.UUID.generate(), key: "key"},
              prefix: prefix
            )
          end
        ] do
      error = assert_raise ArgumentError, ~r/version 5.*HonuTest.Repo/, run
      assert error.message =~ prefix
    end

    assert rows(prefix) == []
  end

  test "all states receive a literal, retain all other values and downgrade safely", %{
    prefix: prefix,
    opts: opts
  } do
    for status <- ~w(uploading staged attached deleted purging), do: insert(prefix, status)
    before = rows(prefix)
    module = compile_change(Generator.upgrade_services("archive"))
    assert :ok = Migrator.up(Repo, 2, module, opts)
    markers(prefix, 5)
    assert rows(prefix) == before

    assert [["archive", 5]] =
             Repo.query!("SELECT service_name, count(*) FROM #{prefix}.honu_blobs GROUP BY 1").rows

    for value <- [nil, "", "  "] do
      assert_raise Postgrex.Error, fn ->
        Repo.query!("UPDATE #{prefix}.honu_blobs SET service_name = $1", [value])
      end
    end

    assert :ok = Migrator.down(Repo, 2, module, opts)
    markers(prefix, 4)
    assert rows(prefix) == before
    assert :ok = Migrator.up(Repo, 2, module, opts)
    markers(prefix, 5)
  end

  test "a complete map is required even with a rollback name", %{prefix: prefix, opts: opts} do
    first = insert(prefix, "purging")
    second = insert(prefix, "attached")
    extra = Ecto.UUID.generate()
    before = rows(prefix)

    for body <- [
          Generator.upgrade_services(nil),
          mapped(%{first => "local"}),
          mapped(%{first => "local", extra => "remote"}),
          mapped(%{first => "local", second => "", extra => "remote"}),
          mapped(%{first => "local", second => "remote", extra => "remote"}),
          mapped(%{first => "local", String.upcase(first) => "remote", second => "local"})
        ] do
      assert_raise Ecto.MigrationError, fn -> Migrator.up(Repo, 2, compile_change(body), opts) end
      assert rows(prefix) == before
      markers(prefix, 4)
    end

    module = compile_change(mapped(%{first => "remote", second => "local"}))
    assert :ok = Migrator.up(Repo, 2, module, opts)

    assert [[^first, "remote"], [^second, "local"]] =
             Repo.query!(
               "SELECT id::text, service_name FROM #{prefix}.honu_blobs ORDER BY service_name DESC"
             ).rows

    assert_raise Ecto.MigrationError, ~r/legacy service/, fn ->
      Migrator.down(Repo, 2, module, opts)
    end

    markers(prefix, 5)
    assert rows(prefix) == before
    Repo.query!("DELETE FROM #{prefix}.honu_blobs WHERE status = 'purging'")
    assert :ok = Migrator.down(Repo, 2, module, opts)
    markers(prefix, 4)
  end

  test "empty databases replay with or without a production inventory", %{
    prefix: prefix,
    opts: opts
  } do
    for body <- [mapped(%{Ecto.UUID.generate() => "books"}), Generator.upgrade_services(nil)] do
      module = compile_change(body)
      assert :ok = Migrator.up(Repo, 2, module, opts)
      markers(prefix, 5)
      assert :ok = Migrator.down(Repo, 2, module, opts)
      markers(prefix, 4)
    end
  end

  test "failed verification and a later migration error both roll back DDL and markers", %{
    prefix: prefix,
    opts: opts
  } do
    insert(prefix, "deleted")

    Repo.query!("""
    CREATE FUNCTION #{prefix}.skip() RETURNS trigger LANGUAGE plpgsql AS
    $$ BEGIN RETURN NULL; END $$
    """)

    Repo.query!(
      "CREATE TRIGGER skip BEFORE UPDATE ON #{prefix}.honu_blobs FOR EACH ROW EXECUTE FUNCTION #{prefix}.skip()"
    )

    body = Generator.upgrade_services("default")

    assert_raise Ecto.MigrationError, ~r/verification/, fn ->
      Migrator.up(Repo, 2, compile_change(body), opts)
    end

    markers(prefix, 4)
    Repo.query!("DROP TRIGGER skip ON #{prefix}.honu_blobs")
    module = compile_change(body <> "\n execute(fn -> raise \"interrupted\" end, fn -> :ok end)")
    assert_raise RuntimeError, "interrupted", fn -> Migrator.up(Repo, 2, module, opts) end
    markers(prefix, 4)
  end

  @tag :tmp_dir
  test "generation previews and pins the reviewed value", %{
    prefix: prefix,
    tmp_dir: dir,
    opts: opts
  } do
    args = [
      "-r",
      "HonuTest.Repo",
      "--prefix",
      prefix,
      "--migrations-path",
      dir,
      "--service-name",
      "old"
    ]

    preview =
      ExUnit.CaptureIO.capture_io(fn ->
        Mix.Tasks.Honu.Gen.Migration.run(["--dry-run" | args])
      end)

    assert String.trim(preview) == ~s|Honu.Migration.upgrade(from: 4, to: 5, service_name: "old")|
    assert File.ls!(dir) == []
    Mix.Tasks.Honu.Gen.Migration.run(args)
    [file] = Path.wildcard(Path.join(dir, "*_upgrade_honu_to_v5.exs"))
    assert File.read!(file) =~ String.trim(preview)
    assert :ok = Migrator.up(Repo, 2, compile_change(preview), opts)

    assert_raise Mix.Error, ~r/already at version 5/, fn ->
      Mix.Tasks.Honu.Gen.Migration.run(args)
    end
  end

  defp mapped(names) do
    ~s|Honu.Migration.upgrade(from: 4, to: 5, service_name: "local", service_names: #{inspect(names)})|
  end

  defp markers(prefix, version) do
    assert Catalog.metadata(Repo, prefix, "honu_blobs") == {version, "original"}
    assert Catalog.metadata(Repo, prefix, "assets") == {version, "custom"}
    assert version("public") == 5

    assert [[version == 5]] ==
             Repo.query!(
               "SELECT EXISTS (SELECT FROM information_schema.columns WHERE table_schema=$1 AND table_name='honu_blobs' AND column_name='service_name')",
               [prefix]
             ).rows
  end

  defp rows(prefix),
    do:
      Repo.query!("SELECT to_jsonb(b) - 'service_name' FROM #{prefix}.honu_blobs b ORDER BY id").rows

  defp insert(prefix, status) do
    [[id]] =
      Repo.query!(
        """
        INSERT INTO #{prefix}.honu_blobs
          (id, key, filename, byte_size, checksum, inserted_at, updated_at, status,
           attachment_type, operation_id, deleted_at, expires_at)
        VALUES
          (overlay(gen_random_uuid()::text placing 'a' from 1 for 1)::uuid, gen_random_uuid()::text, 'file', 5, 'md5-XUFAKrxLKna5cZ2REBfFkg==', now(), now(), $1,
           CASE WHEN $1 = 'attached' THEN 'assets' END,
           CASE WHEN $1 IN ('uploading','purging') THEN gen_random_uuid() END,
           CASE WHEN $1 IN ('deleted','purging') THEN now() END,
           CASE WHEN $1 IN ('uploading','staged','purging') THEN now() + interval '1 day' END)
        RETURNING id::text
        """,
        [status]
      ).rows

    id
  end
end
