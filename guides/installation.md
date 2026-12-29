# Installation

Honu 0.4 requires Elixir 1.18 or later, Ecto SQL 3.15 and PostgreSQL.
If your application already has a `honu_blobs` table, follow
the [upgrade guide](upgrading_to_0_4.md).

## Add Honu

Add Honu to the dependencies in your application's `mix.exs`.

```elixir
{:honu, "~> 0.4.0"}
```

## Run the installer

From your application, fetch the dependencies and preview the changes.

```bash
mix deps.get
mix honu.install --dry-run
```

Run the installer when you're ready to write the files.

```bash
mix honu.install
```

Pass `--repo MyApp.Repo` if you have multiple repositories. The installer
generates a migration for the shared blob table and any attachments you
have declared. It also imports the formatter settings and adds the upload
directory to `.gitignore`.

By default, Honu writes files to `storage/honu/dev` and `storage/honu/test`.
It creates these directories on the first write. The installer leaves
existing storage settings in place. If it cannot update a configuration
file, it prints the changes to make by hand.

## Review the migration

Check the attachment tables and add any application-specific columns and
indexes. Run `mix ecto.migrate` to install Honu schema version 3.

You can declare attachments later. The [user avatar guide](user_avatar.md)
shows how to add a table with `Honu.Migration.add_table/2`. Use
`timestamps(type: :utc_datetime_usec)` in each attachment schema. If the
table omits `updated_at`, pass `updated_at: false` in both the schema and
the migration.

## Configure production storage

For Disk, choose a private, persistent directory that all application
instances and cleanup workers can access. Set the path in `config/runtime.exs`.

```elixir
if config_env() == :prod do
  config :honu, Honu.Storage,
    repo: MyApp.Repo,
    storage: Honu.Storage.Disk,
    root_dir: System.fetch_env!("HONU_ROOT")
end
```

For S3, add `{:aws, "~> 1.0 and >= 1.0.15"}` to your dependencies. The
endpoint must support [conditional writes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-writes.html)
and preserve object metadata. Configure the bucket and client in place
of the Disk settings. In this example, `MyApp.S3Client.client/0` returns
an `AWS.Client` with credentials, region and an HTTP adapter configured by
your application.

```elixir
if config_env() == :prod do
  config :honu, Honu.Storage,
    repo: MyApp.Repo,
    storage: Honu.Storage.S3,
    s3_bucket: System.fetch_env!("HONU_BUCKET"),
    s3_client: MyApp.S3Client
end
```

## Signed read links

To serve attachments, configure `HonuWeb.Storage` in each environment
that issues links. Use a persistent signing secret and the same repository
as the storage adapter. For S3, use `HonuWeb.Storage.S3`.

```elixir
config :honu, HonuWeb.Storage,
  repo: MyApp.Repo,
  storage: HonuWeb.Storage.Disk,
  secret_key_base: System.fetch_env!("HONU_SECRET_KEY_BASE"),
  service_urls_expire_in: 300
```

Mount the read routes in your Phoenix router. Other Plug applications can
mount `HonuWeb.Router` at the same path.

```elixir
scope "/honu" do
  pipe_through :browser
  forward "/", HonuWeb.Router
end
```

Anyone with a link from `HonuWeb.StorageHelpers.blob_url/2` can read the
file while it is attached. The link is permanent. The five-minute lifetime
above applies to the download URL issued after the redirect.

Honu checks the attachment on every redirect and Disk download. Both routes
return 404 after detachment. An S3 URL already issued can work until it
expires. Check the cache settings of any image proxy you use.

Handle removal in an authenticated application route. Authorize the parent
record and protect browser requests against CSRF. See
[Detaching a file](attachments.md#detaching-a-file).

## Schedule cleanup

Honu starts no background processes. Set up [Tide](tide.md) to remove
expired uploads and files that are no longer attached.
