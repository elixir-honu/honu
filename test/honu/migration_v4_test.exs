defmodule Honu.MigrationV4Test do
  use HonuTest.MigrationCase, async: false

  alias Honu.Attachments.Blob
  alias Honu.Migrations.Catalog
  alias Honu.Migrations.Generator

  @moduletag :commit
  @hex "630523f18b6f5b4d56fa3e1b3510c2ac"
  @md5 "md5-YwUj8YtvW01W+j4bNRDCrA=="
  @sha256 "sha256-6GDIMkaMEHddIDm0E61FjZyKMeUOAGGk3/CrLCwOzpg="

  setup %{prefix: prefix} = context do
    Repo.query!("CREATE TABLE #{prefix}.parents (id bigint PRIMARY KEY)")

    assert :ok =
             migrate(context, 1, """
             Honu.Migration.install(version: 3)
             Honu.Migration.add_table("custom_assets", version: 3, parent: "parents", type: :id,
               fields: %{"cover" => :one})
             """)

    Catalog.mark(Repo, prefix, "custom_assets", 3, "custom comment")
    Catalog.mark(Repo, prefix, "honu_blobs", 3, "blob comment")
    %{upgrade: compile_change(Generator.upgrade_checksums())}
  end

  test "converts every lifecycle state without changing the files, keys or other columns",
       %{prefix: prefix, opts: opts, upgrade: upgrade} do
    for status <- ~w(uploading staged attached deleted purging), do: insert(prefix, status, @hex)
    before = rows(prefix)

    assert :ok = Migrator.up(Repo, 2, upgrade, opts)
    assert_versions(prefix, 4)
    assert rows(prefix) == Enum.map(before, fn [@hex, rest] -> [@md5, rest] end)
    services = compile_change(Generator.upgrade_services("default"))
    assert :ok = Migrator.up(Repo, 3, services, opts)
    blob = Repo.get_by!(Blob, [status: :attached], prefix: prefix)

    assert Honu.Storage.S3.read(blob) ==
             File.read("test/support/images/elixir.png")

    assert :ok = Migrator.down(Repo, 3, services, opts)
    assert :ok = Migrator.down(Repo, 2, upgrade, opts)
    assert_versions(prefix, 3)
    assert rows(prefix) == before
    assert :ok = Migrator.up(Repo, 2, upgrade, opts)
    assert_versions(prefix, 4)
  end

  test "up accepts a previously converted MD5 and leaves it intact", context do
    %{prefix: prefix, opts: opts, upgrade: upgrade} = context
    insert(prefix, "staged", @md5)
    insert(prefix, "deleted", @hex)
    assert :ok = Migrator.up(Repo, 2, upgrade, opts)
    assert [[@md5, _], [@md5, _]] = rows(prefix)
    assert :ok = Migrator.up(Repo, 3, upgrade, opts)
    assert_versions(prefix, 4)
    assert [[@md5, _], [@md5, _]] = rows(prefix)
  end

  test "up refuses unexpected data before converting any rows", context do
    %{prefix: prefix, opts: opts, upgrade: upgrade} = context
    insert(prefix, "staged", @hex)
    insert(prefix, "deleted", "md5-invalid")
    insert(prefix, "purging", @sha256)
    before = rows(prefix)

    assert_raise Ecto.MigrationError, ~r/2 invalid checksums/, fn ->
      Migrator.up(Repo, 2, upgrade, opts)
    end

    assert rows(prefix) == before
    assert_versions(prefix, 3)
  end

  test "a failed verification after the update rolls back changes to other rows",
       %{prefix: prefix, opts: opts, upgrade: upgrade} do
    insert(prefix, "staged", @hex)
    insert(prefix, "deleted", @hex)
    before = rows(prefix)

    # Simulate a host application's trigger preventing one row from changing.
    Repo.query!("""
    CREATE FUNCTION #{prefix}.skip_deleted() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      RETURN NULL;
    END
    $$
    """)

    Repo.query!("""
    CREATE TRIGGER skip_deleted BEFORE UPDATE ON #{prefix}.honu_blobs
    FOR EACH ROW WHEN (OLD.status = 'deleted') EXECUTE FUNCTION #{prefix}.skip_deleted()
    """)

    assert_raise Ecto.MigrationError, ~r/failed verification/, fn ->
      Migrator.up(Repo, 2, upgrade, opts)
    end

    assert rows(prefix) == before
    assert_versions(prefix, 3)
    refute 2 in Migrator.migrated_versions(Repo, opts)
  end

  test "even one incompatible checksum blocks the entire rollback and keeps the migration applied",
       %{prefix: prefix, opts: opts, upgrade: upgrade} do
    insert(prefix, "attached", @hex)
    assert :ok = Migrator.up(Repo, 2, upgrade, opts)
    insert(prefix, "deleted", @md5)

    for checksum <- [@sha256, @hex, "md5-broken", "md5-YwUj8YtvW01W+j4bNRDCrB==", "unknown-abc"] do
      Repo.query!("UPDATE #{prefix}.honu_blobs SET checksum = $1 WHERE status = 'deleted'", [
        checksum
      ])

      before = rows(prefix)

      error = assert_raise Ecto.MigrationError, fn -> Migrator.down(Repo, 2, upgrade, opts) end
      assert error.message =~ "1 blob in"
      assert error.message =~ prefix
      assert error.message =~ "md5-<base64_digest>"
      assert error.message =~ "recompute MD5"
      assert rows(prefix) == before
      assert_versions(prefix, 4)
      assert 2 in Migrator.migrated_versions(Repo, opts)
    end

    Repo.query!("UPDATE #{prefix}.honu_blobs SET checksum = $1 WHERE status = 'deleted'", [@md5])
    assert :ok = Migrator.down(Repo, 2, upgrade, opts)
    assert_versions(prefix, 3)
    assert [[@hex, _], [@hex, _]] = rows(prefix)
  end

  test "mixed table versions abort the upgrade", %{prefix: prefix, opts: opts, upgrade: upgrade} do
    Catalog.mark(Repo, prefix, "custom_assets", 2, "other")
    insert(prefix, "staged", @hex)
    assert_raise ArgumentError, ~r/custom_assets=2/, fn -> Migrator.up(Repo, 2, upgrade, opts) end
    assert [[@hex, _]] = rows(prefix)
    assert version(prefix) == 3
  end

  @tag :tmp_dir
  test "the generator creates a reversible migration without requiring application schemas",
       %{prefix: prefix, tmp_dir: dir, opts: opts} do
    args = ["--prefix", prefix, "--migrations-path", dir]
    editor = System.get_env("ECTO_EDITOR")
    System.delete_env("ECTO_EDITOR")
    if editor, do: on_exit(fn -> System.put_env("ECTO_EDITOR", editor) end)

    body =
      ExUnit.CaptureIO.capture_io(fn ->
        Mix.Tasks.Honu.Gen.Migration.run(["--dry-run" | args])
      end)

    assert String.trim(body) == "Honu.Migration.upgrade(from: 3, to: 4)"
    assert File.ls!(dir) == []
    Mix.Tasks.Honu.Gen.Migration.run(args)
    [file] = Path.wildcard(Path.join(dir, "*_upgrade_honu_to_v4.exs"))
    assert File.read!(file) =~ String.trim(body)
    assert_versions(prefix, 3)

    module = compile_change(body)
    assert :ok = Migrator.up(Repo, 2, module, opts)
    assert_versions(prefix, 4)

    assert ExUnit.CaptureIO.capture_io(fn ->
             Mix.Tasks.Honu.Gen.Migration.run(["--dry-run" | args])
           end) =~ "from: 4, to: 5"

    assert :ok = Migrator.down(Repo, 2, module, opts)
    assert_versions(prefix, 3)
  end

  defp assert_versions(prefix, expected) do
    assert Catalog.metadata(Repo, prefix, "honu_blobs") == {expected, "blob comment"}
    assert Catalog.metadata(Repo, prefix, "custom_assets") == {expected, "custom comment"}
    assert version("public") == 5
  end

  defp rows(prefix) do
    Repo.query!(
      "SELECT checksum, to_jsonb(b) - 'checksum' FROM #{prefix}.honu_blobs b ORDER BY id"
    ).rows
  end

  defp insert(prefix, status, checksum) do
    Repo.query!(
      """
      INSERT INTO #{prefix}.honu_blobs
        (id, key, filename, byte_size, checksum, inserted_at, updated_at, status,
         attachment_type, operation_id, deleted_at, expires_at)
      VALUES
        (gen_random_uuid(), gen_random_uuid()::text, 'elixir.png', 34957, $1, now(), now(), $2,
         CASE WHEN $2 = 'attached' THEN 'custom_assets' END,
         CASE WHEN $2 IN ('uploading','purging') THEN gen_random_uuid() END,
         CASE WHEN $2 IN ('deleted','purging') THEN now() END,
         CASE WHEN $2 IN ('uploading','staged','purging') THEN now() + interval '1 day' END)
      """,
      [checksum, status]
    )
  end
end
