defmodule HonuTest.UploadStorage do
  @moduledoc false
  @behaviour Honu.Storage

  alias Honu.Storage
  alias Honu.Storage.Disk

  @impl true
  def put(blob, upload, opts \\ []) do
    send(Storage.config!(:test_pid), {:put, blob})

    case blob.filename do
      "taken.png" ->
        path = Disk.path_for(blob.key, opts)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "original")
        Disk.put(blob, upload, opts)

      "raise.png" ->
        raise "upload failed"

      _ ->
        Disk.put(blob, upload, opts)
    end
  end

  @impl true
  def delete(blob, opts \\ []) do
    send(Storage.config!(:test_pid), {:delete, blob})

    case blob.filename do
      "undeletable.png" -> {:error, "delete failed"}
      "raise-on-delete.png" -> raise "delete raised"
      _ -> Disk.delete(blob, opts)
    end
  end

  @impl true
  defdelegate read(blob, opts), to: Disk

  @impl true
  defdelegate exists?(blob, opts), to: Disk
end
