defmodule Honu.AttachmentChangesetTest do
  use HonuTest.DataCase, async: true

  import Ecto.Changeset
  import Honu.Changeset
  import HonuTest.SchemaFixtures

  alias Honu.Attachments.Blob
  alias Honu.Storage.Disk
  alias HonuTest.Book
  alias HonuTest.BookAttachment
  alias HonuTest.User
  alias HonuTest.UserAttachment

  describe "existing attachments" do
    test "only a submitted replacement requires the parent association to be loaded" do
      user = user_fixture()
      assert (cast(user, %{}, []) |> cast_attachment(:documents)).valid?

      assert_raise RuntimeError, ~r/preload/, fn ->
        cast(user, %{"documents" => []}, []) |> cast_attachment(:documents)
      end

      assert_raise RuntimeError, ~r/preload/, fn ->
        change(user) |> put_attachment(:avatar, image())
      end
    end

    test "a sort or drop field alone cannot replace an omitted collection" do
      user = user_with_attachments_fixture()

      changeset =
        cast(user, %{"documents_drop" => ["0"], "documents_sort" => []}, [])
        |> cast_attachment(:documents, sort_param: :documents_sort, drop_param: :documents_drop)

      assert changeset.valid?
      refute changed?(changeset, :documents)
    end

    test "empty collection and explicit nil clear associations without writing" do
      user = user_with_attachments_fixture()

      changeset =
        cast(user, %{"documents" => %{}, "avatar" => nil}, [])
        |> cast_attachment(:documents)
        |> cast_attachment(:avatar)

      assert changeset.valid?
      assert get_field(changeset, :documents) == []
      assert get_field(changeset, :avatar) == nil
      assert Enum.all?(get_change(changeset, :documents), &(&1.action == :replace))
      assert get_field(put_attachment(change(user), :documents, []), :documents) == []
      assert get_field(put_attachment(change(user), :avatar, nil), :avatar) == nil
      assert Repo.aggregate(UserAttachment, :count) == 3
      assert_blob(user.avatar.blob)
    end

    test "metadata edits and reordering reuse blobs without identifying them again" do
      book = book_fixture()
      [first, second] = book.pages

      params = [
        %{"id" => second.id, "page_number" => "4"},
        %{"id" => first.id, "page_number" => "3"}
      ]

      changeset =
        cast(book, %{"pages" => params}, [])
        |> cast_attachment(:pages,
          require_detected_type: true,
          detect: fn _ -> flunk("unexpected file read") end
        )

      assert changeset.valid?
      assert [four, three] = get_field(changeset, :pages)
      assert four.blob_id == second.blob_id
      assert four.page_number == 4
      assert three.blob_id == first.blob_id
      assert three.page_number == 3
      assert Enum.all?(get_change(changeset, :pages), &(get_change(&1, :blob) == nil))
    end

    test "new files replace the selected rows and keep the other entries" do
      user = user_with_attachments_fixture()
      [old, keep] = user.documents

      changeset =
        cast(
          user,
          %{"documents" => [%{"id" => old.id, "file" => image()}, %{"id" => keep.id}]},
          []
        )
        |> cast_attachment(:documents, require_detected_type: true)

      assert changeset.valid?
      assert [new, kept] = get_field(changeset, :documents)
      assert new.id == nil
      assert new.blob.filename == "new.png"
      assert kept.blob_id == keep.blob_id

      assert Enum.any?(
               get_change(changeset, :documents),
               &(&1.action == :replace and &1.data.id == old.id)
             )

      assert_blob(old.blob)
    end

    test "replacing a single attachment builds a fresh row and leaves the old file untouched" do
      user = user_with_attachments_fixture()
      params = %{"avatar" => %{"id" => user.avatar.id, "file" => image()}}
      changeset = cast(user, params, []) |> cast_attachment(:avatar)
      assert changeset.valid?
      assert get_change(changeset, :avatar).action == :insert
      assert get_field(changeset, :avatar).id == nil
      assert_blob(user.avatar.blob)
    end

    test "one existing attachment cannot be submitted twice, even on replacement" do
      user = user_with_attachments_fixture()
      id = hd(user.documents).id

      changeset =
        cast(user, %{documents: [%{id: id, file: image()}, %{id: id}]}, [])
        |> cast_attachment(:documents)

      refute changeset.valid?
      assert {"is invalid", _} = changeset.errors[:documents]
    end

    test "a submitted ID must belong to this field and parent" do
      user = user_with_attachments_fixture()
      other = user_with_attachments_fixture()

      for id <- [user.avatar.id, other.avatar.id, hd(other.documents).id] do
        params = %{"documents" => [%{"id" => id, "file" => image()}]}
        changeset = cast(user, params, []) |> cast_attachment(:documents)
        refute changeset.valid?
        refute changed?(changeset, :documents)
      end
    end

    test "the trusted list may keep an attachment and add a stored blob" do
      user = user_with_attachments_fixture()
      [keep, _] = user.documents
      blob = blob_fixture()
      changeset = put_attachment(change(user), :documents, [keep, blob])
      assert changeset.valid?
      assert [first, second] = get_field(changeset, :documents)
      assert first.id == keep.id
      assert second.blob_id == blob.id
      assert second.blob.key == blob.key
    end

    test "assigning a stored blob inserts the attachment and reuses the blob" do
      blob = blob_fixture()
      changeset = User.changeset(%User{}, user_attributes()) |> put_attachment(:avatar, blob)

      assert {:ok, user} = Repo.insert(changeset)
      assert user.avatar.blob_id == blob.id
      assert user.avatar.record_id == user.id
      assert user.avatar.name == "avatar"
      assert Repo.aggregate(Blob, :count) == 1
    end

    test "a stored blob has no evidence of detection for a new strict assignment" do
      changeset =
        put_attachment(change(%User{}), :avatar, blob_fixture(), require_detected_type: true)

      refute changeset.valid?
      assert {_, [validation: :require_detected_type]} = changeset.errors[:avatar]
    end

    test "a pending upload cannot be accidentally persisted" do
      changeset = User.changeset(%User{}, user_attributes()) |> put_attachment(:avatar, image())

      assert_raise ArgumentError, ~r/unstaged/, fn -> Repo.insert(changeset) end

      assert Repo.aggregate(Blob, :count) == 0
      assert Repo.aggregate(User, :count) == 0
    end
  end

  describe "build_attachment/4" do
    test "appends to an unloaded collection and preserves existing children" do
      book = book_fixture()
      parent = Repo.get!(Book, book.id)
      refute Ecto.assoc_loaded?(parent.pages)
      blob = blob_fixture()
      changeset = Honu.build_attachment(parent, :pages, blob, page_number: 3)

      assert changeset.valid?
      assert get_field(changeset, :record_id) == parent.id
      assert get_field(changeset, :name) == "pages"
      assert get_field(changeset, :blob_id) == blob.id
      assert {:ok, page} = Repo.insert(changeset)
      assert page.page_number == 3
      assert page.blob_id == blob.id

      assert Enum.map(Repo.preload(parent, :pages).pages, & &1.id) ==
               Enum.map(book.pages, & &1.id) ++ [page.id]

      assert Repo.aggregate(Blob, :count) == 3
      assert Disk.exists?(blob)
    end

    test "cannot append a second row to a single attachment" do
      user = user_with_attachments_fixture()
      blob = blob_fixture()

      assert_raise ArgumentError, ~r/collection/, fn ->
        Honu.build_attachment(user, :avatar, blob)
      end
    end

    test "runs child validation and rejects attempts to change ownership" do
      book = book_fixture()
      blob = blob_fixture()
      changeset = Honu.build_attachment(book, :pages, blob)
      refute changeset.valid?
      assert {"can't be blank", _} = changeset.errors[:page_number]

      assert_raise ArgumentError, ~r/record_id/, fn ->
        Honu.build_attachment(book, :pages, blob, record_id: book.id + 1)
      end

      assert Repo.aggregate(BookAttachment, :count) == 2
    end

    test "rejects a new owner or a blob without a stored file" do
      user = user_fixture()
      blob = blob_fixture()

      assert_raise ArgumentError, ~r/persisted/, fn ->
        Honu.build_attachment(%User{}, :documents, blob)
      end

      assert_raise ArgumentError, ~r/persisted/, fn ->
        Honu.build_attachment(user, :documents, %Blob{})
      end

      assert_raise ArgumentError, ~r/deleted/, fn ->
        Honu.build_attachment(user, :documents, %{blob | deleted_at: NaiveDateTime.utc_now()})
      end
    end
  end

  defp image do
    %Plug.Upload{
      filename: "new.png",
      path: "test/support/images/elixir.png",
      content_type: "image/png"
    }
  end
end
