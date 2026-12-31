# Upgrading to Honu 0.5.0

**Schedule downtime.** Honu 0.5 requires PostgreSQL schema version 5.
Honu 0.4 cannot read the new checksums. For a new database, follow the
[installation guide](installation.md). For schema versions 1 and 2, complete
the [upgrade to version 3](upgrading_to_0_4.md) first.

Version 4 keeps the existing text column. It decodes the stored MD5 hex
and encodes the same 16 bytes as padded Base64 with an `md5-` prefix.
For example, the checksum for a file containing `hello` becomes
`md5-XUFAKrxLKna5cZ2REBfFkg==`. The conversion runs entirely in PostgreSQL.
It preserves object keys and leaves the files in place.

Version 5 records the service that owns each key. Both migrations run
inside PostgreSQL transactions without fetching, moving or deleting files.
New reservations, purges and Tide require v5.

## Inventory existing storage

Pause cleanup immediately if locations are mixed or uncertain. Running
Tide separately against different providers on the same legacy rows can
discard the only record of a file. Include **all** statuses and reconcile
the inventory in each repo and prefix against upload logs, backups and
provider records. Presence of a key alone cannot prove ownership.

```sql
SELECT id, key, status, operation_id FROM public.honu_blobs ORDER BY id;
```

Keep the original flat configuration for a single destination named
`"default"` or define [named services](installation.md#named-services).
Replace per-call `storage: Honu.Storage.S3` and location overrides such as
`storage_opts: [prefix: "extra"]` with a configured service, for example
`extra: [adapter: Honu.Storage.Disk, root_dir: "/srv/honu", prefix: "extra"]`
and `Honu.upload_blob(path, service: :extra)`. Keep using `:prefix` at the
top level for Ecto. A service name is permanent for the life of the blob.
Keep every original destination reachable even after a default changes.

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

Custom web adapters now implement `url/3` with service options and
disposition. For tenant routes, assign the authorized `:honu_prefix`
before forwarding both requests. Verify the [download policy](installation.md#download-policy)
and path-style presigned S3 requests with each provider.

## Generate the checksum migration on v3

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

## Generate the service migration on v4

On an upgraded copy, run the generator again. If **every** row belongs to
the same legacy destination, pin its reviewed name in the migration.

```bash
mix honu.gen.migration --dry-run -r MyApp.Repo --service-name default
mix honu.gen.migration -r MyApp.Repo --service-name default
```

```elixir
Honu.Migration.upgrade(from: 4, to: 5, service_name: "default")
```

For a mixed inventory, omit `--service-name` and edit the generated
migration. Supply the reviewed mapping for the exact database prefix.
A populated table without a mapping fails closed.

```elixir
Honu.Migration.upgrade(
  from: 4,
  to: 5,
  service_names: %{
    "4dfc45c7-4879-4235-ba16-2a55751939fb" => "avatars",
    "e7730156-30be-4c79-8197-65a34851c800" => "books"
  }
)
```

Preserve the mapping with the migration for replay. Check for duplicate
source IDs before constructing the map. Honu requires an exact match to
the locked set of blob UUIDs, including pending operations. Missing, extra
or conflicting IDs stop the upgrade. Empty databases can replay without
a production inventory. With a map, an additional `:service_name` specifies
the sole permitted rollback location. It never fills gaps in the map.

## Deploy during downtime

1. Rehearse both directions against a recent copy. Back up the database,
   stop all writers and Tide, and reconcile any inventory changes since
   the rehearsal. Use the same `--prefix` for generation, migration and
   rollback. Run these checks separately for each repository and prefix.
2. Run `mix ecto.migrate -r MyApp.Repo` with the reviewed migrations.
   Version 4 accepts lowercase MD5 hex and canonical prefixed MD5.
   Version 5 locks the blob table against writes, checks the inventory,
   backfills and verifies names and counts, then enforces the nonempty
   column and updates the table markers. Each migration commits separately.
   A failed v5 check leaves that scope at v4. Investigate before retrying.
3. Confirm `Honu.Migration.migrated_version(MyApp.Repo) == 5` and
   `Honu.Storage.validate_services(MyApp.Repo) == :ok`. Both accept
   `prefix: tenant.prefix`. The latter checks configuration without I/O
   to any storage provider.
4. For each destination, read an old file, stage and attach a new file,
   follow both signed links and purge a disposable upload. Check that the
   intended bytes and row disappear and other locations are unchanged.
   Resume traffic and scheduled cleanup only after confirming the mapping.

## Roll back to 0.4

Stop the application and workers. Keep the 0.5 dependency installed
through both rollbacks. If these are the latest migrations, run
`mix ecto.rollback -r MyApp.Repo --step 1` once per step and check the
resulting version each time.

**Version 5 to 4** requires every remaining blob, including abandoned
operations, to match the explicit legacy `:service_name`. Mixed or
unmapped rows block the downgrade. Verify that the old application uses
that physical location. Never relabel a row to force a downgrade.

**Version 4 to 3** has a separate checksum requirement. Every checksum must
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

## Verification scope

Local tests used PostgreSQL 17.11 with Elixir 1.18.3 / OTP 27.1.1,
1.19.7 / OTP 28.5, 1.20.5 / OTP 28.5 and 1.20.3 / OTP 29.0.5.
The suite exercises fresh installs, prefixed upgrades, interrupted
transactions, refused downgrades and recovery. A separate application
tested the unpacked package, avatar guide and fresh migration rollback.

S3 tests use two independent in-memory stores and the real AWS client
and signer. No live provider was used. Rehearse conditional PUT,
metadata preservation, signed GET response headers and deletion against
each configured endpoint before rollout.
