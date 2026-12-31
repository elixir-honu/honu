defmodule Honu.Storage.S3Test do
  use ExUnit.Case, async: true

  alias Honu.Attachments.Blob
  alias Honu.Storage.S3
  alias Honu.Upload
  alias HonuTest.CustomUpload
  alias HonuTest.S3Client

  setup do
    upload = Upload.new(%CustomUpload{file: "test/support/images/elixir.png", name: "avatar.png"})
    {:ok, blob: struct!(Blob, Blob.build(upload)), upload: upload}
  end

  test "the AWS client uploads, reads and deletes the same object", %{blob: blob, upload: upload} do
    path = "/test-bucket/" <> blob.key
    contents = File.read!(upload.path)

    assert {:ok, ^blob} = S3.put(blob, upload)
    assert_received {:read_upload, "avatar.png"}
    assert_received {:s3_request, :put, ^path, body}
    assert IO.iodata_to_binary(body) == contents

    assert {:ok, ^contents} = S3.read(blob)
    assert_received {:s3_request, :get, ^path, _}

    assert :ok = S3.delete(blob)
    assert_received {:s3_request, :delete, ^path, _}
  end

  @tag :tmp_dir
  test "a vanished Plug upload returns a read error before contacting S3", %{tmp_dir: dir} do
    path = Path.join(dir, "upload")
    File.write!(path, "temporary")
    upload = Upload.new(%Plug.Upload{filename: "avatar.png", path: path})
    blob = struct!(Blob, Blob.build(upload))
    File.rm!(path)

    assert {:error, "Could not read path: enoent"} = S3.put(blob, upload)
    refute_received {:s3_request, _, _, _}
  end

  test "a missing object returns false from the AWS 404 response" do
    assert S3.exists?("missing") == false
  end

  test "a mismatched body checksum prevents a successful read", %{blob: blob} do
    assert {:error, :checksum_mismatch} = S3.read(%{blob | checksum: String.duplicate("0", 32)})
  end

  test "the download URL uses the configured endpoint, bucket and expiry", %{blob: blob} do
    uri = HonuWeb.Storage.S3.url(Plug.Test.conn(:get, "/"), blob) |> URI.parse()
    assert uri.host == "s3.example.test"
    assert uri.path == "/test-bucket/" <> blob.key
    params = URI.decode_query(uri.query)
    assert params["X-Amz-Expires"] == "300"
    assert params["X-Amz-Signature"] != nil
    refute_received {:s3_request, _, _, _}
  end

  test "read verifies the bytes when the service uses an opaque ETag", %{
    blob: blob,
    upload: upload
  } do
    contents = File.read!(upload.path)

    client =
      S3Client.client(
        intercept: fn :get, _ -> S3Client.response(200, contents, [{"ETag", "opaque"}]) end
      )

    assert {:ok, ^contents} = S3.read(blob, s3_client: client)
  end

  test "a PUT uses a signed creation condition and upload ID", %{blob: blob, upload: upload} do
    id = Ecto.UUID.generate()
    assert {:ok, ^blob} = S3.put(blob, upload, operation_id: id)
    assert_received {:s3_headers, :put, headers}
    assert headers["if-none-match"] == "*"
    assert headers["x-amz-meta-honu-upload-id"] == id
    assert headers["authorization"] =~ "if-none-match"
    assert headers["authorization"] =~ "x-amz-meta-honu-upload-id"
    refute_received {:s3_request, :head, _, _}
  end

  test "a response lost after a successful PUT can be reconciled without a retry", %{
    blob: blob,
    upload: upload
  } do
    id = Ecto.UUID.generate()
    objects = :ets.new(:objects, [:set, :public])

    client =
      S3Client.client(
        objects: objects,
        intercept: fn
          :put, perform ->
            assert {:ok, %{status_code: 200}} = perform.()
            {:error, :timeout}

          _, perform ->
            perform.()
        end
      )

    opts = [s3_client: client, operation_id: id]
    assert {:error, :timeout} = S3.put(blob, upload, opts)
    assert :owned = S3.upload_status(blob, id, opts)
    assert_received {:s3_request, :put, _, _}
    assert_received {:s3_request, :head, _, _}
    refute_received {:s3_request, :put, _, _}
    refute_received {:s3_request, :delete, _, _}
  end

  test "a conflicting request or a transport error never implies a missing object", %{
    blob: blob,
    upload: upload
  } do
    for {response, expected} <- [
          {S3Client.response(409), :conflict},
          {S3Client.response(503, "sensitive details"), {:http, 503}},
          {{:error, %{reason: :timeout, request: "private"}}, :timeout},
          {{:error, {:closed, "private"}}, :transport}
        ] do
      client = S3Client.client(intercept: fn _, _ -> response end)
      opts = [s3_client: client]
      assert {:error, ^expected} = S3.put(blob, upload, opts)
      assert {:error, _} = S3.exists?(blob, opts)
      assert {:error, _} = S3.upload_status(blob, Ecto.UUID.generate(), opts)
      assert {:error, _} = S3.delete(blob, opts)
    end
  end
end
