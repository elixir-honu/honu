defmodule Honu.Tide.GenServerTest do
  use HonuTest.DataCase

  import HonuTest.SchemaFixtures

  alias Honu.Attachments.Blob
  alias Honu.Storage.Disk

  test "an explicitly supervised server purges on startup and respects the retention period" do
    old = blob_fixture(%{deleted_at: ~N[2020-01-01 00:00:00]})
    recent = blob_fixture(%{deleted_at: NaiveDateTime.utc_now(:second)})

    pid =
      start_supervised!(
        {Honu.Tide.GenServer, repo: Repo, interval: :timer.hours(1), retention_seconds: 3600}
      )

    _ = :sys.get_state(pid)
    refute Repo.get(Blob, old.id)
    refute Disk.exists?(old)
    assert_marked_for_deletion(recent)
  end
end
