defmodule HonuTest.PurgeStorage do
  @moduledoc false

  alias Honu.Storage.Disk

  @behaviour Honu.Storage

  @impl true
  defdelegate put(blob, upload, opts), to: Disk
  @impl true
  defdelegate read(blob, opts), to: Disk
  @impl true
  defdelegate exists?(blob, opts), to: Disk

  @impl true
  def delete(blob, opts) do
    Keyword.fetch!(opts, :delete).(blob)
  end

  @impl true
  def upload_status(blob, operation, opts) do
    Keyword.fetch!(opts, :upload_status).(blob, operation)
  end
end
