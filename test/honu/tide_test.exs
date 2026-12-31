defmodule Honu.TideTest do
  use HonuTest.DataCase, async: false
  import HonuTest.StorageConfig

  import HonuTest.SchemaFixtures

  alias Honu.Attachments.Blob
  alias Honu.Storage.Disk
  alias Honu.Tide
  alias HonuTest.ClaimingRepo
  alias HonuTest.PurgeStorage

  @cutoff ~U[2026-01-02 00:00:00.123456Z]
  @past ~U[2026-01-02 00:00:00.123455Z]

  test "only marks strictly before the cutoff qualify, across multiple batches" do
    active = blob_fixture()
    pending = deleted_blob_fixture(@cutoff)
    older = for _ <- 1..5, do: deleted_blob_fixture(@past)

    assert {:ok, 5} = Tide.purge_deleted_blobs(Repo, older_than: @cutoff, batch_size: 2)
    assert {:ok, 0} = Tide.purge_deleted_blobs(Repo, older_than: @cutoff)
    assert_blob(active)
    assert_marked_for_deletion(pending)

    for blob <- older do
      refute Repo.get(Blob, blob.id)
      refute Disk.exists?(blob)
    end
  end

  test "expired staging starts the retention period and active staging stays readable" do
    active = blob_fixture()
    expired = change_blob(blob_fixture(), expires_at: @past)

    assert {:ok, 0} = Tide.purge_deleted_blobs(Repo, retention_seconds: 3600)
    assert_marked_for_deletion(expired)
    assert {:error, :not_found} = Honu.read_blob(expired)
    assert {:ok, _} = Honu.read_blob(active)

    assert {:ok, 1} = Tide.purge_deleted_blobs(Repo)
    refute Repo.get(Blob, expired.id)
    refute Disk.exists?(expired)
    assert_blob(active)
  end

  test "one pass purges expired staging and retries an abandoned purge independently of retention" do
    expired = change_blob(blob_fixture(), expires_at: @past)

    abandoned =
      change_blob(deleted_blob_fixture(@cutoff),
        status: :purging,
        operation_id: Ecto.UUID.generate(),
        expires_at: @past
      )

    assert {:ok, 1} = Tide.purge_deleted_blobs(Repo, older_than: @cutoff)
    refute Repo.get(Blob, abandoned.id)
    refute Disk.exists?(abandoned)
    assert_marked_for_deletion(expired)
    other = change_blob(blob_fixture(), expires_at: @past)
    assert {:ok, 2} = Tide.purge_deleted_blobs(Repo, batch_size: 1)
    refute Disk.exists?(other)
  end

  test "expired disk uploads with missing or unverified files stay reserved" do
    for result <- [:missing, :conflict] do
      upload = change_blob(blob_fixture(), status: :uploading, operation_id: Ecto.UUID.generate())
      assert {:ok, 0} = Tide.purge_deleted_blobs(Repo)
      if result == :missing, do: Disk.delete(upload)
      expired = change_blob(upload, expires_at: @past)
      id = expired.id

      assert {:error, %{failed: 1, first_error: {^id, {:upload_status, ^result}}}} =
               Tide.purge_deleted_blobs(Repo, batch_size: 1)

      saved = Repo.get!(Blob, id)
      assert saved.status == :uploading
      assert saved.operation_id == expired.operation_id
      assert saved.expires_at == expired.expires_at
      assert Disk.exists?(saved) == (result == :conflict)
      Repo.delete!(saved)
    end
  end

  test "an upload status error or missing callback keeps the reservation for review" do
    blob = expired_upload()
    id = blob.id
    fail = fn _, _ -> {:error, :timeout} end

    for {adapter, reason} <- [{PurgeStorage, :timeout}, {HonuTest.StagingStorage, :unsupported}] do
      assert {:error, %{failed: 1, first_error: {^id, {:upload_status, ^reason}}}} =
               with_storage(adapter, [upload_status: fail], fn -> Tide.run(Repo) end)

      assert Repo.get!(Blob, id).operation_id == blob.operation_id
      assert Disk.exists?(blob)
    end
  end

  test "ownership evidence cannot discard an attempt that changed while storage was checked" do
    for changes <- [
          [operation_id: Ecto.UUID.generate()],
          [expires_at: DateTime.add(DateTime.utc_now(), 3600)],
          [status: :staged, operation_id: nil, expires_at: DateTime.add(DateTime.utc_now(), 3600)]
        ] do
      upload = expired_upload()
      operation = upload.operation_id

      inspect_upload = fn blob, ^operation ->
        change_blob(blob, changes)
        :owned
      end

      assert {:ok, 0} =
               with_storage(PurgeStorage, [upload_status: inspect_upload], fn ->
                 Tide.run(Repo)
               end)

      saved = Repo.get!(Blob, upload.id)
      for {field, value} <- changes, do: assert(Map.fetch!(saved, field) == value)
      assert Disk.exists?(upload)
      Repo.delete!(saved)
    end
  end

  test "a missing file is already deleted and its database row can be removed" do
    blob = deleted_blob_fixture(@past)
    :ok = Disk.delete(blob)

    assert {:ok, 1} = Tide.purge_deleted_blobs(Repo)
    refute Repo.get(Blob, blob.id)
  end

  test "a failed deletion releases just that lease and does not block later batches" do
    [blocked, other] =
      Enum.sort_by(
        [deleted_blob_fixture(@past), deleted_blob_fixture(@past)],
        & &1.id
      )

    path = Disk.path_for(blocked.key)
    File.rm!(path)
    File.mkdir!(path)
    id = blocked.id

    assert {:error, %{purged: 1, failed: 1, first_error: {^id, _reason}}} =
             Tide.purge_deleted_blobs(Repo, batch_size: 1)

    released = Repo.get!(Blob, id)
    assert released.deleted_at == @past
    assert released.status == :deleted
    assert is_nil(released.expires_at)
    assert is_nil(released.operation_id)
    refute Repo.get(Blob, other.id)
    refute Disk.exists?(other)

    File.rmdir!(path)
    File.write!(path, "retry")
    assert {:ok, 1} = Tide.purge_deleted_blobs(Repo)
    refute Repo.get(Blob, id)
    refute File.exists?(path)
  end

  test "a concurrent purge claim protects the row and file after the batch read" do
    blob = deleted_blob_fixture(@past)

    assert {:ok, 0} = Tide.purge_deleted_blobs(ClaimingRepo)
    assert Repo.get!(Blob, blob.id).status == :purging
    assert {:ok, 0} = Tide.purge_deleted_blobs(Repo)
    assert Disk.exists?(blob)
  end

  test "overlapping runs count each blob only once" do
    blob = deleted_blob_fixture(@past)

    counts =
      1..2
      |> Task.async_stream(fn _ -> Tide.purge_deleted_blobs(Repo) end)
      |> Enum.map(fn {:ok, {:ok, count}} -> count end)

    assert Enum.sort(counts) == [0, 1]
    refute Repo.get(Blob, blob.id)
    refute Disk.exists?(blob)
  end

  test "invalid cleanup options fail before deleting anything" do
    blob = deleted_blob_fixture(@past)

    for opts <- [
          [batch_size: 0],
          [purge_lease_seconds: 0],
          [storage_opts: [timeout: 0]],
          [older_than: @cutoff, retention_seconds: 1],
          [retention_seconds: -1],
          [older_than: nil],
          [older_than: ~N[2026-01-02 00:00:00]],
          [retention: 60]
        ] do
      assert_raise ArgumentError, fn -> Tide.purge_deleted_blobs(Repo, opts) end
    end

    assert_marked_for_deletion(blob)
  end

  defp expired_upload do
    change_blob(blob_fixture(),
      status: :uploading,
      operation_id: Ecto.UUID.generate(),
      expires_at: @past
    )
  end

  defp change_blob(blob, attrs) do
    blob |> Ecto.Changeset.change(attrs) |> Repo.update!()
  end
end
