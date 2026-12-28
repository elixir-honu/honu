defmodule Mix.Tasks.Honu.Install do
  use Mix.Task

  @shortdoc "Sets up Honu for a new PostgreSQL application"
  @moduledoc """
  Generates a fresh migration and configures disk storage for development
  and tests. Review the changes, then run `mix ecto.migrate`.

      mix honu.install --dry-run
      mix honu.install
      mix honu.install --repo MyApp.Repo --schema MyApp.Post

  With no attachment declarations, the migration creates the shared blob
  table. Use `Honu.Migration.add_table/2` when adding attachments later.

  Pass `--schema` repeatedly to select parent schemas, or `--migrations-path`
  to change the destination. The installer checks migration files locally
  and leaves existing storage settings in place. Use `mix honu.gen.migration`
  to upgrade an existing installation.

  Choose production storage, web routes and any Tide processes separately.
  """

  if Code.ensure_loaded?(Ecto.Migrator) do
    alias Mix.Tasks.Honu.Gen.Migration

    @impl true
    def run(args) do
      {repo, opts} = Migration.parse!("honu.install", args, [])
      default = Path.join(Mix.EctoSQL.source_repo_priv(repo), "migrations")
      paths = Enum.uniq([default | List.wrap(opts[:migrations_path])])

      case Enum.find_value(paths, &existing_migration/1) do
        nil ->
          changes = Mix.Honu.Install.changes(repo)
          Migration.generate(repo, Keyword.put(opts, :install, true))

          for {path, content, preview} <- changes do
            if opts[:dry_run] do
              Mix.shell().info("\n#{path}\n#{preview}")
            else
              File.mkdir_p!(Path.dirname(path))
              File.write!(path, content)
              Mix.shell().info("* updated #{path}")
            end
          end

          if opts[:dry_run] do
            Mix.shell().info(
              "Preview only. Run mix honu.install without --dry-run to apply these changes."
            )
          else
            Mix.shell().info("""
            Review the migration, including any custom columns and indexes.
            Run mix ecto.migrate -r #{inspect(repo)}#{migration_path_arg(opts)} after review.
            For new attachment tables use Honu.Migration.add_table/2 in a later migration.
            Configure production storage separately. Web routes and Tide are opt-in.
            """)
          end

        file ->
          Mix.shell().info("""
          Honu already has a migration in #{file}. No files changed.
          Use mix honu.gen.migration for upgrades or Honu.Migration.add_table/2 for new tables.
          """)
      end
    end

    defp existing_migration(path) do
      Path.join(path, "*.exs")
      |> Path.wildcard()
      |> Enum.find(fn file ->
        File.read!(file) =~
          ~r/\bHonu\.Migration\.(install|upgrade|create_blobs_table)\b|\bhonu_blobs\b/
      end)
    end

    defp migration_path_arg(opts) do
      if path = opts[:migrations_path], do: " --migrations-path #{inspect(path)}", else: ""
    end
  else
    @impl true
    def run(_args),
      do: Mix.raise("Honu installation requires Ecto SQL and a PostgreSQL repository")
  end
end
