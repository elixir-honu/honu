defmodule Honu.ChangesetTest do
  use ExUnit.Case, async: true

  import Ecto.Changeset
  import Honu.Changeset

  alias Honu.Upload
  alias HonuTest.Book
  alias HonuTest.BookAttachment
  alias HonuTest.CustomUpload
  alias HonuTest.Profile
  alias HonuTest.User

  @image "test/support/images/elixir.png"

  describe "cast_attachment/3" do
    test "a Plug upload builds a pending blob without a key or checksum" do
      file = image()
      changeset = user(%{"avatar" => file}) |> cast_attachment(:avatar)

      assert changeset.valid?
      assert changeset.params["avatar"] == file
      avatar = get_change(changeset, :avatar)
      assert get_field(avatar, :name) == "avatar"
      blob = get_change(avatar, :blob)
      assert %Upload{source: ^file} = blob.params["upload"]
      assert get_field(blob, :filename) == "image.png"
      assert get_field(blob, :byte_size) == 34_957
      assert get_field(blob, :content_type) == "image/png"
      assert get_field(blob, :key) == nil
      assert get_field(blob, :checksum) == nil
    end

    test "accepts multiple uploads and indexed rows with their own fields" do
      changeset =
        user(%{documents: [image("first.png"), image("second.png")]})
        |> cast_attachment(:documents)

      assert changeset.valid?

      assert Enum.map(get_field(changeset, :documents), & &1.blob.filename) ==
               ["first.png", "second.png"]

      params = %{
        "10" => %{"file" => image("last.png"), "page_number" => "2"},
        "2" => %{"file" => image("first.png"), "page_number" => "1"}
      }

      changeset = cast(%Book{}, %{pages: params}, []) |> cast_attachment(:pages)

      assert changeset.valid?
      assert [first, last] = get_field(changeset, :pages)
      assert first.page_number == 1
      assert first.blob.filename == "first.png"
      assert last.page_number == 2
      assert last.blob.filename == "last.png"
    end

    test "preserves errors from the child changeset" do
      changeset = cast(%Book{}, %{pages: [%{file: image()}]}, []) |> cast_attachment(:pages)
      refute changeset.valid?
      assert [page] = get_change(changeset, :pages)
      assert {"can't be blank", _} = page.errors[:page_number]
    end

    test "supports custom child changesets and preserves filename changes" do
      callback = fn page, attrs ->
        page
        |> BookAttachment.changeset(attrs)
        |> validate_number(:page_number, greater_than: 0)
        |> update_change(:blob, &put_change(&1, :filename, "cover.png"))
      end

      changeset =
        cast(%Book{}, %{"pages" => [%{"file" => image(), "page_number" => "0"}]}, [])
        |> cast_attachment(:pages, with: callback)

      refute changeset.valid?
      assert [page] = get_change(changeset, :pages)
      assert {"must be greater than %{number}", _} = page.errors[:page_number]
      assert get_field(page, :blob).filename == "cover.png"
    end

    test "a collection callback receives the position and can cast only child fields" do
      callback = fn page, attrs, index ->
        page
        |> cast(attrs, [])
        |> put_change(:page_number, index + 1)
      end

      changeset =
        cast(%Book{}, %{pages: [image("a.png"), image("b.png")]}, [])
        |> cast_attachment(:pages, with: callback)

      assert changeset.valid?
      assert [first, second] = get_field(changeset, :pages)
      assert first.page_number == 1
      assert second.page_number == 2
      assert first.blob.filename == "a.png"
      assert second.blob.filename == "b.png"
    end

    test "a single upload uses the declared name and the schema's fixed filter" do
      changeset = cast(%Book{}, %{cover: image()}, []) |> cast_attachment(:cover)
      assert changeset.valid?
      assert %BookAttachment{name: "cover", page_number: 1} = get_field(changeset, :cover)
    end

    test "omission leaves the association alone and required fields still report errors" do
      changeset = user(%{}) |> cast_attachment(:avatar)
      assert changeset.valid?
      refute changed?(changeset, :avatar)

      changeset = user(%{}) |> cast_attachment(:avatar, required: true)
      assert {"can't be blank", _} = changeset.errors[:avatar]
    end

    test "rejects paths, private fields, arbitrary blob data and unknown IDs" do
      for input <- [
            @image,
            %{"file" => @image},
            %{file: @image},
            %{"file" => image(), "blob" => %{"key" => "chosen"}},
            %{file: image(), blob_id: Ecto.UUID.generate()},
            %{"file" => image(), "record_id" => 1},
            %{"file" => image(), "name" => "documents"},
            %{"file" => image(), "key" => "chosen"},
            %{"file" => image(), "detected_content_type" => "image/png"},
            %{"file" => image(), "declared_content_type" => "image/png"},
            %{"file" => image(), "path" => @image},
            %{"file" => image(), "id" => Ecto.UUID.generate()},
            %{"file" => %{"path" => @image}},
            %{"file" => nil},
            %Upload{source: @image, filename: "image.png", path: @image, byte_size: 1}
          ] do
        changeset = user(%{"avatar" => input}) |> cast_attachment(:avatar)
        refute changeset.valid?
        assert {"is invalid", _} = changeset.errors[:avatar]
        refute changed?(changeset, :avatar)
      end
    end

    test "invalid form input uses the configured error message" do
      changeset =
        user(%{"avatar" => @image}) |> cast_attachment(:avatar, invalid_message: "invalid file")

      assert {"invalid file", _} = changeset.errors[:avatar]
    end

    test "rejects invalid collections without dropping rows or treating them as empty" do
      for input <- [
            nil,
            image(),
            "bad",
            [image(), "bad"],
            %{"file" => image()},
            %{"0" => %{"blob_id" => "bad"}}
          ] do
        changeset = user(%{"documents" => input}) |> cast_attachment(:documents)
        refute changeset.valid?
        assert {"is invalid", _} = changeset.errors[:documents]
        refute changed?(changeset, :documents)
      end
    end

    @tag :tmp_dir
    test "reports a missing temporary file without exposing its path", %{tmp_dir: dir} do
      file = %{image() | path: Path.join(dir, "missing.png")}
      changeset = user(%{"avatar" => file}) |> cast_attachment(:avatar)
      refute changeset.valid?
      assert {"is invalid", _} = changeset.errors[:avatar]
      refute inspect(changeset.errors) =~ file.path
    end

    test "rejects ordinary Ecto associations and unknown fields" do
      assert_raise ArgumentError, ~r/user.*Honu attachment/, fn ->
        cast(%Profile{}, %{}, []) |> cast_attachment(:user)
      end

      assert_raise ArgumentError, ~r/missing.*Honu attachment/, fn ->
        user(%{}) |> put_attachment(:missing, image())
      end
    end
  end

  describe "put_attachment/3" do
    test "accepts trusted paths, uploadable sources and normalized metadata" do
      custom = %CustomUpload{file: @image, name: "custom.png"}
      upload = %{Upload.new(@image) | filename: "final.png", metadata: %{"alt" => "Photo"}}

      changeset =
        change(%User{})
        |> put_attachment(:avatar, upload)
        |> put_attachment(:documents, [@image, custom])

      assert changeset.valid?
      assert get_field(changeset, :avatar).blob.filename == "final.png"
      assert get_field(changeset, :avatar).blob.metadata == %{"alt" => "Photo"}

      assert Enum.map(get_field(changeset, :documents), & &1.blob.filename) ==
               ["elixir.png", "custom.png"]

      refute_received {:read_upload, _}
    end

    test "an application can set metadata on the child as well as a trusted path" do
      changeset = change(%Book{}) |> put_attachment(:pages, [%{file: @image, page_number: 4}])
      assert changeset.valid?
      assert [%{name: "pages", page_number: 4}] = get_field(changeset, :pages)
    end
  end

  describe "content type identification" do
    test "a recognizable file can be mislabelled or have no declared type" do
      for type <- ["application/octet-stream", "image/jpeg", nil] do
        file = %{image("photo.jpg") | content_type: type}
        changeset = user(%{avatar: file}) |> cast_attachment(:avatar, require_detected_type: true)
        assert changeset.valid?
        assert get_field(changeset, :avatar).blob.content_type == "image/png"
      end
    end

    @tag :tmp_dir
    test "permissive fields can use hints while strict fields require detection for every upload",
         %{tmp_dir: dir} do
      path = Path.join(dir, "upload")
      File.write!(path, "plain text")
      file = %{image("bad.png") | path: path}
      changeset = user(%{avatar: file, documents: [image(), file]}) |> cast_attachment(:avatar)

      assert changeset.valid?
      assert get_field(changeset, :avatar).blob.content_type == "image/png"

      strict = cast_attachment(changeset, :documents, require_detected_type: true)
      refute strict.valid?
      assert {_, [validation: :require_detected_type]} = strict.errors[:documents]
      refute inspect(strict.errors) =~ dir
    end

    @tag :tmp_dir
    test "a trusted upload based on a filename alone also fails strict identification", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "file.png")
      File.write!(path, "plain text")
      upload = Upload.new(path)
      assert upload.content_type == "image/png"

      for source <- [path, upload] do
        changeset = put_attachment(change(%User{}), :avatar, source, require_detected_type: true)
        refute changeset.valid?
        assert {_, [validation: :require_detected_type]} = changeset.errors[:avatar]
      end
    end

    test "a field can supply its own detector for form and trusted uploads" do
      opts = [require_detected_type: true, detect: fn _header -> "application/x-example" end]

      changeset =
        user(%{avatar: image()})
        |> cast_attachment(:avatar, opts)
        |> put_attachment(:documents, [@image], opts)

      assert changeset.valid?
      assert get_field(changeset, :avatar).blob.content_type == "application/x-example"
      assert [document] = get_field(changeset, :documents)
      assert document.blob.content_type == "application/x-example"
    end

    @tag :tmp_dir
    test "strict detection ignores a file removed from the submitted list", %{tmp_dir: dir} do
      path = Path.join(dir, "upload")
      File.write!(path, "plain text")
      files = %{"0" => image(), "1" => %{image() | path: path}}

      changeset =
        user(%{"documents" => files, "drop" => ["1"]})
        |> cast_attachment(:documents, drop_param: :drop, require_detected_type: true)

      assert changeset.valid?
      assert [document] = get_field(changeset, :documents)
      assert document.blob.content_type == "image/png"
    end

    test "generic and invalid detector results cannot satisfy strict identification" do
      for type <- [nil, "application/octet-stream", "image/*", "invalid"] do
        changeset =
          user(%{avatar: image()})
          |> cast_attachment(:avatar, detect: fn _ -> type end, require_detected_type: true)

        refute changeset.valid?
        assert {_, [validation: :require_detected_type]} = changeset.errors[:avatar]
      end
    end
  end

  defp user(attrs), do: cast(%User{}, attrs, [])

  defp image(name \\ "image.png"),
    do: %Plug.Upload{filename: name, path: @image, content_type: "image/png"}
end
