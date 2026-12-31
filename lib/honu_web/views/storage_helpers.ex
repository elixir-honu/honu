defmodule HonuWeb.StorageHelpers do
  alias Honu.Attachments.Blob

  @doc "Creates a permanent bearer link. Authorize the viewer before sharing it."
  def blob_url(conn, %Blob{} = blob, disposition \\ "inline") do
    HonuWeb.Storage.signed_url(conn, :blobs, blob, disposition)
  end
end
