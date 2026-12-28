defmodule Honu.Storage.DiskTest do
  use ExUnit.Case, async: true

  alias Honu.Attachments.Blob
  alias Honu.Storage.Disk
  alias Honu.Upload

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    upload = Upload.new("test/support/images/elixir.png")
    blob = struct!(Blob, Blob.build(upload))
    opts = [root_dir: dir]
    path = Disk.path_for(blob.key, opts)
    %{upload: upload, blob: blob, opts: opts, path: path}
  end

  test "a tracked write creates only the destination file", context do
    %{blob: blob, upload: upload, opts: opts, path: path} = context
    operation = Ecto.UUID.generate()
    assert {:ok, ^blob} = Disk.put(blob, upload, [operation_id: operation] ++ opts)
    assert File.ls!(Path.dirname(path)) == [blob.key]
    assert File.read!(path) == File.read!(upload.path)
    assert :conflict = Disk.upload_status(blob, operation, opts)
  end

  test "a missing source removes the file this call created", context do
    %{blob: blob, upload: upload, opts: opts, path: path} = context
    assert {:error, :enoent} = Disk.put(blob, %{upload | path: path <> ".missing"}, opts)
    refute File.exists?(path)
    assert {:ok, ^blob} = Disk.put(blob, upload, opts)
  end

  test "an exception during streaming closes and removes the new file", context do
    %{blob: blob, upload: upload, opts: opts, path: path} = context
    chunks = Stream.concat(["first"], Stream.map(["second"], fn _ -> raise "stopped" end))
    assert_raise RuntimeError, "stopped", fn -> Disk.put_stream(blob, chunks, opts) end
    refute File.exists?(path)
    assert {:ok, ^blob} = Disk.put(blob, upload, [timeout: 2_000] ++ opts)
  end

  test "reading a file checks its contents even if the size matches", context do
    %{blob: blob, opts: opts, path: path} = context
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, :binary.copy("x", blob.byte_size))
    assert {:error, :checksum_mismatch} = Disk.read(blob, opts)
  end

  test "an existing destination is rejected before the first byte is read", context do
    %{blob: blob, opts: opts, path: path} = context
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "original")
    chunks = Stream.map(["unused"], fn _ -> flunk("read the source after a collision") end)
    assert {:error, :already_exists} = Disk.put_stream(blob, chunks, opts)
    assert File.read!(path) == "original"
  end

  test "an interrupted write cannot be read, overwritten or claimed by a scanner", context do
    %{blob: blob, upload: upload, opts: opts, path: path} = context
    owner = self()
    operation = Ecto.UUID.generate()

    chunks =
      Stream.map(["first", "second"], fn
        "second" ->
          send(owner, :waiting)

          receive do
            :finish -> "second"
          end

        bytes ->
          bytes
      end)

    supervisor = start_supervised!(Task.Supervisor)

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Disk.put_stream(blob, chunks, [operation_id: operation] ++ opts)
      end)

    assert_receive :waiting, 2_000
    assert File.read!(path) == "first"
    assert {:error, :checksum_mismatch} = Disk.read(blob, opts)
    assert {:error, :already_exists} = Disk.put(blob, upload, opts)
    assert nil == Task.shutdown(task, :brutal_kill)

    assert :conflict = Disk.upload_status(blob, operation, opts)
    assert {:error, :checksum_mismatch} = Disk.read(blob, opts)
    assert File.read!(path) == "first"
  end

  test "matching bytes cannot establish who wrote an existing file", context do
    %{blob: blob, upload: upload, opts: opts, path: path} = context
    operation = Ecto.UUID.generate()
    File.mkdir_p!(Path.dirname(path))
    File.cp!(upload.path, path)
    assert {:error, :already_exists} = Disk.put(blob, upload, [operation_id: operation] ++ opts)
    assert :conflict = Disk.upload_status(blob, operation, opts)
    assert File.read!(path) == File.read!(upload.path)
  end
end
