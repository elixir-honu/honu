defmodule Honu.UploadTest do
  use ExUnit.Case, async: true

  alias Honu.Attachments.Blob
  alias Honu.Upload
  alias HonuTest.CustomUpload

  @image "test/support/images/elixir.png"

  test "a Plug upload keeps its supplied filename and content type separate from its path" do
    source = %Plug.Upload{path: @image, filename: "avatar.png", content_type: "image/png"}
    upload = Upload.new(source)

    assert upload.source == source
    assert upload.filename == "avatar.png"
    assert upload.content_type == "image/png"
    assert upload.byte_size == 34_957
    assert upload.path == @image
    refute inspect(upload) =~ @image
  end

  test "a trusted file path supplies the filename and inferred content type" do
    upload = Upload.new(@image)

    assert upload.path == Path.expand(@image)
    assert upload.filename == "elixir.png"
    assert upload.content_type == "image/png"
    assert upload.byte_size == 34_957
    assert {:ok, contents} = Honu.Uploadable.contents(upload.source)
    assert contents == File.read!(@image)
  end

  test "a directory cannot be used as an upload" do
    assert_raise ArgumentError, "expected a regular file for upload", fn ->
      Upload.new("test/support/images")
    end
  end

  test "building blob attributes preserves custom metadata without carrying upload inputs" do
    source = %CustomUpload{file: @image, name: "original.png"}
    upload = %{Upload.new(source) | filename: "final.png", metadata: %{"alt" => "Elixir"}}
    attrs = Blob.build(upload)

    assert upload.source == source
    assert attrs.filename == "final.png"
    assert attrs.content_type == "image/png"
    assert attrs.metadata == %{"alt" => "Elixir"}
    assert attrs.byte_size == 34_957
    assert attrs.checksum == "630523f18b6f5b4d56fa3e1b3510c2ac"
    refute Map.has_key?(attrs, :source)
    refute Map.has_key?(attrs, :path)
    refute Map.has_key?(attrs, :upload)
    refute_received {:read_upload, _}
  end
end
