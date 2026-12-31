# Cleaning up files with Tide

Tide removes expired uploads and files marked for deletion. Honu starts
no cleanup processes. Choose how often your application runs Tide.

## Running Tide

Run one pass outside a database transaction.

```elixir
Honu.Tide.run(MyApp.Repo)
```

To run periodically, add the GenServer after the repo in your supervision
tree. It runs once at startup and waits for the interval after each pass.

```elixir
{Honu.Tide.GenServer, repo: MyApp.Repo, interval: :timer.hours(2), retention_seconds: 3600}
```

If you use Oban, add `{:oban, "~> 2.24"}` to your dependencies and schedule
`Honu.Tide.Oban` in your application's Oban configuration. One job handles
all batches. To enqueue a single pass, use

```elixir
%{retention_seconds: 3600}
|> Honu.Tide.Oban.new()
|> Oban.insert()
```

Run one pass per repo and PostgreSQL schema. Each candidate uses its
recorded service, including when several providers share the same adapter.
Manual runs and the GenServer accept `:prefix` and a timeout in `:storage_opts`.
Oban uses the configured repo. Its job arguments accept `prefix`,
`batch_size`, `retention_seconds` and `purge_lease_seconds`. Only enqueue
trusted database prefixes. Jobs are unique per prefix while incomplete.

The old `mix honu.clean` task now prints guidance and leaves files alone.
Never run cleanup against an unverified mixed inventory on older versions.
Each pass can claim any eligible row within the database scope.

## Retention and retries

Tide scans in batches of 100 by default. Removing or replacing an attachment
marks the old blob for deletion. Tide also marks expired staged blobs and
confirmed abandoned uploads. Retention starts when the blob is marked.

With the default `retention_seconds: 0`, Tide can remove files in the same
pass. To set a fixed cutoff, pass a UTC `DateTime` in `:older_than`. Only
marks strictly before the cutoff qualify.

Each worker takes a five-minute lease before contacting storage. A failed
delete releases the lease. A timeout or crash can leave it in place.
A later pass can take over an expired lease even if retention has changed.
A missing file counts as a successful delete. Set `:purge_lease_seconds`
to change the lease or `storage_opts: [timeout: 30_000]` to limit the
storage call to 30 seconds.

A successful pass returns `{:ok, purged_count}`. On failure, Tide continues
through later batches and returns the counts and first error.

```elixir
{:error, %{purged: count, failed: failures, first_error: {blob_id, reason}}}
```

## Interrupted uploads

Honu renews the upload lease during transfer. By default the lease lasts
15 minutes and a staged file expires after 48 hours. Change these defaults
with `:upload_lease_seconds` and `:staged_ttl_seconds` when uploading.

If the lease expires, Tide checks whether the file belongs to that upload.
S3 stores the upload ID in object metadata. Disk cannot identify the writer
after a crash. A missing object can still arrive later.

Tide leaves unverified uploads reserved and checks them again on the next
pass. Investigate these files before removing them. Never reuse storage keys.

## Troubleshooting unresolved uploads

Start with `[:honu, :tide, :unresolved_upload]`. Match `blob_id` and
`operation_id` to the correct repo, prefix and `service_name`. Check the
client endpoint, bucket or private root and provider logs for that exact
operation. Use this read-only inventory, replacing `public` with the target
schema. Omit `service_name` on v4.

```sql
SELECT id, service_name, key, operation_id, expires_at
FROM public.honu_blobs
WHERE status = 'uploading'
  AND expires_at <= timezone('UTC', clock_timestamp())
ORDER BY expires_at, id;
```

| Reason | Next step |
| --- | --- |
| `:missing` | Allow time for a late write and retry the pass. Keep the reservation. |
| `:conflict` or `:unsupported` | Verify ownership manually. Disk cannot attribute a crashed write. For S3 compare `x-amz-meta-honu-upload-id` with `operation_id`. |
| `:timeout`, `:transport` or `{:http, code}` | Check access, endpoint, permissions for HEAD and DELETE, connectivity and timeout settings. |
| `{:unknown_service, name}` or `{:invalid_service, name}` | Restore the exact service mapping and run `Honu.Storage.validate_services/2` before retrying. |

Never infer ownership from a matching key or an expired lease. Keep the
row and escalate for manual review if evidence is insufficient. A confirmed
write enters retention. A separate failed purge leaves a retryable mark
or a lease that Tide can reclaim after expiry.

## Telemetry

Honu emits events for uploads, trusted reads, purges and Tide. Your application can use
them for logs, metrics or alerts. Honu installs no handlers. The GenServer
still logs a failed pass and Disk warns if it cannot remove an incomplete
write.

To investigate interrupted uploads, call `MyApp.HonuEvents.attach()` once
when your application starts, before starting Tide.

```elixir
defmodule MyApp.HonuEvents do
  require Logger

  def attach do
    :telemetry.attach(
      __MODULE__,
      [:honu, :tide, :unresolved_upload],
      &__MODULE__.handle_event/4,
      nil
    )
  end

  def handle_event(_event, _measurements, metadata, _config) do
    Logger.warning(
      "Honu could not verify upload #{metadata.operation_id} for blob #{metadata.blob_id}",
      service_name: metadata.service_name,
      storage: metadata.storage,
      reason: metadata.reason,
      expires_at: metadata.expires_at
    )
  end
end
```

Upload and purge start events occur after the database commits the
reservation or lease and before storage I/O. A crash can prevent a matching
stop event. Each Tide pass reports every unresolved upload it checks, using
the same blob and operation IDs as the original upload. Use these IDs to
look up the reservation or group repeated alerts. The database row survives
a restart even if no handler was listening.

A Tide span reports `storage: :mixed` when multiple services are configured.
Each blob event identifies the service name and adapter, or `:unavailable`
when lookup fails. Avoid logging credentials, signed URLs and raw errors.

Handlers run in the calling process. Keep them fast and avoid storage or
database calls. See `Honu.Telemetry` for the event names, measurements,
and metadata.
