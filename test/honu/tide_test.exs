defmodule Honu.TideTest do
  use HonuTest.DataCase, async: true

  import HonuTest.SchemaFixtures

  alias Honu.Attachments.Blob
  alias Honu.Storage.Disk
  alias Honu.Tide
  alias HonuTest.ClaimingRepo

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

  test "a missing file is already deleted and its database row can be removed" do
    blob = deleted_blob_fixture(@past)
    :ok = Disk.delete(blob)

    assert {:ok, 1} = Tide.purge_deleted_blobs(Repo)
    refute Repo.get(Blob, blob.id)
  end

  test "a failed deletion rolls back just that row and does not block later batches" do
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

    assert Repo.get!(Blob, id).deleted_at == @past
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
          [retention_seconds: -1],
          [older_than: nil],
          [older_than: ~N[2026-01-02 00:00:00]],
          [retention: 60]
        ] do
      assert_raise ArgumentError, fn -> Tide.purge_deleted_blobs(Repo, opts) end
    end

    assert_marked_for_deletion(blob)
  end
end
