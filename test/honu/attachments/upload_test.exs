defmodule Honu.Attachments.UploadTest do
  use HonuTest.DataCase, async: false
  import HonuTest.StorageConfig

  import Ecto.Changeset
  import Honu.Changeset, only: [cast_attachment: 2, cast_attachment: 3, put_attachment: 4]
  import HonuTest.SchemaFixtures

  alias Honu.Attachments.Blob
  alias Honu.Storage.Disk
  alias HonuTest.Book
  alias HonuTest.StagingStorage
  alias HonuTest.User
  alias HonuTest.UserAttachment

  test "casting and identifying new uploads do not write rows or call storage" do
    changeset =
      %User{}
      |> User.changeset(user_attributes(%{"avatar" => upload("avatar.png")}))
      |> cast_attachment(:avatar, require_detected_type: true)
      |> put_attachment(:documents, [upload("file.png")], require_detected_type: true)

    assert changeset.valid?
    refute Repo.exists?(Blob)
    refute Repo.exists?(User)
    refute Repo.exists?(UserAttachment)
    assert get_field(changeset, :avatar).blob.key == nil
  end

  test "the saved blob uses the type identified from the file" do
    file = %{upload("avatar.jpg") | content_type: "image/jpeg"}
    user = user_with_attachments_fixture(%{"avatar" => file})

    assert user.avatar.blob.content_type == "image/png"
    assert Repo.get!(Blob, user.avatar.blob_id).content_type == "image/png"
  end

  test "editing a returned record writes only newly supplied files" do
    book = book_fixture()
    [first, second] = book.pages

    attrs = %{
      "pages" => [
        %{"id" => first.id, "page_number" => 1},
        %{"id" => second.id, "page_number" => 2},
        %{"file" => upload("added.png"), "page_number" => 3}
      ]
    }

    assert {:ok, updated} =
             book
             |> Book.changeset(attrs)
             |> cast_attachment(:pages)
             |> track_uploads()
             |> Repo.update()

    assert [kept_first, kept_second, added] = updated.pages
    assert kept_first.blob_id == first.blob_id
    assert kept_second.blob_id == second.blob_id
    assert_received {:put, %Blob{filename: "added.png"}}
    refute_received {:put, _}
    refute Map.has_key?(added.blob, :path)
    assert Honu.attached?(added)
  end

  test "an attachment changeset can discard extra form fields without losing the file" do
    avatar_changeset = fn attachment, params ->
      UserAttachment.changeset(attachment, Map.take(params, ["name", "blob"]))
    end

    attrs = user_attributes(%{"avatar" => %{"file" => upload("avatar.png"), "extra" => "value"}})

    assert {:ok, user} =
             %User{}
             |> User.changeset(attrs)
             |> cast_attachment(:avatar, with: avatar_changeset)
             |> Honu.upload()
             |> Repo.insert()

    assert_blob(user.avatar.blob)
  end

  test "a collision stops the batch and leaves earlier files staged across associations" do
    attrs =
      user_attributes(%{
        "avatar" => upload("avatar.png"),
        "documents" => [upload("first.png"), upload("taken.png"), upload("last.png")]
      })

    assert {:error, rejected} = create_user(attrs)
    assert {"could not upload file", _} = rejected.errors[:documents]
    assert_received {:put, %Blob{filename: "avatar.png"} = avatar}
    assert_received {:put, %Blob{filename: "first.png"} = first}
    assert_received {:put, %Blob{filename: "taken.png"} = taken}
    refute_received {:put, _}

    for blob <- [avatar, first] do
      assert Repo.get!(Blob, blob.id).status == :staged
      assert Disk.exists?(blob)
    end

    assert File.read!(Disk.path_for(taken.key)) == "original"
    refute Repo.get(Blob, taken.id)
    refute Repo.exists?(User)
  end

  test "a failed first attachment skips later associations and deletes nothing" do
    attrs =
      user_attributes(%{"avatar" => upload("taken.png"), "documents" => [upload("later.png")]})

    assert {:error, rejected} = create_user(attrs)
    assert {"could not upload file", _} = rejected.errors[:avatar]
    assert_received {:put, %Blob{filename: "taken.png"} = taken}
    refute_received {:put, _}
    assert File.read!(Disk.path_for(taken.key)) == "original"
    refute Repo.exists?(Blob)
  end

  test "a rejected edit keeps both reused pages and replaced files" do
    book = book_fixture()
    [kept, replaced] = book.pages

    attrs = %{
      "title" => "Rejected",
      "pages" => %{
        "0" => %{"id" => kept.id, "page_number" => 1},
        "1" => %{"file" => upload("new.png"), "page_number" => 3},
        "2" => %{"file" => upload("taken.png"), "page_number" => 4}
      }
    }

    assert {:error, rejected} =
             book
             |> Book.changeset(attrs)
             |> cast_attachment(:pages)
             |> track_uploads()
             |> Repo.update()

    assert {"could not upload file", _} = rejected.errors[:pages]
    assert_received {:put, %Blob{filename: "new.png"} = new}
    assert_received {:put, %Blob{filename: "taken.png"}}
    refute_received {:put, _}
    assert Disk.exists?(new)
    assert Repo.get!(Blob, new.id).status == :staged
    assert Repo.get!(Book, book.id).title == book.title
    assert_blob(kept.blob)
    assert_blob(replaced.blob)
  end

  test "an adapter exception leaves the reserved key and previous uploads identifiable" do
    attrs =
      user_attributes(%{"avatar" => upload("avatar.png"), "documents" => [upload("raise.png")]})

    assert {:error, rejected} = create_user(attrs)
    assert {"could not upload file", _} = rejected.errors[:documents]
    assert_received {:put, %Blob{filename: "avatar.png"} = avatar}
    assert_received {:put, %Blob{filename: "raise.png"} = failed}
    assert Disk.exists?(avatar)
    assert Repo.get!(Blob, avatar.id).status == :staged
    reservation = Repo.get!(Blob, failed.id)
    assert reservation.status == :uploading
    assert reservation.operation_id == failed.operation_id
    refute Repo.exists?(User)
  end

  test "a later database failure leaves all the verified files staged" do
    attrs =
      user_attributes(%{
        "avatar" => upload("avatar.png"),
        "documents" => [upload("one.png"), upload("two.png")]
      })

    changeset =
      %User{}
      |> User.changeset(attrs)
      |> cast_attachment(:avatar)
      |> cast_attachment(:documents)
      |> track_uploads()

    assert {:error, :undo} =
             Repo.transact(fn ->
               assert {:ok, _} = Repo.insert(changeset)
               {:error, :undo}
             end)

    refute Repo.exists?(User)
    assert Repo.aggregate(Blob, :count) == 3

    for blob <- Repo.all(Blob) do
      assert blob.status == :staged
      assert Disk.exists?(blob)
    end
  end

  defp create_user(attrs) do
    %User{}
    |> User.changeset(attrs)
    |> cast_attachment(:avatar)
    |> cast_attachment(:documents)
    |> track_uploads()
    |> Repo.insert()
  end

  defp track_uploads(changeset) do
    owner = self()

    put = fn blob, upload, opts ->
      send(owner, {:put, blob})

      case blob.filename do
        "taken.png" ->
          path = Disk.path_for(blob.key, opts)
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, "original")

        "raise.png" ->
          raise "upload failed"

        _ ->
          :ok
      end

      Disk.put(blob, upload, opts)
    end

    with_storage(StagingStorage, [put: put], fn -> Honu.upload(changeset) end)
  end

  defp upload(filename) do
    %Plug.Upload{
      filename: filename,
      path: "test/support/images/elixir.png",
      content_type: "image/png"
    }
  end
end
