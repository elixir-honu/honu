defmodule HonuTest.DataCase do
  @moduledoc """
  This module defines the setup for tests requiring
  access to the application's data layer.
  """

  use ExUnit.CaseTemplate

  alias Honu.Attachments.Blob
  alias Honu.Storage.Disk
  alias HonuTest.Repo

  using do
    quote do
      alias HonuTest.Repo

      import HonuTest.DataCase
    end
  end

  setup tags do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: not tags[:async])
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  def assert_blob(blob) do
    stored = Repo.get!(Blob, blob.id)
    assert stored.key == blob.key
    assert is_nil(stored.deleted_at)
    assert Disk.exists?(stored)
  end

  def assert_marked_for_deletion(blob) do
    stored = Repo.get!(Blob, blob.id)
    assert stored.status == :deleted
    assert %DateTime{} = stored.deleted_at
    assert Disk.exists?(blob)
  end
end
