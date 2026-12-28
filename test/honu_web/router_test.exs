defmodule HonuWeb.RouterTest do
  use HonuTest.DataCase, async: true

  import HonuTest.SchemaFixtures

  alias Honu.Attachments.Blob
  alias Honu.Storage.Disk
  alias HonuWeb.Router
  alias HonuWeb.StorageHelpers

  test "a permanent blob link serves the uploaded file and deletion removes it from disk" do
    user = user_fixture(%{"avatar" => %{"file" => "test/support/images/elixir.png"}})
    blob = user.avatar.blob
    url = StorageHelpers.blob_url(Plug.Test.conn(:get, "/"), blob)

    redirect = request(:get, url)
    assert redirect.status == 302
    [location] = Plug.Conn.get_resp_header(redirect, "location")

    download = request(:get, location)
    assert download.status == 200
    assert download.resp_body == File.read!("test/support/images/elixir.png")
    assert Plug.Conn.get_resp_header(download, "content-type") == ["image/png"]

    assert request(:delete, url).status == 204
    refute Repo.get(Blob, blob.id)
    refute Disk.exists?(blob)
  end

  test "a signed URL cannot serve an incomplete disk file" do
    blob = blob_fixture()
    url = StorageHelpers.blob_url(Plug.Test.conn(:get, "/"), blob)
    [location] = Plug.Conn.get_resp_header(request(:get, url), "location")

    File.write!(Disk.path_for(blob.key), "partial")
    response = request(:get, location)
    assert response.status == 404
    refute response.resp_body =~ "partial"
  end

  defp request(method, url) do
    "/honu/" <> path = URI.parse(url).path
    Plug.Test.conn(method, "/" <> path) |> Router.call(Router.init([]))
  end
end
