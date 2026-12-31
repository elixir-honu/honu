defmodule Honu.Attachments.Blob do
  use Ecto.Schema
  import Ecto.Changeset

  alias Honu.Attachments.BlobQuery
  alias Honu.Attachments.BlobReservation
  alias Honu.Checksum
  alias Honu.Storage
  alias Honu.Storage.Service
  alias Honu.Storage.Worker
  alias Honu.Telemetry
  alias Honu.Upload

  @type status :: :uploading | :staged | :attached | :deleted | :purging

  @type t() :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          status: status() | nil,
          operation_id: Ecto.UUID.t() | nil,
          attachment_type: String.t() | nil,
          expires_at: DateTime.t() | nil,
          key: String.t(),
          service_name: String.t(),
          filename: String.t(),
          content_type: String.t() | nil,
          metadata: map() | nil,
          byte_size: non_neg_integer(),
          checksum: String.t(),
          deleted_at: DateTime.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "honu_blobs" do
    field :key, :string
    field :service_name, :string, writable: :insert
    field :filename, :string
    field :content_type, :string
    field :metadata, :map
    field :byte_size, :integer
    field :checksum, :string
    field :deleted_at, :utc_datetime_usec

    field :status, Ecto.Enum, values: [:uploading, :staged, :attached, :deleted, :purging]

    field :operation_id, Ecto.UUID
    field :attachment_type, :string
    field :expires_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  def changeset(blob, %{pending_upload: %Upload{} = upload}) do
    blob
    |> cast(%{upload: upload}, [])
    |> change(Map.take(upload, [:filename, :content_type, :byte_size, :metadata]))
    |> validate_required([:filename, :byte_size])
    |> prepare_changes(fn _ ->
      raise ArgumentError,
            "cannot save an unstaged Honu upload. Stage the file before saving the changeset"
    end)
  end

  @doc "Builds blob attributes from a normalized upload, excluding the source and local path."
  @spec build(Upload.t()) :: map()
  def build(%Upload{} = upload), do: build(upload, Checksum.algorithm!())

  defp build(upload, algorithm) do
    %{
      key: Honu.SecureRandom.base36(28),
      filename: upload.filename,
      byte_size: upload.byte_size,
      checksum: Checksum.file(upload.path, algorithm),
      content_type: upload.content_type,
      metadata: upload.metadata
    }
  end

  @doc false
  def upload(source, opts \\ []) do
    registry = Service.registry()
    name = Keyword.get(opts, :service, registry.default)

    with {:ok, service} <- Service.for_upload(registry, name) do
      upload(source, Keyword.delete(opts, :service), service)
    end
  end

  @doc false
  def upload(source, opts, %Service{} = service) do
    opts =
      Keyword.validate!(opts, [
        :repo,
        :prefix,
        :checksum_algorithm,
        storage_opts: [],
        upload_lease_seconds: 900,
        staged_ttl_seconds: 172_800
      ])

    repo = Storage.config!(:repo, opts)
    storage = service.adapter

    if repo.in_transaction?() do
      raise ArgumentError,
            "stage new uploads with Honu.upload/1 or Honu.upload_blob/2 before opening the transaction"
    end

    storage_opts = Keyword.merge(service.opts, Service.runtime_opts!(opts[:storage_opts]))
    lease = seconds!(opts, :upload_lease_seconds)
    ttl = seconds!(opts, :staged_ttl_seconds)
    algorithm = Checksum.algorithm!(opts)

    with {:ok, upload, attrs} <- prepare_upload(source, algorithm),
         attrs = Map.put(attrs, :service_name, service.name),
         {:ok, blob} <- BlobReservation.reserve(repo, opts[:prefix], attrs, lease) do
      Telemetry.blob_span(:upload, blob, storage, fn ->
        storage_opts = Keyword.put(storage_opts, :operation_id, blob.operation_id)
        write = fn -> Storage.call(:put, fn -> storage.put(blob, upload, storage_opts) end) end
        renew = fn -> BlobReservation.renew(repo, blob, lease) end

        case Worker.run(write, div(lease * 1000, 3), renew) do
          {:ok, {:ok, %__MODULE__{key: key}}} when key == blob.key ->
            BlobReservation.complete(repo, blob, ttl)

          {:ok, {:error, {:storage, :put, :already_exists}} = error} ->
            BlobReservation.abandon_collision(repo, blob)
            error

          {:ok, {:error, _} = error} ->
            error

          {:error, :lease_lost} = error ->
            error

          {:error, reason} ->
            {:error, {:storage, :put, reason}}

          _ ->
            {:error, {:storage, :put, :invalid_response}}
        end
      end)
    end
  end

  defp seconds!(opts, key) do
    value = Keyword.fetch!(opts, key)

    unless is_integer(value) and value > 0,
      do: raise(ArgumentError, "#{key} must be a positive number of seconds")

    value
  end

  defp prepare_upload(source, algorithm) do
    upload = Upload.new(source)

    if is_binary(upload.filename) and String.trim(upload.filename) != "" do
      {:ok, upload, build(upload, algorithm)}
    else
      {:error, {:source, :invalid}}
    end
  rescue
    error in File.Error -> {:error, {:source, error.reason}}
    _ in [ArgumentError, Protocol.UndefinedError] -> {:error, {:source, :invalid}}
  end

  @doc false
  def read(%__MODULE__{} = blob, opts \\ []) do
    opts =
      Keyword.validate!(opts, [
        :repo,
        prefix: Ecto.get_meta(blob, :prefix),
        storage_opts: []
      ])

    repo = Storage.config!(:repo, opts)
    runtime = Service.runtime_opts!(opts[:storage_opts])

    case BlobQuery.readable(repo, blob, opts[:prefix]) do
      nil ->
        {:error, :not_found}

      current ->
        with {:ok, service} <- Service.fetch(Service.registry(), current.service_name) do
          opts = Keyword.merge(service.opts, runtime)

          Telemetry.blob_span(:read, current, service.adapter, fn ->
            Storage.call(:read, fn -> service.adapter.read(current, opts) end)
          end)
        end
    end
  end
end
