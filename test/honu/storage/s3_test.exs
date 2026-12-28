defmodule Honu.Storage.S3Test do
  use ExUnit.Case, async: true

  alias Honu.Attachments.Blob
  alias Honu.Storage.S3
  alias Honu.Upload
  alias HonuTest.CustomUpload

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

  test "a mismatched ETag prevents a successful read", %{blob: blob} do
    assert {:error, message} = S3.read(%{blob | checksum: String.duplicate("0", 32)})
    assert message =~ "doesn't match blob checksum"
  end

  test "the download URL uses the configured endpoint, bucket and expiry", %{blob: blob} do
    uri = HonuWeb.Storage.S3.url(Plug.Test.conn(:get, "/"), blob) |> URI.parse()
    assert uri.host == "test-bucket.s3.example.test"
    assert uri.path == "/" <> blob.key
    params = URI.decode_query(uri.query)
    assert params["X-Amz-Expires"] == "300"
    assert params["X-Amz-Signature"] != nil
    refute_received {:s3_request, _, _, _}
  end
end
