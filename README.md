# Honu

[![Hex.pm](https://img.shields.io/hexpm/v/honu)](https://hex.pm/packages/honu) [![Documentation](https://img.shields.io/badge/documentation-gray)](https://hexdocs.pm/honu/)

https://en.wikipedia.org/wiki/Green_sea_turtle#Etymology

**A WIP file upload and attachment library for Ecto**

## Installation

The package can be installed by adding `honu` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:honu, "~> 0.3.2"}
  ]
end
```

## First-time setup in Honu 0.4.0 (unreleased)

With the development version of Honu, Ecto SQL and a PostgreSQL repository
configured, preview the changes and run the installer from your application.

```bash
mix honu.install --dry-run
mix honu.install
```

The installer generates an Ecto migration for the shared blob table and
any declared attachments. Review the migration, add any custom columns
and indexes, then run `mix ecto.migrate`. Pass `--repo MyApp.Repo` when you
have more than one repository. See `mix help honu.install` for all options.

Honu configures disk storage under `storage/honu/dev` and `storage/honu/test`,
adds an ignore rule and imports its formatter settings. Directories are
created on the first write. Existing storage settings are preserved. For
custom configuration or formatter files, follow the instructions printed
by the installer. Configure production storage, web routes and Tide separately.

You can install before declaring your first attachment. Use
`Honu.Migration.add_table/2` in a later migration as shown in the
[user avatar guide](guides/user_avatar.md). For an existing installation,
see the [upgrade instructions](CHANGELOG.md#versioned-postgresql-migrations).

## Manual setup for Honu 0.3.x

Create a directory for the default disk storage.

```bash
mkdir storage
touch storage/.keep
echo '# Honu storage\n/storage/*\n!/storage/.keep' >> .gitignore
```

After, generate the migration file for the blobs table:

```bash
mix ecto.gen.migration create_honu_blobs
```

And change the file to the following:

```elixir
defmodule MyApp.Repo.Migrations.CreateHonuBlobs do
  use Ecto.Migration
  require Honu.Migration

  def change do
    Honu.Migration.create_blobs_table()
  end
end
```

Configure the environments accordingly:

```elixir
# dev.exs
config :honu, Honu.Storage,
  storage: Honu.Storage.Disk,
  repo: MyApp.Repo,
  root_dir: "storage"
```

Optional, Honu also was support to serve the attachments.
To do so, add the following configuration to the necessary environments:

```elixir
config :honu, HonuWeb.Storage,
  storage: HonuWeb.Storage.Disk,
  # You can use mix phx.gen.secret to generate the secret
  secret_key_base: "SECRET HERE",
  repo: MyApp.Repo,
  service_urls_expire_in: 300
```

And finally forward the requests to the Honu app.
In phoenix it's possible to do it with the following:

```elixir
# router.ex
scope "/honu" do
  pipe_through :browser
  forward "/", HonuWeb.Router
end
```

Since HonuWeb.Router is just a plug app, it's also possible to add it to other plug apps besides phoenix.
If it's done so, it's important to add CSRF protection for the delete endpoint.

## Guides

[User avatar example](guides/user_avatar.md)
