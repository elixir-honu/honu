# Upgrading to Honu 0.4.0

This guide is for applications with an existing Honu database. For a new
installation, start with [first-time setup](installation.md).

**Schedule downtime.** The 0.4.0 runtime requires PostgreSQL schema version
3. The upgrade locks the blob and attachment tables while it checks
ownership and fills in the new columns. It leaves file contents and storage
keys alone. Rehearse on a copy of the database with separate storage before
deploying.

## 1. Prepare the application

Use Elixir 1.18 or later, Ecto and Ecto SQL 3.15, Plug 1.19 and a PostgreSQL
repository. See [installation](installation.md#add-honu) for the dependency
and optional adapters. Build the new application with the caller changes
below. Keep the existing storage root or bucket, signing secret and route
prefix so old read links can still reach their files.

Keep the historical migrations, including calls to
`Honu.Migration.create_blobs_table/1` and
`Honu.Migration.create_attachments_table/2`. A fresh database must be able
to replay them before reaching the upgrade.

### Schemas and inputs

Keep `use Honu.Schema`, `has_one_attached` and `has_many_attached`. Convert
handwritten Ecto associations to these macros for the changeset API.
Replace custom field lists and `Honu.Attachments.attachments_names(attrs, fields)` with
`User.__honu__(:attachments)` for the declarations. Use
`User.__honu__(:attachment, :avatar)` for one association. Honu decides
which declared fields have new files.

Use `timestamps(type: :utc_datetime_usec)` on **attachment schemas**.
Include `updated_at: false` where that column is absent. Blob and attachment
timestamps load as UTC `DateTime` values. Check that the existing values
represent UTC. The upgrade widens precision without shifting the times.
Parent timestamps are a separate application decision.

### Save a form

Replace `Honu.Attachments.Attachment.attachments_changeset/3` and
`AttachmentMap` with a cast for each field. For a user with an avatar and
a document collection, declare both fields on the parent and cast them
in its changeset.

```elixir
def changeset(user, attrs) do
  user
  |> Ecto.Changeset.cast(attrs, [:username])
  |> Ecto.Changeset.validate_required([:username])
  |> Honu.Changeset.cast_attachment(:avatar)
  |> Honu.Changeset.cast_attachment(:documents)
end
```

Forms send a `Plug.Upload` or a map with a `"file"` key and child fields.
For a collection send a list or indexed map. Omit a field to leave it
unchanged. Include the IDs of existing entries to keep when submitting a
collection. An empty list clears it. Use `require_detected_type: true` to
require a recognized file signature. Decide which types to allow in your
application. See the [avatar example](user_avatar.md) for the attachment
schema, form and read link.

Replace `create_record_with_attachment/3` and
`update_record_with_attachment/3` with ordinary Ecto writes.

```elixir
def create_user(attrs) do
  %User{}
  |> User.changeset(attrs)
  |> Honu.upload()
  |> Repo.insert()
end

def update_user(user, attrs) do
  user
  |> Repo.preload(avatar: :blob, documents: :blob)
  |> User.changeset(attrs)
  |> Honu.upload()
  |> Repo.update()
end
```

Handle `{:ok, user}` or `{:error, changeset}` directly. The old
`:record` and `:upload` Multi steps are gone. Invalid changesets skip
storage. A transfer failure adds a field error and stops the batch.
Files staged earlier in the batch can expire.

### Compose a transaction

For trusted input, use `Honu.Changeset.put_attachment/3`. Never accept
a local path from a request. Stage new files **before** entering any
transaction, including an enclosing transaction. Honu raises
`ArgumentError` if asked to start a new upload inside one.

```elixir
staged =
  user
  |> Repo.preload(avatar: :blob)
  |> Ecto.Changeset.change()
  |> Honu.Changeset.put_attachment(:avatar, local_path)
  |> Honu.upload()

Ecto.Multi.new()
|> Ecto.Multi.update(:record, staged)
|> Repo.transact()
```

For a callback transaction, use
`Repo.transact(fn -> Repo.update(staged) end)` instead. Return errors so
Ecto can roll back. Saving the parent attaches the staged files. If the
transaction rolls back, the files remain staged. Use the default
`:on_conflict` policy. Honu rejects upserts when attaching staged files.

### Work with one blob

To append to a collection without loading the other entries, use a saved
parent and the blob returned by `Honu.upload_blob/2`.

```elixir
with {:ok, blob} <- Honu.upload_blob(local_path) do
  user
  |> Honu.build_attachment(:documents, blob)
  |> Repo.insert()
end
```

A blob can belong to only one attachment. Pass the original staged struct
to the builder or to `put_attachment/3`. Reloading loses the staging repo
information. Use the same repo, dynamic repo and prefix for both operations.
If the blob expired or another writer attached it, the child changeset
has a `:blob` error. Upload a separate copy for another owner.

### Read and remove files

- Replace `Honu.Attachments.attached?(value)` with `Honu.attached?/1` on a
  preloaded association, for example `Repo.preload(user, avatar: :blob)`.
  This checks in-memory status. For a trusted read, `Honu.read_blob(blob)`
  checks the current row and returns `{:ok, bytes}` or `{:error, reason}`.
- Replace unfiltered `get_attachment_by_key!/2` lookups for serving files
  with `HonuWeb.StorageHelpers.blob_url(conn, blob)`. Honu checks that the
  blob is attached on every redirect and Disk download.
- Replace `delete_record_with_attachment/2` with `Repo.delete(user)`.
  PostgreSQL cascades the delete and marks the blobs for cleanup.
- Replace HTTP DELETE and `Honu.Attachments.delete_blob(blob, repo)` with an
  authenticated application action. Authorize the parent, scope the
  attachment lookup to its field and match both IDs from the edit form.
  [Detach the attachment](attachments.md#detaching-a-file) with
  `Honu.detach/1`, including inside a transaction. A changed or missing
  attachment returns `{:error, :stale}`.
- To wait for file deletion, call `Honu.purge/1` outside a transaction.
  Use `Honu.purge_blob/1` to discard a staged or deleted blob. Both
  bypass retention. With `{:error, {:purge_pending, blob_id, reason}}`,
  the database has committed the removal. Let Tide finish the purge.

### Custom upload and storage code

Rename protocol implementations from `Honu.Upload` to `Honu.Uploadable`.
`Honu.Upload.new(source)` now returns the normalized input. Remove uses of
the virtual `blob.path` and any code that clears it after saving.

Update storage adapters to `put(blob, upload, opts)`. Create keys
exclusively and leave existing objects alone on collision. A custom web
adapter implements `url(conn, blob)` and returns a string. For S3, verify
that the endpoint enforces conditional writes. See the
[adapter changes](attachments.md#storage-writes) for return values and
ownership checks.

## 2. Generate and review the migration

Against a copy of the existing database, run the generator from the
application. Use the same options for the preview and the generated file.

```bash
mix honu.gen.migration -r MyApp.Repo --dry-run
mix honu.gen.migration -r MyApp.Repo
```

The generator scans the current application and checks PostgreSQL foreign
keys. To limit the scan, pass `--schema` once per parent, for example
`--schema MyApp.Accounts.User --schema MyApp.Shop.Product`.
For another database schema, pass `--prefix` when generating,
migrating, and rolling back. Reserve `mix honu.install` and `--install` for
new installations.

Review the literal inventory in the generated migration. For example, a
legacy installation with one attachment table would use this change.

```elixir
def change do
  Honu.Migration.upgrade(
    from: 1,
    to: 3,
    tables: %{
      "honu_user_attachments" => %{"avatar" => :one, "documents" => :many}
    }
  )
end
```

- Version 1 is the original unversioned schema. Keep `from: 2` if the
  generator found version 2. PostgreSQL table comments record the version.
- Compare every table, field and cardinality with the database and schemas.
  Fill in empty maps for tables discovered only by foreign key. Check custom
  table names, parent key types, optional timestamps, indexes and extra columns.
- Rehearse the upgrade and a fresh replay. Resolve any invalid references,
  unknown names, multiple owners, duplicate singular fields, referenced
  blobs marked for deletion and unmarked orphans before retrying a failed
  audit. Investigate the original data before deciding which files to keep.

If you already applied an **early development version of schema 3**, check
timestamp precision separately. Widen any whole-second `inserted_at` and
`updated_at` columns on Honu tables and `deleted_at` on `honu_blobs` in a
separate Ecto migration. Skip absent columns. Do not replay the upgrade.

## 3. Deploy during downtime

1. Stop the old application, workers and scheduled cleanup. Take a matching
   database and storage backup. Record row counts, storage keys and sample
   read links. Keep the new application stopped.
2. Apply the reviewed migration with `mix ecto.migrate -r MyApp.Repo`.
   Confirm `Honu.Migration.migrated_version(MyApp.Repo)` returns `3` and
   check each attachment table with `table: "honu_user_attachments"`.
   Include `:prefix` when applicable.
3. Compare counts, owners and keys. Read existing files, try a replacement
   and verify change rollback. Check a signed link before and after
   detaching a test file.
   Keep cleanup disabled until you have reviewed existing deletion marks.
4. Start the new application and enable your chosen cleanup schedule.

## 4. Schedule cleanup and handle failures

Remove any code that manages or stops `Honu.Ocean`. Honu starts no cleanup
processes. Run `Honu.Tide.run(MyApp.Repo)` manually, supervise
`Honu.Tide.GenServer` after the repo, or schedule `Honu.Tide.Oban` in the
host. Use the same storage and database prefix as the upload. For a custom
prefix, pass `:prefix` to the GenServer or a manual run. The GenServer runs
immediately on startup. Retention defaults to zero seconds. See
[Tide cleanup](tide.md) before the first run.

**Never use `mix honu.clean` for routine cleanup.**
It recursively removes entries under the local `storage/` directory
except `.keep`, regardless of the configured storage root.

- **Interrupted upload** — the default renewable lease is 15 minutes. Tide
  marks confirmed abandoned writes for deletion. Missing objects may still
  arrive. Unverified writes stay reserved. Disk cannot identify the writer
  after a crash. Monitor [unresolved uploads](tide.md#telemetry) by
  blob and operation ID, check the storage object and investigate before
  taking action. Never reuse a key.
- **Unused staged file** — the default lifetime is 48 hours. Tide marks
  expired files for deletion and applies retention from that mark.
- **Interrupted purge** — Tide retries failed deletes and can take over
  after the five-minute purge lease expires. A missing file counts as
  deleted. A signed S3 URL issued before detachment can still work until
  it expires.

## Roll back an upgrade

Stop the new application and cleanup. Resolve uploads, staged blobs,
unfinished purges and missing owners first. The downgrade refuses unsafe
data. With the new library still installed, if the upgrade was the last
migration, run `mix ecto.rollback -r MyApp.Repo --step 1`. Verify the
source version and data before restoring the old release. The downgrade
restores the original table comments and keeps timestamp precision.
Restoring deleted files requires the storage backup.
