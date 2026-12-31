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

  describe "content type identification" do
    test "file bytes take precedence over a conflicting declaration and extension" do
      file = %Plug.Upload{path: @image, filename: "avatar.jpg", content_type: "image/jpeg"}
      upload = Upload.new(file)

      assert upload.declared_content_type == "image/jpeg"
      assert upload.detected_content_type == "image/png"
      assert upload.content_type == "image/png"

      attrs = Blob.build(upload)
      assert attrs.content_type == "image/png"
      refute Map.has_key?(attrs, :declared_content_type)
      refute Map.has_key?(attrs, :detected_content_type)
    end

    @tag :tmp_dir
    test "a declaration can supply a type when the bytes are unknown", %{tmp_dir: dir} do
      path = Path.join(dir, "upload")
      File.write!(path, "plain text")

      file = %Plug.Upload{
        path: path,
        filename: "photo.png",
        content_type: "TEXT/PLAIN; charset=UTF-8"
      }

      upload = Upload.new(file)
      assert upload.declared_content_type == file.content_type
      assert upload.detected_content_type == nil
      assert upload.content_type == "text/plain"
    end

    @tag :tmp_dir
    test "uses the original filename for missing, generic or malformed declarations", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "temporary.jpg")
      File.write!(path, "plain text")

      for type <- [
            nil,
            "",
            "APPLICATION/OCTET-STREAM",
            "bad type",
            "image/*",
            "text/plain, image/jpeg"
          ] do
        upload = Upload.new(%Plug.Upload{path: path, filename: "photo.png", content_type: type})
        assert upload.declared_content_type == type
        assert upload.detected_content_type == nil
        assert upload.content_type == "image/png"
      end
    end

    @tag :tmp_dir
    test "falls back to binary for an empty file without a usable hint", %{tmp_dir: dir} do
      path = Path.join(dir, "unknown")
      File.write!(path, "")
      upload = Upload.new(path)
      assert upload.declared_content_type == nil
      assert upload.detected_content_type == nil
      assert upload.content_type == "application/octet-stream"
    end

    @tag :tmp_dir
    test "a path supplies a filename but has no declared type", %{tmp_dir: dir} do
      path = Path.join(dir, "data.csv")
      File.write!(path, "one,two")
      upload = Upload.new(path)
      assert upload.declared_content_type == nil
      assert upload.detected_content_type == nil
      assert upload.content_type == "text/csv"
    end

    @tag :tmp_dir
    test "recognizes JPEG, GIF, WebP and PDF signatures", %{tmp_dir: dir} do
      path = Path.join(dir, "upload")

      for {type, header} <- [
            {"image/jpeg", <<0xFF, 0xD8, 0xFF, 0xE0>>},
            {"image/gif", "GIF87a"},
            {"image/gif", "GIF89a"},
            {"image/webp", File.read!("test/support/images/elixir.webp")},
            {"application/pdf", "%PDF-1.6"}
          ] do
        File.write!(path, header)
        upload = Upload.new(path)
        assert upload.detected_content_type == type
        assert upload.content_type == type
      end
    end

    @tag :tmp_dir
    test "a RIFF header alone or a different chunk cannot pass WebP detection", %{tmp_dir: dir} do
      path = Path.join(dir, "upload.webp")

      for bytes <- [
            <<"RIFF", 100::little-32, "WEBP">>,
            <<"RIFF", 100::little-32, "WEBPJUNK", 5::little-32, "bytes">>,
            <<"RIFF", 1::little-32, "WEBPVP8 ", 5::little-32, "bytes">>
          ] do
        File.write!(path, bytes)
        assert Upload.new(path).detected_content_type == nil
      end
    end

    test "a custom detector receives a bounded prefix only once" do
      detect = fn header ->
        send(self(), {:header, byte_size(header)})
        "application/x-example"
      end

      upload = Upload.new(@image, detect: detect)
      assert upload.detected_content_type == "application/x-example"
      assert upload.content_type == "application/x-example"
      assert Upload.new(upload) == upload
      assert_receive {:header, 4096}
      refute_received {:header, _}
    end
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
    assert attrs.checksum == "sha256-6GDIMkaMEHddIDm0E61FjZyKMeUOAGGk3/CrLCwOzpg="
    refute Map.has_key?(attrs, :source)
    refute Map.has_key?(attrs, :path)
    refute Map.has_key?(attrs, :upload)
    refute_received {:read_upload, _}
  end
end
