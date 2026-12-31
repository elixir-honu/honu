# Changelog for Honu v0.x

## 0.5.0

See the [upgrade guide](guides/upgrading_to_0_5.md) before deploying.
Schedule downtime for checksum conversion and the storage inventory.

### Breaking changes

  * [Honu.Migration] Require database version 5. Migrating a populated v4 database requires explicit service names. Rolling back to v4 requires one verified legacy service. Rolling back to v3 also requires canonical MD5 on every blob.
  * [Honu.Storage] Replace per-call destination overrides with named services. Flat settings remain available as `"default"`.
  * [HonuWeb] Bind signed routes to the authorized database prefix. Custom web adapters implement `url/3`. S3 links use path-style requests.
  * [Mix] Retire destructive `mix honu.clean`. Use Tide to remove eligible blobs.
  * [Honu.Storage] Store checksums as `algorithm-<base64_digest>` and default new uploads to SHA-256. Custom adapters must use each blob's stored algorithm.

### Enhancements

  * [Honu] Configure `:checksum_algorithm` globally or per upload. Disk and S3 support SHA-256, SHA-512 and MD5.
  * [Honu.Schema] Choose a service per field or with a record selector. Store the service name when staging and use it for reads, signed links, cleanup and telemetry.
  * [Honu.Storage] Check service registrations with `validate_services/2`.
  * [Mix] Generate separate v4 and v5 migrations with `mix honu.gen.migration` and install v5 on new databases.
  * [HonuWeb.LiveView] Save LiveView uploads with a form or stage individual files as they arrive

### Bug fixes

  * [HonuWeb] Verify signed Disk downloads before responding. Enforce safe content types, encode filenames and sign S3 response headers, paths and session tokens.
  * [Honu.Storage] Isolate timed worker failures and keep uncertain writes recoverable.
  * [Honu.Upload] Recognize WebP files containing image data.

## 0.4.0

See the [upgrade guide](guides/upgrading_to_0_4.md) before migrating an existing application.

### Enhancements

  * [Mix] Add `mix honu.install` and `mix honu.gen.migration`
  * [Honu.Schema] Expose attachment names and associations through `__honu__/1` and `__honu__/2`
  * [Honu.Changeset] Add `cast_attachment/3` for forms and `put_attachment/3` for trusted input
  * [Honu.Upload] Identify files by their contents before checking the declared type and extension
  * [Honu] Add `upload_blob/2` and `build_attachment/4` to append files without loading the collection
  * [Honu] Add `detach/2` for deferred cleanup and `purge/2` and `purge_blob/2` for immediate deletion
  * [Honu.Tide] Check interrupted uploads and retry unfinished purges
  * [Honu.Telemetry] Emit events for uploads, purges and cleanup

### Bug fixes

  * [Honu.Storage] Prevent Disk and S3 uploads from overwriting an existing file
  * [HonuWeb.Router] Reject signed links as soon as the attachment is removed

### Breaking changes

  * [Honu] Require Elixir 1.18, Ecto 3.15 and Plug 1.19
  * [Honu.Migration] Require PostgreSQL schema version 3 and limit each blob to one attachment
  * [Honu] Use UTC timestamps with microsecond precision for blobs and attachments
  * [Honu] Call `Honu.upload/1` before saving the changeset with Ecto
  * [Honu.Uploadable] Rename the `Honu.Upload` protocol to `Honu.Uploadable`
  * [Honu.Storage] Pass the upload to `put/3` and remove the temporary path from the blob
  * [HonuWeb.Router] Remove the public DELETE route
  * [Honu.Tide] Replace `Honu.Ocean` with optional GenServer and Oban backends
