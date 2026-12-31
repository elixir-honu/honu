defmodule HonuTest.StorageConfig do
  @moduledoc false

  # Only for synchronous cases. Inject faults into the same default location.
  def configure_storage(adapter, opts) do
    previous = Application.fetch_env!(:honu, Honu.Storage)
    config = previous |> Keyword.merge(opts) |> Keyword.put(:storage, adapter)
    restore = fn -> Application.put_env(:honu, Honu.Storage, previous) end
    ExUnit.Callbacks.on_exit(restore)
    Application.put_env(:honu, Honu.Storage, config)
    restore
  end

  def with_storage(adapter, opts, fun) do
    restore = configure_storage(adapter, opts)

    try do
      fun.()
    after
      restore.()
    end
  end
end
