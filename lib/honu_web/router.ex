defmodule HonuWeb.Router do
  @moduledoc """
  Serves signed read links while the blob is attached.
  The host application authorizes access before sharing links and handles removal.
  """

  use Plug.Router

  alias HonuWeb.Storage

  plug(:match)
  plug(:dispatch)

  get "/storage/blobs/:signed_blob_id/:filename" do
    case Storage.find_signed(signed_blob_id) do
      {:ok, blob} ->
        conn
        |> put_resp_header("cache-control", "private, no-store")
        |> put_resp_header("location", Storage.config!(:storage).url(conn, blob))
        |> send_resp(302, "")

      :error ->
        send_resp(conn, 404, "Not Found")
    end
  end

  get "/storage/disk/:encoded_key/:filename" do
    with {:ok, blob, disposition} <- Storage.find_disk(encoded_key),
         path = Honu.Storage.Disk.path_for(blob.key),
         {:ok, %{type: :regular, size: size}} when size == blob.byte_size <- File.stat(path) do
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("content-type", blob.content_type)
      |> put_resp_header(
        "content-disposition",
        Storage.Disk.blob_content_disposition(blob, disposition)
      )
      |> send_file(200, path)
    else
      _ -> send_resp(conn, 404, "Not Found")
    end
  end

  match _ do
    send_resp(conn, 404, "Not Found")
  end
end
