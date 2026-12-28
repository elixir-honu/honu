if Code.ensure_loaded?(Ecto.Migrator) do
  defmodule Mix.Tasks.Honu.Gen.Migration do
    use Mix.Task

    alias Honu.Migrations.Catalog
    alias Honu.Migrations.Generator

    @shortdoc "Generates a versioned Honu migration for review"
    @moduledoc """
    Reads PostgreSQL foreign keys and the application's attachment declarations.
    Review the generated migration before applying it with Ecto. Fill in missing
    field names and cardinalities on any tables with an empty map.

        mix honu.gen.migration --dry-run
        mix honu.gen.migration -r MyApp.Repo
        mix honu.gen.migration --install --schema MyApp.Post

    Pass `--install` for a fresh database. This only inspects schemas.
    Add any custom columns and indexes to the migration afterwards.

    Use `--schema` repeatedly to select specific parent schemas. By default
    Honu scans the current application. Use `--prefix` to inspect another
    PostgreSQL schema and supply the same prefix when running Ecto migrations.
    Use `--migrations-path` to override the output directory.
    """

    @switches [
      repo: :string,
      schema: [:string, :keep],
      migrations_path: :string,
      dry_run: :boolean
    ]

    @impl true
    def run(args) do
      {repo, opts} = parse!("honu.gen.migration", args, install: :boolean, prefix: :string)
      generate(repo, opts)
    end

    @doc false
    def parse!(task, args, extra_switches) do
      Mix.Ecto.no_umbrella!(task)

      {opts, rest} =
        OptionParser.parse!(args, strict: @switches ++ extra_switches, aliases: [r: :repo])

      if rest != [], do: Mix.raise("unexpected arguments: #{inspect(rest)}")

      repo_args = if opts[:repo], do: ["--repo", opts[:repo]], else: []

      repo =
        case Mix.Ecto.parse_repo(repo_args) do
          [repo] -> repo
          _ -> Mix.raise("select one Ecto repository with --repo")
        end

      Mix.Ecto.ensure_repo(repo, [])

      unless repo.__adapter__() == Ecto.Adapters.Postgres do
        Mix.raise("Honu migrations require a PostgreSQL repository, got #{inspect(repo)}")
      end

      {repo, opts}
    end

    @doc false
    def generate(repo, opts) do
      schemas = schemas(Keyword.get_values(opts, :schema))

      {name, body} =
        if opts[:install] do
          {"install_honu_v3", Generator.install(schemas)}
        else
          {"upgrade_honu_to_v3", upgrade(repo, opts[:prefix], schemas)}
        end

      if opts[:dry_run] do
        Mix.shell().info(body)
      else
        path =
          if opts[:migrations_path], do: ["--migrations-path", opts[:migrations_path]], else: []

        Mix.Task.reenable("ecto.gen.migration")
        Mix.Task.run("ecto.gen.migration", [name, "-r", inspect(repo), "--change", body] ++ path)
      end
    end

    defp schemas([]) do
      app = Mix.Project.config()[:app]
      Application.load(app)
      Application.spec(app, :modules)
    end

    defp schemas(names) do
      for name <- names do
        module = Module.concat([name])

        unless Code.ensure_loaded?(module) and function_exported?(module, :__schema__, 1) do
          Mix.raise("expected an Ecto schema, got #{name}")
        end

        module
      end
    end

    defp upgrade(repo, requested, schemas) do
      result =
        Ecto.Migrator.with_repo(repo, fn repo ->
          prefix = Catalog.prefix(repo, requested)

          case Catalog.version(repo, prefix, "honu_blobs") do
            0 -> Mix.raise("missing #{prefix}.honu_blobs, use --install for a fresh installation")
            from when from in [1, 2] -> {from, Generator.discover(repo, prefix, schemas)}
            3 -> Mix.raise("Honu is already at version 3 in #{prefix}")
            version -> Mix.raise("unsupported Honu version #{version} in #{prefix}")
          end
        end)

      case result do
        {:ok, {from, {tables, issues}}, _} ->
          Enum.each(issues, &Mix.shell().error("Review: " <> &1))
          Generator.upgrade(tables, from)

        {:error, reason} ->
          Mix.raise("could not start #{inspect(repo)} for Honu discovery: #{inspect(reason)}")
      end
    end
  end
end
