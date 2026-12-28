defmodule Honu.Tide.GenServerTest do
  use HonuTest.DataCase

  import HonuTest.SchemaFixtures

  alias Honu.Attachments.Blob
  alias Honu.Storage.Disk

  test "an explicitly supervised server purges on startup and respects the retention period" do
    old = deleted_blob_fixture(~U[2020-01-01 00:00:00.000000Z])
    recent = deleted_blob_fixture(DateTime.utc_now())

    staged =
      blob_fixture()
      |> Ecto.Changeset.change(expires_at: ~U[2020-01-01 00:00:00.000000Z])
      |> Repo.update!()

    pid =
      start_supervised!(
        {Honu.Tide.GenServer, repo: Repo, interval: :timer.hours(1), retention_seconds: 3600}
      )

    _ = :sys.get_state(pid)
    refute Repo.get(Blob, old.id)
    refute Disk.exists?(old)
    assert_marked_for_deletion(recent)
    assert_marked_for_deletion(staged)
  end
end
