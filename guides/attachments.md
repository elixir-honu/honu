# Working with attachments

A blob describes a file in storage. An attachment connects that blob to
a field on a record. Each blob can belong to one attachment.

The [user avatar guide](user_avatar.md) shows how to define the schemas.
The examples below also use a book with a collection of pages declared
as `has_many_attached :pages, BookAttachment`.

## Staging uploads

Use `Honu.Changeset.cast_attachment/3` for form input. For trusted input,
such as a local path, use `Honu.Changeset.put_attachment/3`.

```elixir
user
|> Repo.preload(avatar: :blob)
|> Ecto.Changeset.change()
|> Honu.Changeset.put_attachment(:avatar, path)
|> Honu.upload()
|> Repo.update()
```

Honu checks the file signature first, then the declared content type and
filename extension. If none identifies the type, it uses
`application/octet-stream`. Set `require_detected_type: true` to require a
recognized signature on new files. Your application decides which types
to allow. See `Honu.Upload.new/2` to supply a custom detector.

`Honu.upload/1` skips invalid changesets, unchanged files and previously
staged blobs. If a transfer fails, it adds an error to the field and stops
the batch. Earlier uploads remain staged.

You can also upload a single file and read it before attaching it.

```elixir
{:ok, blob} = Honu.upload_blob(path)
{:ok, bytes} = Honu.read_blob(blob)
```

A missing local file returns `{:error, {:source, :enoent}}`. A storage
timeout during upload returns `{:error, {:storage, :put, :timeout}}`.
Use `:repo` and `:prefix` to select the database scope. The only per-call
adapter setting is a timeout, for example `storage_opts: [timeout: 30_000]`.

For a single upload, pass the algorithm as a top-level option.
Use trusted application settings for this choice.

```elixir
{:ok, blob} = Honu.upload_blob(path, checksum_algorithm: :sha512)
"sha512-" <> _ = blob.checksum
```

The same option on `Honu.upload(changeset, checksum_algorithm: :sha512)`
applies to all new files in the changeset. See the
[available algorithms and S3 headers](installation.md#checksum-algorithms).

## Choosing a service

With [named services](installation.md#named-services), a field's name or
selector wins over `Honu.upload(changeset, service: :books)`. Fields with
neither use the per-call fallback, then the global default. Honu calls
each selector once per field with new files, passing the validated parent
including pending changes. An unknown destination invalidates the batch
before any reservation. Never take a service name from form input.

Standalone staging uses the explicit name or the global default.

```elixir
{:ok, blob} = Honu.upload_blob(path, service: :books, prefix: tenant.prefix)
"books" = blob.service_name
```

The Ecto `:prefix` selects a PostgreSQL schema. A service's configured
`:prefix` is a physical subdirectory or object path. One never sets the
other. Use separate private roots or buckets when tenants need physical
isolation. Object keys are unique within each blob table. Run cleanup once
per repo and database prefix, with access to every service used there.
Before version 5, multiple physical locations within one database scope
require a [reviewed inventory](upgrading_to_0_5.md) before cleanup can resume.

Changing the default or a field affects future uploads. `put_attachment/4`
and `Honu.build_attachment/4` keep an already staged blob's service.
If placement is mandatory, enforce it in trusted code before accepting a
staged blob. Use a fresh upload for a different destination. Removing a
service makes its files unavailable. Reads return `{:error, {:unknown_service, name}}`,
signed routes return 404 and purges stay pending until you restore the entry.

## Transfer memory

File hashing and Disk writes use 64 KiB chunks. S3 uploads and adapter
reads buffer whole files. Verified Disk downloads buffer the entire file
and send the exact bytes that passed verification. Budget at least one
file per concurrent buffered transfer, plus HTTP buffers, copies and other
application memory. For example, four simultaneous 100 MiB S3 uploads can
hold at least 400 MiB of file data. Enforce upload and concurrency limits.
Presigned S3 downloads send bytes directly from storage to the client.

## Saving staged attachments

Stage new files before opening a database transaction. You can then use
`Repo.insert/2`, `Repo.update/2`, `Repo.transact/1` or `Ecto.Multi` as usual.
Saving the parent attaches the staged files. If the transaction rolls back,
the files remain staged.

To append a page without loading the collection, pass the blob returned
by `Honu.upload_blob/2` to `Honu.build_attachment/4`.

```elixir
with {:ok, blob} <- Honu.upload_blob(path) do
  book
  |> Honu.build_attachment(:pages, blob, page_number: 3)
  |> Repo.insert()
end
```

Use the original blob struct and the same repository and database prefix.
A reloaded blob lacks the staging repository information. If the blob
expired or another writer attached it, the changeset has an error on
`:blob`. Honu rejects upserts when attaching staged files.

## Reading a file

`Honu.attached?/1` checks the loaded status without querying the database.
Preload the blob before checking an existing attachment. For a list, it
returns true if any member has an attached blob.

```elixir
user = Repo.preload(user, avatar: :blob)
Honu.attached?(user.avatar)
```

For trusted reads, `Honu.read_blob/1` checks the current database row. It
can read an attached file or an unexpired staged file. Otherwise it returns
`{:error, :not_found}`. Only attached files are available through
[signed read links](installation.md#signed-read-links).

## Detaching a file

Authorize the parent in your application. For an edit form, match the
attachment and blob IDs shown on the original page. Scope the lookup to
the parent and the intended field.

```elixir
def remove_page(book, attachment_id, blob_id) do
  pages = Ecto.assoc(book, :pages)

  case Repo.get_by(pages, id: attachment_id, blob_id: blob_id) do
    nil -> {:error, :stale}
    page -> Honu.detach(page)
  end
end
```

`Honu.detach/1` checks all four values again when deleting the attachment.
It returns `{:ok, deleted_attachment}` or `{:error, :stale}` if the page
was replaced or removed.

PostgreSQL marks the blob for [Tide](tide.md) in the same transaction.
Rolling back restores the attachment and its read links. Deleting the
parent with `Repo.delete/1` works without preloading attachments.

## Synchronous purge

Use `Honu.purge/1` on an authorized attachment to wait for file deletion.
Honu commits the detach and a purge lease together, deletes the file, then
removes the blob row.

```elixir
case Honu.purge(page) do
  {:ok, removed} -> {:ok, removed}
  {:error, :stale} -> {:error, :stale_edit}
  {:error, {:purge_pending, blob_id, reason}} -> {:cleanup_pending, blob_id, reason}
end
```

With `:purge_pending`, the attachment is already gone. Let Tide finish
the cleanup. The file may already be gone too, for example if the database
became unavailable after storage confirmed deletion.

Use `Honu.purge_blob/1` to discard a staged upload or purge a blob already
marked for deletion. It returns `:ok`, `{:error, :not_available}` or the
same pending error.

Both functions bypass retention. Call them outside a transaction. Inside
a transaction, use `Honu.detach/1` and let Tide handle storage after commit.

## Storage writes

Honu reserves the key before writing to storage. Disk opens the destination
exclusively. S3 uses a conditional write. Both adapters return
`{:error, :already_exists}` on a collision and leave the existing file
alone. Both verify the byte count and checksum on reads.

Custom adapters implement `Honu.Storage`. For `put(blob, upload, opts)`,
use `upload.path` for a local copy or `Honu.Uploadable.contents(upload.source)`
for the bytes. A successful write returns `{:ok, blob}`.

Use `Honu.Storage.verify(blob, bytes)` to check the actual contents before
publishing a write or returning a read. It returns `{:ok, checksum}` with
the algorithm and the Base64 digest in `checksum.algorithm` and
`checksum.base64`, or `{:error, :checksum_mismatch}`. For streamed writes,
use `Honu.Checksum.parse/1` on `blob.checksum` and compare the final raw
digest with `checksum.digest` and the byte count with `blob.byte_size`.

A timeout ends the local wait. The remote write may still finish. If an
adapter can record the `:operation_id` from the write, implement
`upload_status/3` to let Tide verify ownership. Return `:owned` only when
the object belongs to that upload. See [interrupted uploads](tide.md#interrupted-uploads).
