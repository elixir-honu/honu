defmodule Honu.Storage.S3Test do
  use ExUnit.Case, async: true

  alias Honu.Attachments.Blob
  alias Honu.Storage.S3

  setup do
    {:ok, blob: struct!(Blob, Blob.build("test/support/images/elixir.png"))}
  end

  test "the AWS client uploads, reads and deletes the same object", %{blob: blob} do
    path = "/test-bucket/" <> blob.key
    contents = File.read!(blob.path)

    assert {:ok, ^blob} = S3.put(blob)
    assert_received {:s3_request, :put, ^path, body}
    assert IO.iodata_to_binary(body) == contents

    assert {:ok, ^contents} = S3.read(blob)
    assert_received {:s3_request, :get, ^path, _}

    assert :ok = S3.delete(blob)
    assert_received {:s3_request, :delete, ^path, _}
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
