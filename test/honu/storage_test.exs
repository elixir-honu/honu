defmodule Honu.StorageTest do
  use ExUnit.Case, async: true

  alias Honu.Attachments.Blob
  alias Honu.Storage.Disk
  alias Honu.Storage.S3
  alias Honu.Upload
  alias HonuTest.S3Client

  @moduletag :tmp_dir

  setup %{tmp_dir: dir, adapter: adapter} do
    upload = Upload.new("test/support/images/elixir.png")
    blob = struct!(Blob, Blob.build(upload))
    operation = Ecto.UUID.generate()

    opts =
      case adapter do
        Disk ->
          [root_dir: dir]

        S3 ->
          objects = :ets.new(:objects, [:public, :set])
          [s3_client: S3Client.client(objects: objects, owner: self())]
      end

    %{
      blob: blob,
      upload: upload,
      operation: operation,
      opts: [operation_id: operation, prefix: "images"] ++ opts
    }
  end

  for adapter <- [Disk, S3] do
    describe inspect(adapter) do
      @describetag adapter: adapter

      test "the stored prefix determines verification for every supported algorithm", context do
        %{adapter: storage, blob: blob, upload: upload, opts: opts} = context
        contents = File.read!(upload.path)

        for {algorithm, header} <- [
              md5: "content-md5",
              sha256: "x-amz-checksum-sha256",
              sha512: "x-amz-checksum-sha512"
            ] do
          encoded = Base.encode64(:crypto.hash(algorithm, contents))

          current = %{
            blob
            | key: blob.key <> Atom.to_string(algorithm),
              checksum: "#{algorithm}-#{encoded}"
          }

          assert {:ok, ^current} = storage.put(current, upload, opts)

          if storage == S3 do
            assert_received {:s3_headers, :put, headers}
            assert headers[header] == encoded
            assert headers["authorization"] =~ header
          end

          assert {:ok, ^contents} = storage.read(current, opts)
          assert {:error, :checksum_mismatch} = storage.read(%{current | byte_size: 0}, opts)
          wrong = Base.encode64(:crypto.hash(algorithm, "other"))

          assert {:error, :checksum_mismatch} =
                   storage.read(%{current | checksum: "#{algorithm}-#{wrong}"}, opts)
        end
      end

      test "malformed and unsupported checksums cannot publish a file", context do
        %{adapter: storage, blob: blob, upload: upload, opts: opts} = context

        for checksum <- ["md5-broken", "unknown-YwUj8YtvW01W+j4bNRDCrA=="] do
          assert {:error, :checksum_mismatch} =
                   storage.put(%{blob | checksum: checksum}, upload, opts)

          refute storage.exists?(blob, opts)
          refute_received {:s3_request, :put, _, _}
        end
      end

      test "only one concurrent write wins, even with identical bytes", context do
        %{adapter: storage, blob: blob, upload: upload, opts: opts} = context
        attempts = for _ <- 1..4, do: Ecto.UUID.generate()

        results =
          Task.async_stream(
            attempts,
            fn id ->
              storage.put(blob, upload, Keyword.put(opts, :operation_id, id))
            end,
            max_concurrency: 4
          )
          |> Enum.map(fn {:ok, result} -> result end)

        assert Enum.frequencies(results) == %{{:ok, blob} => 1, {:error, :already_exists} => 3}

        for {id, result} <- Enum.zip(attempts, results) do
          expected = if storage == S3 and result == {:ok, blob}, do: :owned, else: :conflict
          assert storage.upload_status(blob, id, opts) == expected
        end

        assert storage.read(blob, opts) == File.read(upload.path)
        refute_received {:s3_request, :delete, _, _}
      end

      test "a collision cannot overwrite an existing file or make it ours", context do
        %{adapter: storage, blob: blob, upload: upload, opts: opts, operation: id, tmp_dir: dir} =
          context

        other = Path.join(dir, "original")
        File.write!(other, "original")
        original = Upload.new(other)
        existing = struct!(Blob, Map.put(Blob.build(original), :key, blob.key))

        assert {:ok, ^existing} =
                 storage.put(existing, original, Keyword.delete(opts, :operation_id))

        assert {:error, :already_exists} = storage.put(blob, upload, [force: true] ++ opts)
        assert :conflict = storage.upload_status(blob, id, opts)
        assert {:ok, "original"} = storage.read(existing, opts)
        refute_received {:s3_request, :delete, _, _}
      end

      test "a successful write can be read and deletion is idempotent",
           context do
        %{adapter: storage, blob: blob, upload: upload, opts: opts, operation: id} = context
        assert false == storage.exists?(blob, opts)
        assert :missing = storage.upload_status(blob, id, opts)
        assert :ok = storage.delete(blob, opts)
        assert {:ok, ^blob} = storage.put(blob, upload, opts)
        assert storage.upload_status(blob, id, opts) == uploaded_status(storage)
        assert storage.read(blob, opts) == File.read(upload.path)
        assert :ok = storage.delete(blob, opts)
        assert :ok = storage.delete(blob, opts)
        assert false == storage.exists?(blob, opts)
      end

      test "a changed or truncated source never publishes partial bytes", context do
        %{adapter: storage, blob: blob, opts: opts, tmp_dir: dir} = context
        path = Path.join(dir, "changed")
        File.write!(path, "partial")
        upload = Upload.new(path)

        assert {:error, :checksum_mismatch} = storage.put(blob, upload, opts)
        File.write!(path, :binary.copy("x", blob.byte_size))
        assert {:error, :checksum_mismatch} = storage.put(blob, Upload.new(path), opts)
        assert false == storage.exists?(blob, opts)
        refute_received {:s3_request, :put, _, _}
      end

      test "a timed out writer cannot be mistaken for a confirmed failure", context do
        %{adapter: storage, blob: blob, opts: opts, operation: id} = context
        write = delayed_write(context, :timeout)
        assert {:error, :timeout} = write.()
        assert_received {:waiting, _}
        assert :missing = storage.upload_status(blob, id, opts)
        assert false == storage.exists?(blob, opts)
        refute_received {:s3_request, :delete, _, _}
      end

      test "a delayed write cannot be read before completion",
           context do
        %{adapter: storage, blob: blob, opts: opts, operation: id} = context
        write = delayed_write(context, :late)
        task = Task.async(write)
        assert_receive {:waiting, resume}, 2_000

        case storage do
          Disk ->
            assert :conflict = storage.upload_status(blob, id, opts)
            assert Disk.exists?(blob, opts)

          S3 ->
            assert :missing = storage.upload_status(blob, id, opts)
            refute S3.exists?(blob, opts)
        end

        assert {:error, _} = storage.read(blob, opts)

        resume.()
        assert {:ok, ^blob} = Task.await(task)
        assert :conflict = storage.upload_status(blob, Ecto.UUID.generate(), opts)
        assert storage.upload_status(blob, id, opts) == uploaded_status(storage)
        assert :ok = storage.delete(blob, opts)
        assert false == storage.exists?(blob, opts)
      end

      test "a failed deletion leaves the object available for another attempt", context do
        %{adapter: storage, blob: blob, upload: upload, opts: opts} = context
        assert {:ok, ^blob} = storage.put(blob, upload, opts)
        assert {:error, _} = storage.delete(blob, blocked_delete(context))
        assert storage.read(blob, opts) == File.read(upload.path)
        assert :ok = storage.delete(blob, opts)
      end
    end
  end

  defp uploaded_status(Disk), do: :conflict
  defp uploaded_status(S3), do: :owned

  defp delayed_write(%{adapter: adapter, blob: blob, upload: upload, opts: opts}, mode) do
    parent = self()
    opts = if mode == :timeout, do: Keyword.put(opts, :timeout, 200), else: opts

    pause = fn ->
      writer = self()
      send(parent, {:waiting, fn -> send(writer, :finish) end})

      receive do
        :finish -> :ok
      end
    end

    case adapter do
      Disk ->
        <<first::binary-size(128), second::binary>> = File.read!(upload.path)

        stream =
          Stream.concat(
            [first],
            Stream.map([second], fn bytes ->
              pause.()
              bytes
            end)
          )

        fn -> Disk.put_stream(blob, stream, opts) end

      S3 ->
        client =
          intercept(opts, fn :put, perform ->
            pause.()
            perform.()
          end)

        fn -> S3.put(blob, upload, Keyword.put(opts, :s3_client, client)) end
    end
  end

  defp blocked_delete(%{adapter: Disk, blob: blob, opts: opts}) do
    Keyword.put(opts, :root_dir, Disk.path_for(blob.key, opts))
  end

  defp blocked_delete(%{adapter: S3, opts: opts}) do
    client = intercept(opts, fn :delete, _perform -> S3Client.response(403, "denied") end)
    Keyword.put(opts, :s3_client, client)
  end

  defp intercept(opts, fun) do
    {_, options} = opts[:s3_client].http_client
    S3Client.client(Keyword.put(options, :intercept, fun))
  end
end
