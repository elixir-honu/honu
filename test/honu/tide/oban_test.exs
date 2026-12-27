defmodule Honu.Tide.ObanTest do
  use HonuTest.DataCase, async: true
  use Oban.Testing, repo: HonuTest.Repo

  import HonuTest.SchemaFixtures

  alias Honu.Attachments.Blob
  alias Honu.Storage.Disk
  alias Honu.Tide

  test "one job purges all eligible batches and respects retention" do
    old = for _ <- 1..3, do: blob_fixture(%{deleted_at: ~N[2020-01-01 00:00:00]})
    recent = blob_fixture(%{deleted_at: NaiveDateTime.utc_now(:second)})

    assert :ok = perform_job(Tide.Oban, %{batch_size: 1, retention_seconds: 3600})
    assert_marked_for_deletion(recent)

    for blob <- old do
      refute Repo.get(Blob, blob.id)
      refute Disk.exists?(blob)
    end
  end

  test "storage failures are returned for Oban to retry" do
    blob = blob_fixture(%{deleted_at: ~N[2020-01-01 00:00:00]})
    path = Disk.path_for(blob.key)
    File.rm!(path)
    File.mkdir!(path)

    assert {:error, %{failed: 1}} = perform_job(Tide.Oban, %{})
    assert Repo.get!(Blob, blob.id).deleted_at

    File.rmdir!(path)
    assert :ok = perform_job(Tide.Oban, %{})
    refute Repo.get(Blob, blob.id)
  end
end
