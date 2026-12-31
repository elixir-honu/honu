defmodule Honu do
  @moduledoc "File attachments for Ecto schemas."

  alias Honu.Attachments.Blob

  @type service_error :: {:unknown_service | :invalid_service, String.t()}
  @type storage_error :: {:storage, :put | :read, atom() | {:http, integer()}}
  @type upload_error ::
          {:source, atom()} | :key_conflict | :lease_lost | storage_error() | service_error()

  @doc """
  Stages new files in a valid attachment changeset before a transaction.
  Returns a changeset. A failed transfer adds an error to its field and
  stops the batch. Earlier staged files remain eligible for expiry.

  The database prefix defaults to the parent's prefix. Accepts the same
  options as `upload_blob/2`. Save the returned changeset with the same
  repo and prefix. A field's `:service` name or selector takes precedence
  over the per-call fallback. Previously staged blobs keep their service.

  Saving the parent attaches the staged files. If the transaction rolls
  back, the files remain staged.
  """
  @spec upload(Ecto.Changeset.t(), keyword()) :: Ecto.Changeset.t()
  defdelegate upload(changeset, opts \\ []), to: Honu.Changeset

  @doc """
  Reserves and uploads one file outside a transaction on Honu schema v5.
  Accepts a normalized upload, a trusted path or another uploadable source.
  Returns `{:ok, blob}` or `{:error, reason}`.

  Choose a configured `:service` or use the default. Override the database
  with `:repo` and `:prefix`. Only `:timeout` is accepted in `:storage_opts`.
  Set `:checksum_algorithm` to `:sha256` (default), `:sha512` or `:md5` to override
  the algorithm configured in `Honu.Storage` for this upload. Reads use the
  algorithm stored in each blob's checksum.

  The renewable `:upload_lease_seconds` defaults to 900 seconds and
  `:staged_ttl_seconds` defaults to 172800 seconds (48 hours).
  """
  @spec upload_blob(Honu.Upload.t() | Honu.Uploadable.t(), keyword()) ::
          {:ok, Blob.t()} | {:error, upload_error()}
  defdelegate upload_blob(source, opts \\ []), to: Blob, as: :upload

  @doc """
  Reads a live staged or attached blob for trusted application code.
  Checks the current database record, using the blob's prefix by default.
  Uses the stored service. Accepts `:repo`, `:prefix` and `:storage_opts` (timeout only). Returns
  `{:ok, bytes}` or `{:error, reason}`, including `:not_found` for denied reads.
  """
  @spec read_blob(Blob.t(), keyword()) ::
          {:ok, binary()} | {:error, :not_found | storage_error() | service_error()}
  defdelegate read_blob(blob, opts \\ []), to: Blob, as: :read

  @doc """
  Checks the loaded status without reading storage or querying the database.
  A collection qualifies when any member has an attached blob.
  Preload the blob association before checking an existing attachment.
  Use `read_blob/2` to check the current row before reading the file.
  """
  @spec attached?(term()) :: boolean()
  def attached?(%Blob{status: :attached}), do: true
  def attached?(%{blob: %Blob{} = blob}), do: attached?(blob)
  def attached?(list) when is_list(list), do: Enum.any?(list, &attached?/1)
  def attached?(_), do: false

  @doc """
  Removes a persisted attachment and marks its blob for later cleanup.

  Authorize the parent and load the attachment through its association.
  For an edit form, match both the attachment and blob IDs shown on the form.
  No blob preload is needed. The delete checks those IDs, the parent and
  the field together. A missing or replaced attachment returns
  `{:error, :stale}`.

  Returns `{:ok, deleted_attachment}` on success. Both changes roll back
  with the caller's transaction. Uses the attachment's database prefix and
  the configured storage repo unless you pass `:repo`.
  """
  @spec detach(struct(), keyword()) :: {:ok, struct()} | {:error, :stale}
  defdelegate detach(attachment, opts \\ []), to: Honu.Attachments

  @type purge_error ::
          {:purge_pending, Ecto.UUID.t(),
           :lease_lost
           | :finalization_failed
           | service_error()
           | {:storage, :delete, Honu.Storage.reason()}}

  @doc """
  Detaches an authorized attachment and immediately attempts file deletion.
  Call outside a transaction. The same identity checks as `detach/2` apply.

  Returns `{:ok, deleted_attachment}` or `{:error, :stale}` for a stale edit.
  With `{:error, {:purge_pending, blob_id, reason}}` the removal has committed.
  Tide can finish the cleanup. Do not retry the original detach.

  Accepts `:repo`, `:storage_opts` (timeout only) and `:purge_lease_seconds` (default 300).
  """
  @spec purge(struct(), keyword()) :: {:ok, struct()} | {:error, :stale | purge_error()}
  defdelegate purge(attachment, opts \\ []), to: Honu.Attachments.BlobPurge

  @doc """
  Immediately purges a staged or deleted blob outside a transaction.
  Can also retry an expired purge lease. Checks the current ID, key and state.
  Returns `:ok`, `{:error, :not_available}` for a missing or ineligible blob,
  or `{:error, {:purge_pending, blob_id, reason}}` after committing the claim.

  Uses the same options as `purge/2` plus `:prefix`, defaulting to the blob's
  database prefix. Storage calls are bounded by the lease or a shorter
  `:timeout` in milliseconds in `:storage_opts`.
  """
  @spec purge_blob(Blob.t(), keyword()) :: :ok | {:error, :not_available | purge_error()}
  defdelegate purge_blob(blob, opts \\ []), to: Honu.Attachments.BlobPurge

  @doc """
  Appends a staged blob to a collection without loading its existing rows.
  Returns a child changeset for insertion.

      book
      |> Honu.build_attachment(:pages, blob, page_number: 3)
      |> Repo.insert()

  Pass a saved parent and the blob returned by `upload_blob/2`.
  Check any mandatory placement rule against `blob.service_name` first.
  Insert with the same repo and prefix. Honu sets the association name,
  owner and blob. The attachment schema validates the remaining attributes.
  To replace a single attachment, preload it and use
  `Honu.Changeset.put_attachment/3` on the parent changeset.
  """
  defdelegate build_attachment(record, field, blob, attrs \\ []), to: Honu.Changeset
end
