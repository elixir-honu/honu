# Upgrading to Honu 0.5.0

**Schedule downtime.** Honu 0.5 requires PostgreSQL schema version 4.
Honu 0.4 cannot read the new checksums. For a new database, follow the
[installation guide](installation.md). For schema versions 1 and 2, complete
the [upgrade to version 3](upgrading_to_0_4.md) first.

Version 4 keeps the existing text column. It decodes the stored MD5 hex
and encodes the same 16 bytes as padded Base64 with an `md5-` prefix.
For example, the checksum for a file containing `hello` becomes
`md5-XUFAKrxLKna5cZ2REBfFkg==`. The conversion runs entirely in PostgreSQL.
It preserves object keys and leaves the files in place.

## Prepare the application

Update the dependency to `{:honu, "~> 0.5.0"}` and run `mix deps.get`.
Keep your previous migrations. Rehearse on a copy of the database to
estimate the time and space needed to update the blob rows.

New uploads default to SHA-256. Existing blobs keep their own algorithm.
Check the [S3 headers and supported algorithms](installation.md#checksum-algorithms)
before deploying. Update custom adapters to [verify stored checksums](attachments.md#storage-writes).
Update application code that assumes a 32-character hex string.

**If you need to keep rollback available**, use `checksum_algorithm: :md5`
in the existing `Honu.Storage` configuration and avoid non-MD5 overrides
until the rollback window closes.

## Generate and review the migration

```bash
mix honu.gen.migration --dry-run -r MyApp.Repo
mix honu.gen.migration -r MyApp.Repo
```

The generated migration calls the following helper. It discovers attachment
tables from foreign keys when the migration runs.

```elixir
def change do
  Honu.Migration.upgrade(from: 3, to: 4)
end
```

For another database schema, pass the same `--prefix` when generating,
applying and rolling back. Apply the migration for each repository and
prefix that uses Honu.

## Deploy during downtime

1. Stop application instances, upload workers and Tide. Back up the database.
2. Run `mix ecto.migrate -r MyApp.Repo`. The migration locks the blob table
   against writes and checks every row, including deleted and staged blobs.
   It accepts lowercase MD5 hex and already converted canonical MD5 values.
   Investigate any invalid rows before retrying. Conversion and table
   version updates commit together.
3. Check that `Honu.Migration.migrated_version(MyApp.Repo)` returns `4`.
   Pass `:prefix` for a custom schema. Start 0.5 and verify an existing
   file and a new upload before resuming normal traffic and cleanup.

## Roll back to 0.4

Stop the application and workers. Keep the 0.5 dependency installed while
rolling back. If the upgrade is the latest migration, run
`mix ecto.rollback -r MyApp.Repo --step 1`.

**One incompatible blob blocks the entire rollback.** Every checksum must
be a canonical `md5-<base64_digest>` encoding of 16 bytes. On failure,
`Ecto.MigrationError` reports the affected table and count. The data and
version markers stay unchanged. To identify the affected rows, qualify
the table for your database schema and run this query.

```sql
SELECT id, key, status FROM honu_blobs
WHERE checksum IS NULL
   OR checksum COLLATE "C" !~ '^md5-[A-Za-z0-9+/]{21}[AQgw]==$';
```

For SHA-256 or SHA-512 blobs you must recompute MD5 from the original
file bytes and store it as `md5-<base64_digest>` before retrying.
Honu does not provide automatic file rehashing. If original bytes are
unavailable, resolve the affected records from a verified backup.

After the check passes, the migration converts every checksum to lowercase
MD5 hex. Confirm database version 3 before restarting Honu 0.4.
