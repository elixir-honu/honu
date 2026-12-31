defmodule HonuTest.StagingStorage do
  @moduledoc false
  @behaviour Honu.Storage

  alias Honu.Storage.Disk

  @impl true
  def put(blob, upload, opts) do
    Keyword.fetch!(opts, :put).(blob, upload, opts)
  end

  @impl true
  def read(blob, opts) do
    if owner = opts[:owner], do: send(owner, {:read, blob})
    Disk.read(blob, opts)
  end

  @impl true
  defdelegate exists?(blob, opts), to: Disk

  @impl true
  def delete(_blob, _opts), do: raise("staging must never delete files")
end
