defmodule Honu.Storage.Disk do
  @moduledoc """
  Creates the destination exclusively and verifies the bytes before returning.
  Keep the storage root private. A crash can leave an incomplete file.

  Disk does not store operation IDs. After an uncertain write, an existing
  file reports `:conflict` so cleanup cannot claim it by key alone.
  """

  require Logger

  alias Honu.Attachments.Blob
  alias Honu.Checksum
  alias Honu.Storage
  alias Honu.Upload

  @behaviour Storage

  @impl true
  def put(%Blob{} = blob, %Upload{} = upload, opts \\ []) do
    put_stream(blob, File.stream!(upload.path, 64 * 1024), opts)
  end

  @doc false
  def put_stream(%Blob{} = blob, chunks, opts) do
    path = path_for(blob.key, opts)

    with :ok <- File.mkdir_p(Path.dirname(path)) do
      case File.open(path, [:binary, :write, :exclusive]) do
        {:ok, file} -> write_new(file, path, chunks, blob, opts)
        {:error, :eexist} -> {:error, :already_exists}
        {:error, _} = error -> error
      end
    end
  end

  defp write_new(file, path, chunks, blob, opts) do
    result = Storage.run(opts, fn -> write(file, chunks, blob) end)
    closed = File.close(file)

    with :ok <- result, :ok <- closed do
      {:ok, blob}
    else
      {:error, _} = error ->
        discard(path)
        error
    end
  catch
    kind, reason ->
      File.close(file)
      discard(path)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp discard(path) do
    case remove(path) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("Honu could not remove an incomplete upload (#{reason})")
    end
  end

  defp write(file, chunks, blob) do
    with {:ok, checksum} <- Checksum.parse(blob.checksum),
         initial = {0, :crypto.hash_init(checksum.algorithm)},
         {size, hash} when is_integer(size) <-
           Enum.reduce_while(chunks, initial, &write_chunk(file, &1, &2)) do
      if size == blob.byte_size and :crypto.hash_final(hash) == checksum.digest do
        :file.sync(file)
      else
        {:error, :checksum_mismatch}
      end
    end
  rescue
    e in File.Error -> {:error, e.reason}
  end

  defp write_chunk(file, chunk, {size, hash}) do
    case :file.write(file, chunk) do
      :ok -> {:cont, {size + byte_size(chunk), :crypto.hash_update(hash, chunk)}}
      {:error, _} = error -> {:halt, error}
    end
  end

  @impl true
  def upload_status(%Blob{} = blob, _operation, opts \\ []) do
    case exists?(blob, opts) do
      true -> :conflict
      false -> :missing
      {:error, _} = error -> error
    end
  end

  @impl true
  def delete(%Blob{} = blob, opts \\ []) do
    Storage.run(opts, fn -> remove(path_for(blob.key, opts)) end)
  end

  defp remove(path) do
    case File.rm(path) do
      {:error, :enoent} -> :ok
      result -> result
    end
  end

  @impl true
  def read(%Blob{} = blob, opts \\ []) do
    Storage.run(opts, fn ->
      with {:ok, bytes} <- File.read(path_for(blob.key, opts)),
           {:ok, _} <- Storage.verify(blob, bytes) do
        {:ok, bytes}
      end
    end)
  end

  @impl true
  def exists?(blob_or_key, opts \\ [])
  def exists?(%Blob{key: key}, opts), do: exists?(key, opts)

  def exists?(key, opts) when is_binary(key) do
    Storage.run(opts, fn ->
      case File.stat(path_for(key, opts)) do
        {:ok, _} -> true
        {:error, :enoent} -> false
        {:error, _} = error -> error
      end
    end)
  end

  def path_for(key, opts \\ []) do
    Path.join([Storage.config!(:root_dir, opts), opts[:prefix] || "", folder_for(key), key])
  end

  defp folder_for(key) do
    "#{String.slice(key, 0..1)}/#{String.slice(key, 2..3)}"
  end
end
