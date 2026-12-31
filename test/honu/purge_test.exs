defmodule Honu.PurgeTest do
  use HonuTest.DataCase, async: false
  import HonuTest.StorageConfig

  import HonuTest.SchemaFixtures

  alias Honu.Attachments.Blob
  alias Honu.Storage.Disk
  alias Honu.Tide
  alias HonuTest.PurgeStorage
  alias HonuTest.UserAttachment

  test "purge deletes the authorized attachment, file and blob without preloading the blob" do
    user = user_with_attachments_fixture()
    avatar = Repo.one!(Ecto.assoc(user, :avatar))
    refute Ecto.assoc_loaded?(avatar.blob)
    assert {:ok, removed} = Honu.purge(avatar)
    assert removed.id == avatar.id
    assert Ecto.get_meta(removed, :state) == :deleted
    refute Repo.get(UserAttachment, avatar.id)
    refute Repo.get(Blob, avatar.blob_id)
    refute Disk.exists?(user.avatar.blob)
    assert {:error, :stale} = Honu.purge(avatar)
    for document <- user.documents, do: assert_blob(document.blob)
  end

  test "an old edit cannot purge a replacement" do
    user = user_with_attachments_fixture()

    replacement =
      user
      |> Ecto.Changeset.change()
      |> Honu.Changeset.put_attachment(:avatar, blob_fixture())
      |> Repo.update!()

    assert {:error, :stale} = Honu.purge(user.avatar)
    assert_marked_for_deletion(user.avatar.blob)
    assert_blob(replacement.avatar.blob)
    assert Repo.one!(Ecto.assoc(user, :avatar)).blob_id == replacement.avatar.blob_id
  end

  test "a failed deletion reports a committed detach and can be retried by Tide" do
    avatar = user_with_attachments_fixture().avatar
    id = avatar.blob_id
    fail = fn _ -> {:error, :eacces} end

    assert {:error, {:purge_pending, ^id, {:storage, :delete, :eacces}}} =
             with_storage(PurgeStorage, [delete: fail], fn -> Honu.purge(avatar) end)

    refute Repo.get(UserAttachment, avatar.id)
    assert_marked_for_deletion(avatar.blob)
    assert {:error, :stale} = Honu.purge(avatar)
    assert {:ok, 1} = Tide.run(Repo)
    refute Disk.exists?(avatar.blob)
    refute Repo.get(Blob, id)
  end

  test "purge_blob discards an unused staged file and bypasses retention for a detached file" do
    staged = blob_fixture()
    assert :ok = Honu.purge_blob(staged)
    refute Disk.exists?(staged)
    refute Repo.get(Blob, staged.id)
    assert {:error, :not_available} = Honu.purge_blob(staged)

    avatar = user_with_attachments_fixture().avatar
    assert {:ok, _} = Honu.detach(avatar)
    assert {:ok, 0} = Tide.run(Repo, retention_seconds: 3600)
    assert :ok = Honu.purge_blob(avatar.blob)
    refute Disk.exists?(avatar.blob)
    refute Repo.get(Blob, avatar.blob_id)
  end

  test "purge_blob checks the stored key and rejects uploading and attached files" do
    staged = blob_fixture()
    assert {:error, :not_available} = Honu.purge_blob(%{staged | key: "wrong"})
    user = user_fixture(%{"avatar" => staged})
    assert {:error, :not_available} = Honu.purge_blob(staged)
    assert Repo.one!(Ecto.assoc(user, :avatar)).blob_id == staged.id
    assert_blob(staged)

    uploading =
      blob_fixture()
      |> Ecto.Changeset.change(status: :uploading, operation_id: Ecto.UUID.generate())
      |> Repo.update!()

    assert {:error, :not_available} = Honu.purge_blob(uploading)
    assert_blob(uploading)
  end

  test "a storage timeout leaves the claim in place and does not expose a staged file" do
    blob = blob_fixture()
    id = blob.id

    block = fn _ ->
      receive do
        :resume -> :ok
      end
    end

    assert {:error, {:purge_pending, ^id, {:storage, :delete, :timeout}}} =
             with_storage(PurgeStorage, [delete: block], fn ->
               Honu.purge_blob(blob, storage_opts: [timeout: 100])
             end)

    saved = Repo.get!(Blob, id)
    assert saved.status == :purging
    assert saved.deleted_at
    assert saved.operation_id
    assert {:error, :not_found} = Honu.read_blob(blob)
    assert {:error, :not_available} = Honu.purge_blob(blob)
    assert {:ok, 0} = Tide.run(Repo)
    assert Disk.exists?(blob)
  end

  test "an adapter exception leaves a retryable mark and omits sensitive details" do
    blob = blob_fixture()
    id = blob.id
    fail = fn _ -> raise "private information" end

    assert {:error, {:purge_pending, ^id, {:storage, :delete, :failed}}} =
             with_storage(PurgeStorage, [delete: fail], fn -> Honu.purge_blob(blob) end)

    assert_marked_for_deletion(blob)
    assert :ok = Honu.purge_blob(blob)
  end

  test "invalid cleanup options and outer transactions fail before detaching or deleting" do
    avatar = user_with_attachments_fixture().avatar
    staged = blob_fixture()
    deleted = deleted_blob_fixture(~U[2020-01-01 00:00:00.000000Z])

    for opts <- [[purge_lease_seconds: 0], [storage_opts: [timeout: 0]], [storage: String]] do
      assert_raise ArgumentError, fn -> Honu.purge(avatar, opts) end
    end

    assert {:ok, :done} =
             Repo.transact(fn ->
               assert_raise ArgumentError, ~r/outside a transaction/, fn -> Honu.purge(avatar) end

               assert_raise ArgumentError, ~r/outside a transaction/, fn ->
                 Honu.purge_blob(staged)
               end

               assert_raise ArgumentError, ~r/outside a transaction/, fn -> Tide.run(Repo) end
               {:ok, :done}
             end)

    assert Repo.get!(UserAttachment, avatar.id).blob_id == avatar.blob_id
    assert_blob(avatar.blob)
    assert_blob(staged)
    assert_marked_for_deletion(deleted)
  end
end
