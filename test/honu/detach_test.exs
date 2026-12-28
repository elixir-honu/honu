defmodule Honu.DetachTest do
  use HonuTest.DataCase, async: true

  import HonuTest.SchemaFixtures

  alias Honu.Attachments.Blob
  alias HonuTest.UserAttachment

  test "detaches one document without loading its blob or changing its siblings" do
    user = user_with_attachments_fixture()
    [document, sibling] = user.documents
    attachment = Repo.get!(Ecto.assoc(user, :documents), document.id)
    refute Ecto.assoc_loaded?(attachment.blob)

    assert {:ok, removed} = Honu.detach(attachment)
    assert Ecto.get_meta(removed, :state) == :deleted
    assert removed.id == document.id
    assert removed.blob_id == document.blob_id
    refute Repo.get(UserAttachment, document.id)
    assert_marked_for_deletion(document.blob)
    assert {:error, :not_found} = Honu.read_blob(document.blob)
    assert Repo.one!(Ecto.assoc(user, :documents)).id == sibling.id
    assert Repo.one!(Ecto.assoc(user, :avatar)).id == user.avatar.id
    assert_blob(sibling.blob)
    assert_blob(user.avatar.blob)
  end

  test "the parent, field, attachment and expected blob must all match" do
    user = user_with_attachments_fixture()
    other = user_fixture()
    avatar = user.avatar
    [document | _] = user.documents

    for stale <- [
          %{avatar | record_id: other.id},
          %{avatar | name: "documents"},
          %{avatar | id: document.id},
          %{avatar | blob_id: document.blob_id}
        ] do
      assert {:error, :stale} = Honu.detach(stale)
    end

    assert Repo.get!(UserAttachment, avatar.id).blob_id == avatar.blob_id
    assert Repo.get!(Blob, avatar.blob_id).status == :attached
    assert Repo.get!(Blob, document.blob_id).status == :attached
  end

  test "repeating a detach leaves the first deletion time unchanged" do
    avatar = user_with_attachments_fixture().avatar
    assert {:ok, _} = Honu.detach(avatar, repo: Repo)
    deleted = Repo.get!(Blob, avatar.blob_id)
    assert %DateTime{} = deleted.deleted_at

    assert {:error, :stale} = Honu.detach(avatar)
    assert Repo.get!(Blob, avatar.blob_id).deleted_at == deleted.deleted_at
  end

  test "rejects a blob, an unsaved attachment or a partial attachment" do
    avatar = user_with_attachments_fixture().avatar

    for invalid <- [avatar.blob, %UserAttachment{}, %{avatar | blob_id: nil}] do
      assert_raise ArgumentError, ~r/persisted Honu attachment/, fn -> Honu.detach(invalid) end
    end

    assert Repo.get!(UserAttachment, avatar.id).blob_id == avatar.blob_id
  end
end
