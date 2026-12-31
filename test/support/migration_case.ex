defmodule HonuTest.MigrationCase do
  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox
  alias Ecto.Migrator
  alias Honu.Migration
  alias HonuTest.Repo

  using do
    quote do
      import HonuTest.MigrationCase

      alias Ecto.Migrator
      alias HonuTest.Repo
    end
  end

  setup_all do
    unless Code.ensure_loaded?(Repo.Migrations.User),
      do: Code.require_file("priv/repo/migrations/00000000000001_user.exs")

    unless Code.ensure_loaded?(Repo.Migrations.Book),
      do: Code.require_file("priv/repo/migrations/00000000000002_book.exs")

    :ok
  end

  setup tags do
    commit? = tags[:commit] == true
    owner = Sandbox.start_owner!(Repo, shared: true, sandbox: not commit?)
    on_exit(fn -> Sandbox.stop_owner(owner) end)

    prefix = "honu_" <> String.replace(Ecto.UUID.generate(), "-", "")
    Repo.query!("CREATE SCHEMA #{prefix}")

    if commit? do
      on_exit(fn -> Repo.query!("DROP SCHEMA #{prefix} CASCADE") end)
    end

    %{prefix: prefix, opts: [prefix: prefix, migration_lock: false, log: false]}
  end

  def legacy(%{opts: opts}) do
    assert :ok = Migrator.up(Repo, 1, Repo.Migrations.User, opts)
    assert :ok = Migrator.up(Repo, 2, Repo.Migrations.Book, opts)
  end

  def version(prefix, table \\ "honu_blobs") do
    Migration.migrated_version(Repo, prefix: prefix, table: table)
  end

  def upgrade_from_v3(context) do
    assert :ok = migrate(context, 4, Honu.Migrations.Generator.upgrade_checksums())
    assert :ok = migrate(context, 5, Honu.Migrations.Generator.upgrade_services("default"))
  end

  def migrate(%{opts: opts}, version, change) do
    Migrator.up(Repo, version, compile_change(change), opts)
  end

  def compile_change(body) do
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
