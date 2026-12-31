# Installation

Honu 0.5 requires Elixir 1.18 or later, Ecto SQL 3.15 and PostgreSQL.
If your application already has a `honu_blobs` table, follow
the [upgrade guide](upgrading_to_0_5.md).

## Add Honu

Add Honu to the dependencies in your application's `mix.exs`.

```elixir
{:honu, "~> 0.5.0"}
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
indexes. Run `mix ecto.migrate` to install Honu schema version 5.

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
    checksum_algorithm: :sha256,
    s3_bucket: System.fetch_env!("HONU_BUCKET"),
    s3_client: MyApp.S3Client
end
```

## Named services

Flat configuration names the single service `"default"`. To use several
destinations, replace the flat settings with a registry. Each service
selects its adapter and physical location. Both S3 clients below implement
`client/0` and may use different providers and credentials.

```elixir
config :honu, Honu.Storage,
  repo: MyApp.Repo,
  default_service: :local,
  services: [
    local: [adapter: Honu.Storage.Disk, root_dir: "/srv/honu"],
    avatars: [
      adapter: Honu.Storage.S3,
      s3_bucket: "avatars",
      s3_client: MyApp.ProviderA
    ],
    books: [
      adapter: Honu.Storage.S3,
      s3_bucket: "books",
      s3_client: MyApp.ProviderB,
      s3_root_dir: "pages"
    ]
  ]
```

Set a destination per field, even within the same schema.

```elixir
# In User
has_one_attached :avatar, UserAttachment, service: :avatars
has_many_attached :documents, UserAttachment, service: :local

# In Book
has_one_attached :cover, BookAttachment, service: :local
has_many_attached :pages, BookAttachment, service: :books
```

For record-dependent placement, use a selector such as
`service: &MyApp.Storage.avatar_service/1`. Define the selector in trusted
application code and return a configured name.

```elixir
defmodule MyApp.Storage do
  def avatar_service(%{region: :eu}), do: :avatars
  def avatar_service(_user), do: :local
end
```

Keep the service names available in every environment that runs uploads,
downloads or Tide. Applications migrating from flat settings must keep
a `default: [...]` entry pointing to the original location while any
`"default"` rows remain. Remove flat location settings from merged
configuration, including imported config files. Rotate credentials in
place. Give a new bucket, endpoint, root or path prefix a new name.
A missing object counts as a successful delete, so changing a name
can strand the original bytes. See [placement rules](attachments.md#choosing-a-service).

Use `Honu.Storage.validate_services(MyApp.Repo)` to check all configured
and stored names. This does not contact storage. Verify provider access
and the mapping to real objects separately.

## Checksum algorithms

Disk and S3 use SHA-256 by default. Choose `:checksum_algorithm` in
`Honu.Storage` or override it for one call to `Honu.upload/2` or
`Honu.upload_blob/2`. Each blob records its algorithm, so changing this
setting only affects future uploads.

| Option | Stored prefix | S3 upload header |
| --- | --- | --- |
| `:sha256` | `sha256-` | `x-amz-checksum-sha256` |
| `:sha512` | `sha512-` | `x-amz-checksum-sha512` |
| `:md5` | `md5-` | `Content-MD5` |

For an S3-compatible service, check that the endpoint verifies the
selected header on `PutObject`. For example, [Amazon S3](https://docs.aws.amazon.com/AmazonS3/latest/API/API_PutObject.html)
lists all three. [DigitalOcean Spaces](https://docs.digitalocean.com/reference/api/spaces/#object-operations)
lists SHA-256 and Content-MD5. Honu sends the selected header without
retrying with another algorithm. Use MD5 for compatibility with existing
data or endpoints. Check that the Erlang runtime supports all algorithms
needed to read your files.

## Signed read links

To serve attachments, configure `HonuWeb.Storage` in each environment
that issues links. Use a persistent signing secret and the same repository
as the storage adapter. Honu infers the Disk or S3 web adapter from each
service. A custom service can specify a `:web_adapter` implementing
`c:HonuWeb.Storage.url/3`. It receives service options and the enforced
`:disposition` and must apply the download policy at its destination.

```elixir
config :honu, HonuWeb.Storage,
  repo: MyApp.Repo,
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

For a custom mount, set `namespace: "files"` and forward under `/files`.
For a tenant schema, assign the authorized database prefix before forwarding
on **both** routes, for example `Plug.Conn.assign(conn, :honu_prefix, tenant.prefix)`.
Resolve the tenant from authenticated application state. Never trust a
request parameter for this value. Both links bind the prefix, blob ID and
key. The default scope is `nil`. Legacy key-only links work only in that scope.
Use a separate signing secret per application and database and a stable
default search path. Do not switch tenants through an unscoped search path.

Authorize the viewer before issuing a link. Anyone with a link from `HonuWeb.StorageHelpers.blob_url/2` can read the
file while it is attached. The link is permanent. The five-minute lifetime
above applies to the download URL issued after the redirect.

Honu checks the attachment on every redirect and Disk download. Both routes
return 404 after detachment. An S3 URL already issued can work until it
expires. Check the cache settings of any image proxy you use.

### Download policy

Honu permits inline display of PNG, JPEG, GIF and WebP. Narrow this set
with `inline_content_types: ["image/png", "image/jpeg"]` in `HonuWeb.Storage`,
or use `[]` to force downloads. Other content, including HTML, SVG and
unknown types, downloads as `application/octet-stream`. To request a download
even for an allowed image, call `HonuWeb.StorageHelpers.blob_url(conn, blob, "attachment")`.
Honu signs the disposition and sends `X-Content-Type-Options: nosniff` on
its own responses. Disk verifies the full file before sending it.

Keep S3 buckets private. The SDK and signer use path-style requests.
Presigned GETs include signed content type and disposition overrides, plus
the session token for temporary credentials. Verify the provider honors
these overrides. Configure `nosniff` at the provider or proxy for the
final S3 response. The application cannot verify the bytes sent directly
by S3. See [transfer memory](attachments.md#transfer-memory).

Treat uploads as untrusted. Enforce size limits and a type allowlist and
consider decoding and re-encoding images or scanning files before sharing
them. While a checksum detects changes to bytes and a signature identifies a format, neither establishes that a file is safe. See the
[OWASP File Upload Cheat Sheet](https://cheatsheetseries.owasp.org/cheatsheets/File_Upload_Cheat_Sheet.html).

Handle removal in an authenticated application route. Authorize the parent
record and protect browser requests against CSRF. See
[Detaching a file](attachments.md#detaching-a-file).

## Schedule cleanup

Honu starts no background processes. Set up [Tide](tide.md) to remove
expired uploads and files that are no longer attached.
