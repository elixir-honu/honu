defmodule Honu.Attachments.Blob do
  use Ecto.Schema
  import Ecto.Changeset

  alias Honu.Attachments.Reservation
  alias Honu.Storage
  alias Honu.Upload

  @type status :: :uploading | :staged | :attached | :deleted | :purging

  @type t() :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          status: status() | nil,
          operation_id: Ecto.UUID.t() | nil,
          attachment_type: String.t() | nil,
          expires_at: NaiveDateTime.t() | nil,
          key: String.t(),
          filename: String.t(),
          content_type: String.t() | nil,
          metadata: map() | nil,
          byte_size: non_neg_integer(),
          checksum: String.t(),
          deleted_at: NaiveDateTime.t() | nil,
          inserted_at: NaiveDateTime.t()
        }

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "honu_blobs" do
    field :key, :string
    field :filename, :string
    field :content_type, :string
    field :metadata, :map
    field :byte_size, :integer
    field :checksum, :string
    field :deleted_at, :naive_datetime

    field :status, Ecto.Enum,
      values: [:uploading, :staged, :attached, :deleted, :purging],
      load_in_query: false

    field :operation_id, Ecto.UUID, load_in_query: false
    field :attachment_type, :string, load_in_query: false
    field :expires_at, :naive_datetime_usec, load_in_query: false

    timestamps()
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

  def changeset(blob, attrs) do
    blob
    |> cast(attrs, [
      :key,
      :filename,
      :byte_size,
      :checksum,
      :content_type,
      :metadata,
      :deleted_at
    ])
    |> validate_required([:key, :filename, :byte_size, :checksum])
    |> unique_constraint(:key)
  end

  @doc "Builds blob attributes from a normalized upload, excluding the source and local path."
  @spec build(Upload.t()) :: map()
  def build(%Upload{} = upload) do
    %{
      key: Honu.SecureRandom.base36(28),
      filename: upload.filename,
      byte_size: upload.byte_size,
      checksum: Honu.Attachments.compute_checksum_in_chunks(upload.path),
      content_type: upload.content_type,
      metadata: upload.metadata
    }
  end

  @doc false
  def upload(source, opts \\ []) do
    opts =
      Keyword.validate!(opts, [
        :repo,
        :prefix,
        :storage,
        storage_opts: [],
        upload_lease_seconds: 900,
        staged_ttl_seconds: 172_800
      ])

    repo = Storage.config!(:repo, opts)
    storage = Storage.config!(:storage, opts)

    if repo.in_transaction?() do
      raise ArgumentError,
            "stage new uploads with Honu.upload/1 or Honu.upload_blob/2 before opening the transaction"
    end

    storage_opts = storage_opts!(opts)
    lease = seconds!(opts, :upload_lease_seconds)
    ttl = seconds!(opts, :staged_ttl_seconds)

    with {:ok, upload, attrs} <- prepare_upload(source),
         {:ok, blob} <- Reservation.reserve(repo, opts[:prefix], attrs, lease) do
      storage_opts = Keyword.put(storage_opts, :operation_id, blob.operation_id)

      task =
        Task.async(fn ->
          storage_call(:put, fn -> storage.put(blob, upload, storage_opts) end)
        end)

      case await_upload(task, repo, blob, lease) do
        {:ok, %__MODULE__{key: key}} when key == blob.key ->
          Reservation.complete(repo, blob, ttl)

        {:error, {:storage, :put, :already_exists}} = error ->
          Reservation.abandon_collision(repo, blob)
          error

        {:error, _} = error ->
          error

        _ ->
          {:error, {:storage, :put, :invalid_response}}
      end
    end
  end

  defp storage_opts!(opts) do
    storage_opts = Keyword.fetch!(opts, :storage_opts)

    unless Keyword.keyword?(storage_opts),
      do: raise(ArgumentError, "expected :storage_opts to be a keyword list")

    Storage.timeout!(storage_opts)
    storage_opts
  end

  defp seconds!(opts, key) do
    value = Keyword.fetch!(opts, key)

    unless is_integer(value) and value > 0,
      do: raise(ArgumentError, "#{key} must be a positive number of seconds")

    value
  end

  defp prepare_upload(source) do
    upload = Upload.new(source)

    if is_binary(upload.filename) and String.trim(upload.filename) != "" do
      {:ok, upload, build(upload)}
    else
      {:error, {:source, :invalid}}
    end
  rescue
    error in File.Error -> {:error, {:source, error.reason}}
    _ in [ArgumentError, Protocol.UndefinedError] -> {:error, {:source, :invalid}}
  end

  defp await_upload(task, repo, blob, lease) do
    case Task.yield(task, div(lease * 1000, 3)) do
      {:ok, result} ->
        result

      {:exit, _} ->
        {:error, {:storage, :put, :interrupted}}

      nil ->
        case renew_or_stop(task, repo, blob, lease) do
          :ok -> await_upload(task, repo, blob, lease)
          result -> result
        end
    end
  end

  defp renew_or_stop(task, repo, blob, lease) do
    case Reservation.renew(repo, blob, lease) do
      :ok ->
        :ok

      {:error, _} = error ->
        case Task.shutdown(task, :brutal_kill) do
          {:ok, result} -> result
          _ -> error
        end
    end
  rescue
    error ->
      Task.shutdown(task, :brutal_kill)
      reraise error, __STACKTRACE__
  end

  @doc false
  def read(%__MODULE__{} = blob, opts \\ []) do
    opts =
      Keyword.validate!(opts, [
        :repo,
        :storage,
        prefix: Ecto.get_meta(blob, :prefix),
        storage_opts: []
      ])

    repo = Storage.config!(:repo, opts)
    storage = Storage.config!(:storage, opts)
    storage_opts = storage_opts!(opts)

    case Reservation.readable(repo, blob, opts[:prefix]) do
      nil -> {:error, :not_found}
      current -> storage_call(:read, fn -> storage.read(current, storage_opts) end)
    end
  end

  defp storage_call(action, fun) do
    case fun.() do
      {:ok, _} = result -> result
      {:error, reason} when is_atom(reason) -> {:error, {:storage, action, reason}}
      {:error, {:http, code}} when is_integer(code) -> {:error, {:storage, action, {:http, code}}}
      _ -> {:error, {:storage, action, :failed}}
    end
  rescue
    _ -> {:error, {:storage, action, :failed}}
  catch
    :exit, _ -> {:error, {:storage, action, :interrupted}}
  end
end
