defmodule HonuWeb.Storage.Disk do
  @behaviour HonuWeb.Storage

  @impl true
  def url(conn, blob, opts \\ []) do
    HonuWeb.Storage.signed_url(conn, :disk, blob, Keyword.get(opts, :disposition, "inline"))
  end
end
