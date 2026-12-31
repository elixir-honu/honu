# How Honu works

An attachment joins a parent record to one blob. PostgreSQL tracks the
blob before a parent exists and after an attachment disappears. The blob
stores the service name, key, byte count and checksum. The application
keeps credentials and location settings in its service configuration.

## From upload to cleanup

Honu reserves a key in PostgreSQL before writing the file to storage.
During cleanup, Honu confirms the file is gone before removing the blob row.

1. **Stage the upload.** `Honu.upload/2` resolves each field's
   [service](installation.md#named-services) before reserving any keys.
   Each reservation commits as `uploading` with an operation ID and a
   renewable lease. Storage I/O happens outside the parent transaction.
   A verified upload becomes `staged`.
2. **Save the parent.** Honu locks and claims the staged blobs in the
   parent transaction. A commit makes the files available through signed
   links. A rollback leaves them staged for another attempt.
3. **Detach the file.** Replacing or detaching the file or deleting its
   parent marks the blob `deleted` in the same transaction. A rollback
   restores the attachment.
4. **Purge with Tide.** After the retention period, [Tide](tide.md)
   claims a lease and sets the status to `purging`. Honu removes the row
   once the recorded service confirms deletion or reports the file absent.

## Blob state machine

Each box shows a value of `honu_blobs.status`. The side branches show how
an upload can reach `deleted` without ever being attached. By default,
Tide marks unattached blobs for deletion when staging expires after 48 hours.

![A verified upload becomes staged, then attached on save. Detachment or expiry marks the blob deleted. A rejected delete returns it from purging to deleted for retry.](assets/lifecycle.svg)

[Mermaid source for the blob state machine](assets/lifecycle.mmd)

Trusted application code can read an unexpired `staged` blob. Signed
links work only while the blob is `attached`. A `deleted` blob is
waiting for cleanup, so its bytes may still exist.

## Immediate purge and recovery

| What happened? | What happens to the blob? |
| --- | --- |
| You discard a staged file with `Honu.purge_blob/2` | It goes directly from `staged` to `purging`. |
| You call `Honu.purge/2` on an attachment | Honu detaches it and claims the purge lease in one transaction, skipping retention. |
| The storage key is already taken | Honu removes the reservation and leaves the existing file alone. |
| An upload lease expires | Tide marks the blob `deleted` only if it can confirm that the file belongs to this attempt. Otherwise the row stays `uploading`. |
| The service rejects a delete | Honu returns the row to `deleted` for another attempt. |
| A purge times out or the worker stops | The row stays `purging` until a worker can reclaim the expired lease. |

See [troubleshooting unresolved uploads](tide.md#troubleshooting-unresolved-uploads)
if Tide cannot confirm ownership.
