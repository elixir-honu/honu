defmodule Honu.Attachments.UploadTest do
  # Tests change the shared storage config.
  use HonuTest.DataCase, async: false

  import ExUnit.CaptureLog
  import HonuTest.SchemaFixtures

  alias Honu.Attachments
  alias Honu.Attachments.Attachment
  alias Honu.Attachments.Blob
  alias Honu.Storage
  alias Honu.Storage.Disk
  alias HonuTest.Book
  alias HonuTest.UploadStorage
  alias HonuTest.User
  alias HonuTest.UserAttachment

  @moduletag :capture_log

  test "casting and identifying new uploads do not write rows or call storage" do
    track_uploads()

    changeset =
      %User{}
      |> User.changeset(user_attributes(%{"avatar" => upload("avatar.png")}))
      |> Honu.Changeset.cast_attachment(:avatar, require_detected_type: true)
      |> Honu.Changeset.put_attachment(:documents, [upload("file.png")],
        require_detected_type: true
      )

    assert changeset.valid?
    refute_received {:put, _}
    refute_received {:delete, _}
    refute Repo.exists?(Blob)
    refute Repo.exists?(User)
    refute Repo.exists?(UserAttachment)
  end

  test "the existing upload helper persists the type identified from the file" do
    file = %{upload("avatar.jpg") | content_type: "image/jpeg"}
    user = user_with_attachments_fixture(%{"avatar" => file})

    assert user.avatar.blob.content_type == "image/png"
    assert Repo.get!(Blob, user.avatar.blob_id).content_type == "image/png"
  end

  test "editing a returned record writes only newly supplied files" do
    book = book_fixture()
    [first, second] = book.pages
    track_uploads()

    attrs = %{
      "pages" => [
        %{"id" => first.id, "page_number" => 1},
        %{"id" => second.id, "page_number" => 2},
        %{"file" => upload("added.png"), "page_number" => 3}
      ]
    }

    assert {:ok, %{record: updated}} =
             Attachments.update_record_with_attachment(
               {book, &Book.changeset_with_attachments/2},
               attrs,
               [:pages]
             )
             |> Repo.transact()

    assert [kept_first, kept_second, added] = updated.pages
    assert kept_first.blob_id == first.blob_id
    assert kept_second.blob_id == second.blob_id
    assert_received {:put, %Blob{filename: "added.png"}}
    refute_received {:put, _}
    refute Map.has_key?(added.blob, :path)
  end

  test "an attachment changeset can discard extra form fields without losing the file" do
    avatar_changeset = fn attachment, params ->
      UserAttachment.changeset(attachment, Map.take(params, ["name", "blob"]))
    end

    user_changeset = fn user, attrs ->
      user
      |> User.changeset(attrs)
      |> Attachment.attachments_changeset(attrs, avatar: avatar_changeset)
    end

    attrs = user_attributes(%{"avatar" => upload("avatar.png")})

    assert {:ok, %{record: user}} =
             Attachments.create_record_with_attachment({%User{}, user_changeset}, attrs, [:avatar])
             |> Repo.transact()

    assert_blob(user.avatar.blob)
  end

  test "a failed upload stops the list and undoes new writes across associations" do
    track_uploads()

    attrs =
      user_attributes(%{
        "avatar" => upload("avatar.png"),
        "documents" => [upload("first.png"), upload("taken.png"), upload("last.png")]
      })

    assert {:error, :upload, record, %{record: record}} = create_user(attrs)
    [first, taken, last] = record.documents
    assert first.blob.filename == "first.png"
    assert last.blob.filename == "last.png"

    for blob <- [record.avatar.blob, first.blob] do
      assert_received {:put, ^blob}
      assert_received {:delete, ^blob}
      refute Disk.exists?(blob)
      refute Repo.get(Blob, blob.id)
    end

    assert_received {:put, %Blob{filename: "taken.png"}}
    refute_received {:put, _}
    refute_received {:delete, _}
    assert File.read!(Disk.path_for(taken.blob.key)) == "original"
    refute Repo.get(User, record.id)
  end

  test "a failed first attachment skips later associations and deletes nothing" do
    track_uploads()

    attrs =
      user_attributes(%{"avatar" => upload("taken.png"), "documents" => [upload("later.png")]})

    assert {:error, :upload, _, _} = create_user(attrs)
    assert_received {:put, %Blob{filename: "taken.png"}}
    refute_received {:put, _}
    refute_received {:delete, _}
  end

  test "a rejected edit keeps both reused pages and replaced files" do
    book = book_fixture()
    [kept, replaced] = book.pages
    track_uploads()

    attrs = %{
      "title" => "Rejected",
      "pages" => %{
        "0" => %{"id" => kept.id, "page_number" => 1},
        "1" => %{"file" => upload("new.png"), "page_number" => 3},
        "2" => %{"file" => upload("taken.png"), "page_number" => 4}
      }
    }

    result =
      Attachments.update_record_with_attachment(
        {book, &Book.changeset_with_attachments/2},
        attrs,
        [:pages]
      )
      |> Repo.transact()

    assert {:error, :upload, _, _} = result
    assert_received {:put, %Blob{filename: "new.png"} = new}
    assert_received {:put, %Blob{filename: "taken.png"}}
    refute_received {:put, _}
    assert_received {:delete, ^new}
    refute_received {:delete, _}
    refute Disk.exists?(new)
    assert Repo.get!(Book, book.id).title == book.title
    assert_blob(kept.blob)
    assert_blob(replaced.blob)
  end

  test "a raised storage error rolls back earlier writes and propagates" do
    track_uploads()

    attrs =
      user_attributes(%{"avatar" => upload("avatar.png"), "documents" => [upload("raise.png")]})

    assert_raise RuntimeError, "upload failed", fn -> create_user(attrs) end
    assert_received {:put, %Blob{filename: "avatar.png"} = avatar}
    assert_received {:delete, ^avatar}
    refute Disk.exists?(avatar)
    refute Repo.get(Blob, avatar.id)
  end

  test "cleanup errors are reported without masking the upload failure or skipping other files" do
    track_uploads()

    attrs =
      user_attributes(%{
        "avatar" => upload("avatar.png"),
        "documents" => Enum.map(~w(undeletable.png raise-on-delete.png taken.png), &upload/1)
      })

    log =
      capture_log(fn ->
        assert {:error, :upload, _, _} = create_user(attrs)
      end)

    assert log =~ "delete failed"
    assert log =~ "delete raised"
    assert_received {:delete, %Blob{filename: "avatar.png"} = avatar}
    refute Disk.exists?(avatar)
  end

  defp track_uploads do
    config = Application.fetch_env!(:honu, Storage)
    on_exit(fn -> Application.put_env(:honu, Storage, config) end)

    Application.put_env(
      :honu,
      Storage,
      Keyword.merge(config, storage: UploadStorage, test_pid: self())
    )
  end

  defp create_user(attrs) do
    Attachments.create_record_with_attachment(
      {%User{}, &User.changeset_with_attachments/2},
      attrs,
      User.attachments()
    )
    |> Repo.transact()
  end

  defp upload(filename) do
    %Plug.Upload{
      filename: filename,
      path: "test/support/images/elixir.png",
      content_type: "image/png"
    }
  end
end
