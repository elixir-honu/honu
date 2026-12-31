defmodule HonuWeb.Router do
  @moduledoc """
  Serves signed read links while the blob is attached.
  Authorize access before sharing links. For prefixed schemas assign the
  authorized database prefix to `conn.assigns.honu_prefix` before forwarding.
  """

  use Plug.Router

  alias Honu.Storage.Disk
  alias HonuWeb.Storage

  plug(:match)
  plug(:nosniff)
  plug(:dispatch)

  defp nosniff(conn, _), do: put_resp_header(conn, "x-content-type-options", "nosniff")

  get "/storage/blobs/:signed_blob_id/:filename" do
    with {:ok, blob, %{web_adapter: web} = service, response} when not is_nil(web) <-
           Storage.find(conn, :blobs, signed_blob_id),
         opts = Keyword.put(service.opts, :disposition, response.disposition),
         url when is_binary(url) <- web.url(conn, blob, opts) do
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("location", url)
      |> send_resp(302, "")
    else
      _ -> send_resp(conn, 404, "Not Found")
    end
  end

  get "/storage/disk/:encoded_key/:filename" do
    with {:ok, blob, %{adapter: Disk, opts: opts}, response} <-
           Storage.find(conn, :disk, encoded_key),
         path = Disk.path_for(blob.key, opts),
         {:ok, %{type: :regular, size: size}} when size == blob.byte_size <- File.stat(path),
         {:ok, bytes} <- Disk.read(blob, opts) do
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("content-type", response.type)
      |> put_resp_header("content-disposition", response.header)
      |> send_resp(200, bytes)
    else
      _ -> send_resp(conn, 404, "Not Found")
    end
  end

  match _ do
    send_resp(conn, 404, "Not Found")
  end
end
