defmodule Honu do
  @moduledoc "File attachments for Ecto schemas."

  alias Honu.Attachments.Blob

  @type storage_error :: {:storage, :put | :read, atom() | {:http, integer()}}
  @type upload_error :: {:source, atom()} | :key_conflict | :lease_lost | storage_error()

  @doc """
  Stages new files in a valid attachment changeset before a transaction.
  Returns a changeset. A failed transfer adds an error to its field and
  stops the batch. Earlier staged files remain eligible for expiry.

  The database prefix defaults to the parent's prefix. Accepts the same
  options as `upload_blob/2`.
  """
  @spec upload(Ecto.Changeset.t(), keyword()) :: Ecto.Changeset.t()
  defdelegate upload(changeset, opts \\ []), to: Honu.Changeset

  @doc """
  Reserves and uploads one file outside a transaction on Honu schema v3.
  Accepts a normalized upload, a trusted path or another uploadable source.
  Returns `{:ok, blob}` or `{:error, reason}`.

  Override `:repo` and `:storage` from the Honu storage configuration per
  call. Use `:prefix` for the database and `:storage_opts` for adapter options.
  The renewable `:upload_lease_seconds` defaults to 900 seconds and
  `:staged_ttl_seconds` defaults to 172800 seconds (48 hours).
  """
  @spec upload_blob(Honu.Upload.t() | Honu.Uploadable.t(), keyword()) ::
          {:ok, Blob.t()} | {:error, upload_error()}
  defdelegate upload_blob(source, opts \\ []), to: Blob, as: :upload

  @doc """
  Reads a live staged or attached blob for trusted application code.
  Checks the current database record, using the blob's prefix by default.
  Accepts `:repo`, `:prefix`, `:storage` and `:storage_opts`. Returns
  `{:ok, bytes}` or `{:error, reason}`, including `:not_found` for denied reads.
  """
  @spec read_blob(Blob.t(), keyword()) :: {:ok, binary()} | {:error, :not_found | storage_error()}
  defdelegate read_blob(blob, opts \\ []), to: Blob, as: :read

  @doc """
  Appends a stored blob to a collection without loading its existing rows.
  Returns a child changeset for insertion.

      book
      |> Honu.build_attachment(:pages, blob, page_number: 3)
      |> Repo.insert()

  The parent and blob must already be saved. Honu sets the association name,
  owner and blob. The attachment schema validates the remaining attributes.
  To replace a single attachment, preload it and use
  `Honu.Changeset.put_attachment/3` on the parent changeset.
  """
  defdelegate build_attachment(record, field, blob, attrs \\ []), to: Honu.Changeset
end
