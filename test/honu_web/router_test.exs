defmodule HonuWeb.RouterTest do
  use HonuTest.DataCase, async: false

  import HonuTest.SchemaFixtures

  alias Honu.Attachments.Blob
  alias Honu.Storage.Disk
  alias HonuWeb.Router
  alias HonuWeb.Storage
  alias HonuWeb.StorageHelpers

  test "a read link serves the uploaded file and cannot delete it" do
    user = user_fixture(%{"avatar" => %{"file" => "test/support/images/elixir.png"}})
    blob = user.avatar.blob
    url = StorageHelpers.blob_url(Plug.Test.conn(:get, "/"), blob)

    redirect = request(:get, url)
    assert redirect.status == 302
    assert Plug.Conn.get_resp_header(redirect, "cache-control") == ["private, no-store"]
    [location] = Plug.Conn.get_resp_header(redirect, "location")

    download = request(:get, location)
    assert download.status == 200
    assert Plug.Conn.get_resp_header(download, "cache-control") == ["private, no-store"]
    assert download.resp_body == File.read!("test/support/images/elixir.png")
    assert Plug.Conn.get_resp_header(download, "content-type") == ["image/png"]

    assert request(:delete, url).status == 404
    assert request(:delete, location).status == 404
    assert Repo.get!(Blob, blob.id).status == :attached
    assert Repo.get!(HonuTest.UserAttachment, user.avatar.id).blob_id == blob.id
    assert Disk.exists?(blob)
  end

  test "a signed URL cannot serve an incomplete disk file" do
    blob = user_with_attachments_fixture().avatar.blob
    {_, location} = read_urls(blob)

    File.write!(Disk.path_for(blob.key), "partial")
    response = request(:get, location)
    assert response.status == 404
    refute response.resp_body =~ "partial"
  end

  test "the same links work after rollback and stop working after detach" do
    avatar = user_with_attachments_fixture().avatar
    {url, location} = read_urls(avatar.blob)

    assert {:error, :undo} =
             Repo.transact(fn ->
               assert {:ok, _} = Honu.detach(avatar)
               assert_unavailable(url)
               assert_unavailable(location)
               {:error, :undo}
             end)

    assert request(:get, url).status == 302
    assert request(:get, location).status == 200
    assert {:ok, _} = Honu.detach(avatar)
    assert_marked_for_deletion(avatar.blob)
    assert_unavailable(url)
    assert_unavailable(location)
  end

  test "replacing an avatar invalidates the old URLs and serves the replacement" do
    user = user_with_attachments_fixture()
    {url, location} = read_urls(user.avatar.blob)
    replacement = blob_fixture()

    updated =
      user
      |> Ecto.Changeset.change()
      |> Honu.Changeset.put_attachment(:avatar, replacement)
      |> Repo.update!()

    assert updated.avatar.blob_id == replacement.id
    assert_unavailable(url)
    assert_unavailable(location)
    {_, new_location} = read_urls(updated.avatar.blob)
    assert request(:get, new_location).status == 200
  end

  test "parent deletion invalidates both URLs while the file remains on disk" do
    user = user_with_attachments_fixture()
    blob = user.avatar.blob
    {url, location} = read_urls(blob)
    assert request(:get, location).status == 200

    parent = Repo.get!(HonuTest.User, user.id)
    refute Ecto.assoc_loaded?(parent.avatar)
    Repo.delete!(parent)

    assert_marked_for_deletion(blob)
    for document <- user.documents, do: assert_marked_for_deletion(document.blob)
    assert_unavailable(url)
    assert_unavailable(location)
  end

  test "only an attached blob can be served, even with valid signatures and a complete file" do
    staged = blob_fixture()
    conn = Plug.Test.conn(:get, "/")
    url = StorageHelpers.blob_url(conn, staged)
    location = HonuWeb.Storage.Disk.url(conn, staged)
    assert {:ok, _} = Honu.read_blob(staged)

    for changes <- [
          [status: :staged],
          [status: :uploading, operation_id: Ecto.UUID.generate()],
          [status: :purging, deleted_at: DateTime.utc_now(), operation_id: Ecto.UUID.generate()]
        ] do
      Repo.update!(Ecto.Changeset.change(staged, changes))
      assert Disk.exists?(staged)
      assert_unavailable(url)
      assert_unavailable(location)
    end

    Repo.delete!(staged)
    assert_unavailable(url)
    assert_unavailable(location)
  end

  test "invalid, expired and wrong-route signatures return 404" do
    blob = user_with_attachments_fixture().avatar.blob
    {url, location} = read_urls(blob)

    for link <- [url, location] do
      assert_unavailable(String.replace(link, ~r{--[^/]+/}, "--invalid/"))
      assert_unavailable(String.replace(link, ~r{/(blobs|disk)/[^/]+/}, "/\\1/invalid!/"))
    end

    assert_unavailable(String.replace(url, "/blobs/", "/disk/"))
    assert_unavailable(String.replace(location, "/disk/", "/blobs/"))

    data =
      Storage.generate_data(
        %{key: blob.key, disposition: Storage.content_disposition_with(blob.filename)},
        signed_at: 0
      )

    assert_unavailable("/honu/storage/disk/#{data}--#{Storage.generate_digest(data)}/elixir.png")
  end

  test "every stored algorithm is verified even when the default changes" do
    old = Application.fetch_env!(:honu, Honu.Storage)
    on_exit(fn -> Application.put_env(:honu, Honu.Storage, old) end)

    for algorithm <- [:md5, :sha256, :sha512] do
      {:ok, blob} =
        Honu.upload_blob("test/support/images/elixir.png", checksum_algorithm: algorithm)

      avatar = user_fixture(%{"avatar" => blob}).avatar
      {_, url} = read_urls(avatar.blob)
      default = if algorithm == :md5, do: :sha256, else: :md5
      Application.put_env(:honu, Honu.Storage, Keyword.put(old, :checksum_algorithm, default))
      path = Disk.path_for(blob.key)
      original = File.read!(path)
      assert request(:get, url).resp_body == original
      File.write!(path, :binary.copy("X", blob.byte_size))
      assert_unavailable(url)
      File.write!(path, original)
      Repo.update!(Ecto.Changeset.change(avatar.blob, checksum: "broken"))
      assert_unavailable(url)
      File.rm!(path)
      assert_unavailable(url)
    end
  end

  test "only approved images are inline and the query string cannot change the signed policy" do
    for {type, requested, expected} <- [
          {"image/png", "inline", "inline"},
          {"image/jpeg", "attachment", "attachment"},
          {"text/html", "inline", "attachment"},
          {"image/svg+xml", "inline", "attachment"},
          {nil, "inline", "attachment"}
        ] do
      blob = user_with_attachments_fixture().avatar.blob
      blob = Repo.update!(Ecto.Changeset.change(blob, content_type: type))
      url = StorageHelpers.blob_url(Plug.Test.conn(:get, "/"), blob, requested)
      redirect = request(:get, url <> "?disposition=inline")
      assert Plug.Conn.get_resp_header(redirect, "x-content-type-options") == ["nosniff"]
      [location] = Plug.Conn.get_resp_header(redirect, "location")
      download = request(:get, location <> "?disposition=inline&content_type=text/html")
      assert download.status == 200
      assert Plug.Conn.get_resp_header(download, "x-content-type-options") == ["nosniff"]
      [header] = Plug.Conn.get_resp_header(download, "content-disposition")
      assert String.starts_with?(header, expected <> ";")
      mime = if type in ["image/png", "image/jpeg"], do: type, else: "application/octet-stream"
      assert Plug.Conn.get_resp_header(download, "content-type") == [mime]
    end
  end

  test "custom namespace, an optional stricter allowlist and safe UTF-8 filenames" do
    old = Application.fetch_env!(:honu, Storage)
    on_exit(fn -> Application.put_env(:honu, Storage, old) end)

    Application.put_env(
      :honu,
      Storage,
      Keyword.merge(old, namespace: "private/files", inline_content_types: [])
    )

    blob = user_with_attachments_fixture().avatar.blob
    blob = Repo.update!(Ecto.Changeset.change(blob, filename: "Olá /\\a\"#?\r\n.png"))
    {url, location} = read_urls(blob)

    for link <- [url, location] do
      assert URI.parse(link).path =~ "/private/files/storage/"
      assert String.ends_with?(link, "/Ol%C3%A1%20a%22%23%3F.png")
    end

    response = request(:get, location)

    assert Plug.Conn.get_resp_header(response, "content-disposition") ==
             [
               "attachment; filename=\"Ol_ a\\\"#?.png\"; filename*=UTF-8''Ol%C3%A1%20a%22%23%3F.png"
             ]
  end

  test "legacy signed keys resolve only in the default scope" do
    blob = user_with_attachments_fixture().avatar.blob
    data = Storage.generate_data(blob.key, Storage.permanent_opts())
    url = "/honu/storage/blobs/#{data}--#{Storage.generate_digest(data)}/photo.png"
    assert request(:get, url).status == 302
    assert request(:get, url, "untrusted").status == 404

    data =
      Storage.generate_data(%{
        key: blob.key,
        disposition: Storage.content_disposition_with(blob.filename)
      })

    disk = "/honu/storage/disk/#{data}--#{Storage.generate_digest(data)}/photo.png"
    assert request(:get, disk).status == 200
    assert request(:get, disk, "untrusted").status == 404
  end

  defp read_urls(blob) do
    url = StorageHelpers.blob_url(Plug.Test.conn(:get, "/"), blob)
    redirect = request(:get, url)
    assert redirect.status == 302
    [location] = Plug.Conn.get_resp_header(redirect, "location")
    {url, location}
  end

  defp assert_unavailable(url) do
    response = request(:get, url)
    assert response.status == 404
    assert response.resp_body == "Not Found"
    assert Plug.Conn.get_resp_header(response, "location") == []
  end

  defp request(method, url, prefix \\ nil) do
    path =
      URI.parse(url)
      |> URI.to_string()
      |> String.split("/#{Storage.namespace()}/", parts: 2)
      |> List.last()

    Plug.Test.conn(method, "/" <> path)
    |> Plug.Conn.assign(:honu_prefix, prefix)
    |> Router.call(Router.init([]))
  end
end
