defmodule Mix.Tasks.Honu.InstallTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.Honu.Install
  alias HonuTest.Repo

  @moduletag :tmp_dir

  setup do
    editor = System.get_env("ECTO_EDITOR")
    System.delete_env("ECTO_EDITOR")
    if editor, do: on_exit(fn -> System.put_env("ECTO_EDITOR", editor) end)
    :ok
  end

  test "installs into a new application before any attachments are declared", %{tmp_dir: dir} do
    File.cd!(dir, fn ->
      output = install(["--schema", "HonuTest.Profile"])
      [migration] = migrations()
      body = File.read!(migration)
      assert body =~ "Honu.Migration.install(version: 4)"
      refute body =~ "add_table"
      assert output =~ "mix ecto.migrate"
      assert output =~ "Honu.Migration.add_table/2"

      for env <- [:dev, :test] do
        settings = Config.Reader.read!("config/config.exs", env: env)[:honu][Honu.Storage]
        assert settings[:repo] == Repo
        assert settings[:storage] == Honu.Storage.Disk
        assert settings[:root_dir] == "storage/honu/#{env}"
      end

      refute Config.Reader.read!("config/config.exs", env: :prod)[:honu]
      assert File.read!(".gitignore") =~ "/storage/honu/"
      assert File.read!(".formatter.exs") =~ "import_deps: [:honu]"
      refute File.exists?("storage")
      refute File.exists?("lib")
    end)
  end

  test "preserves user settings and repeated installation leaves the same files", %{tmp_dir: dir} do
    File.cd!(dir, fn ->
      File.mkdir_p!("config")

      File.write!(
        "config/config.exs",
        "import Config\n\nconfig :shop, page_size: 10\n\nimport_config \"extra.exs\"\n"
      )

      File.write!("config/extra.exs", "import Config\n")
      File.write!(".gitignore", "/_build/")

      File.write!(
        ".formatter.exs",
        "[\n  import_deps: [:ecto, :phoenix],\n  inputs: [\"mix.exs\"]\n]\n"
      )

      args = ["-r", "HonuTest.Repo", "--schema", "HonuTest.User", "--migrations-path", "custom"]
      install(args)

      [path] = Path.wildcard("custom/*_install_honu_v4.exs")
      migration = File.read!(path)
      assert migration =~ "HonuTest.Repo.Migrations.InstallHonuV4"
      assert migration =~ "honu_user_attachments"
      refute migration =~ "honu_book_attachments"
      assert Config.Reader.read!("config/config.exs", env: :dev)[:shop][:page_size] == 10
      assert String.ends_with?(File.read!("config/config.exs"), "import_config \"extra.exs\"\n")
      assert File.read!(".gitignore") == "/_build/\n/storage/honu/\n"

      assert File.read!(".formatter.exs") ==
               "[\n  import_deps: [:ecto, :phoenix, :honu],\n  inputs: [\"mix.exs\"]\n]\n"

      File.write!(path, migration <> "\n")
      before = files()
      assert install(args) =~ "already"
      assert files() == before
    end)
  end

  test "previews the complete setup without creating files", %{tmp_dir: dir} do
    File.cd!(dir, fn ->
      output = install(["--dry-run"])
      assert output =~ "Honu.Migration.install"
      assert output =~ "honu_book_attachments"
      assert output =~ "config :honu, Honu.Storage"
      assert output =~ ".formatter.exs"
      assert output =~ ".gitignore"
      assert File.ls!(".") == []
    end)
  end

  test "keeps existing storage settings and a dynamic formatter", %{tmp_dir: dir} do
    File.cd!(dir, fn ->
      File.mkdir_p!("config")
      config = "import Config\nconfig :honu, Honu.Storage, storage: Custom, repo: HonuTest.Repo\n"
      formatter = "deps = [:ecto]\n[import_deps: deps]\n"
      File.write!("config/config.exs", config)
      File.write!(".formatter.exs", formatter)
      output = install()
      assert output =~ "import_deps"
      assert File.read!("config/config.exs") == config
      assert File.read!(".formatter.exs") == formatter
      refute File.exists?(".gitignore")
      assert [_] = migrations()
    end)
  end

  test "directs existing installations to the upgrade generator", %{tmp_dir: dir} do
    File.cd!(dir, fn ->
      File.mkdir_p!("priv/repo/migrations")

      File.write!(
        "priv/repo/migrations/20260101120000_original.exs",
        "Honu.Migration.create_blobs_table()"
      )

      before = files()
      assert install() =~ "mix honu.gen.migration"
      assert files() == before
    end)
  end

  test "a dry run shows only the proposed configuration", %{tmp_dir: dir} do
    File.cd!(dir, fn ->
      File.mkdir_p!("config")

      File.write!(
        "config/config.exs",
        "import Config\nconfig :shop, token: \"keep-this-private\"\n"
      )

      File.write!(".gitignore", "some-other-file\n")
      before = files()
      output = install(["--dry-run"])
      assert output =~ "config :honu, Honu.Storage"
      refute output =~ "keep-this-private"
      refute output =~ "some-other-file"
      assert files() == before
    end)
  end

  test "leaves custom configuration alone and provides the manual settings", %{tmp_dir: dir} do
    File.cd!(dir, fn ->
      File.mkdir_p!("config")
      config = "import Config, only: [config: 2]\nconfig :shop, page_size: 10\n"
      File.write!("config/config.exs", config)
      formatter = "[import_deps: [:ecto, :honu]]\n"
      File.write!(".formatter.exs", formatter)
      output = install()
      assert output =~ "manually"
      assert output =~ "config :honu, Honu.Storage"
      assert File.read!("config/config.exs") == config
      assert File.read!(".formatter.exs") == formatter
    end)
  end

  test "checks the default migration directory even with a custom output path", %{tmp_dir: dir} do
    File.cd!(dir, fn ->
      File.mkdir_p!("priv/repo/migrations")

      File.write!(
        "priv/repo/migrations/20260101120000_original.exs",
        "Honu.Migration.create_blobs_table()"
      )

      before = files()
      assert install(["--migrations-path", "custom"]) =~ "mix honu.gen.migration"
      assert files() == before
    end)
  end

  test "adds formatter imports to an existing simple project", %{tmp_dir: dir} do
    File.cd!(dir, fn ->
      File.write!(".formatter.exs", "[inputs: [\"mix.exs\"]]\n")
      File.write!(".gitignore", "/storage/\n")
      install()

      assert File.read!(".formatter.exs") == "[import_deps: [:honu], inputs: [\"mix.exs\"]]\n"
      assert File.read!(".gitignore") == "/storage/\n"
    end)
  end

  test "an unknown schema fails before writing project files", %{tmp_dir: dir} do
    File.cd!(dir, fn ->
      assert_raise Mix.Error, ~r/expected an Ecto schema/, fn ->
        install(["--schema", "HonuTest.Unknown"])
      end

      assert File.ls!(".") == []
    end)
  end

  defp install(args \\ []) do
    capture_io(fn -> Install.run(args) end)
  end

  defp migrations, do: Path.wildcard("priv/repo/migrations/*_install_honu_v4.exs")

  defp files do
    for path <- Path.wildcard("**/*", match_dot: true), File.regular?(path), into: %{} do
      {path, File.read!(path)}
    end
  end
end
