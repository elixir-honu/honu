defmodule Honu.NamedServicesTest do
  use HonuTest.DataCase, async: false
  use Oban.Testing, repo: HonuTest.Repo

  import Ecto.Changeset
  import Honu.Changeset

  alias Honu.Attachments.Blob
  alias Honu.Storage.Disk
  alias Honu.Storage.S3
  alias Honu.Tide
  alias HonuTest.S3Client
  alias HonuWeb.StorageHelpers

  @moduletag :tmp_dir
  @image "test/support/images/elixir.png"
  @past ~U[2020-01-01 00:00:00.000000Z]

  defmodule User do
    use Ecto.Schema
    use Honu.Schema

    schema "users" do
      field :username, :string
      has_one_attached :avatar, HonuTest.UserAttachment, service: :avatars
      has_many_attached :documents, HonuTest.UserAttachment, service: &__MODULE__.documents/1
      timestamps(type: :utc_datetime_usec)
    end

    def documents(user) do
      send(self(), {:selector, user.username})
      if user.username == "valid", do: :local, else: :unknown
    end
  end

  defmodule Book do
    use Ecto.Schema
    use Honu.Schema

    schema "books" do
      field :title, :string
      has_one_attached :cover, HonuTest.BookAttachment, service: :local
      has_many_attached :pages, HonuTest.BookAttachment, service: :books
      timestamps(type: :utc_datetime_usec)
    end
  end

  setup %{tmp_dir: root} do
    old = Application.fetch_env!(:honu, Honu.Storage)
    on_exit(fn -> Application.put_env(:honu, Honu.Storage, old) end)
    a = :ets.new(:avatars, [:public])
    b = :ets.new(:books, [:public])

    services = [
      avatars: [adapter: S3, s3_bucket: "photos", s3_client: client(a, "a.test", nil)],
      local: [adapter: Disk, root_dir: root, prefix: "extra"],
      books: [
        adapter: S3,
        s3_bucket: "library",
        s3_client: client(b, "b.test", "+/="),
        s3_root_dir: "book pages",
        prefix: "été#%"
      ]
    ]

    configure(services)
    %{services: services, a: a, b: b}
  end

  defp configure(services, default \\ :local) do
    Application.put_env(:honu, Honu.Storage,
      repo: Repo,
      default_service: default,
      services: services
    )
  end

  defp client(objects, host, token) do
    client = S3Client.client(owner: self(), objects: objects)
    %{client | endpoint: host, session_token: token}
  end

  test "a validated batch resolves every destination before making the first reservation" do
    assert User.__honu__(:service, :avatar) == :avatars
    assert is_function(User.__honu__(:service, :documents), 1)
    assert User.__honu__(:attachment, :documents).cardinality == :many

    changeset = user("invalid")
    refute changeset.valid?
    assert {"storage service unavailable", opts} = changeset.errors[:documents]
    assert opts[:reason] == :unknown_service
    assert_received {:selector, "invalid"}
    refute_received {:selector, _}
    refute_received {:s3_request, _, _, _}
    refute Repo.exists?(Blob)

    for key <- ["service", "service_name"] do
      params = %{
        "avatar" => %{"file" => %Plug.Upload{filename: "x", path: @image}, key => "books"}
      }

      refute cast_attachment(cast(%User{}, params, []), :avatar).valid?
    end
  end

  test "two providers and Disk retain their identity through reload, links and one Tide pass",
       %{services: services, a: a, b: b} do
    user =
      user("valid")
      |> Repo.insert!()
      |> Repo.reload!()
      |> Repo.preload(avatar: :blob, documents: :blob)

    assert_received {:selector, "valid"}
    refute_received {:selector, _}

    book =
      change(%Book{}, title: "title")
      |> put_attachment(:cover, %{file: @image, page_number: 1})
      |> put_attachment(:pages, [%{file: @image, page_number: 2}])
      |> Honu.upload(service: :avatars)
      |> Repo.insert!()
      |> Repo.reload!()
      |> Repo.preload(cover: :blob, pages: :blob)

    avatar = user.avatar.blob
    page = hd(book.pages).blob
    assert avatar.service_name == "avatars"
    assert page.service_name == "books"
    assert book.cover.blob.service_name == "local"
    assert Enum.all?(user.documents, &(&1.blob.service_name == "local"))

    configure(services, :books)

    for blob <- [avatar, page, book.cover.blob | Enum.map(user.documents, & &1.blob)] do
      assert Honu.read_blob(%{blob | service_name: "bogus"}) == File.read(@image)
    end

    [{a_path, _, _}] = :ets.tab2list(a)
    [{b_path, _, _}] = :ets.tab2list(b)
    assert a_path == "/photos/#{avatar.key}"
    assert b_path == "/library/book%20pages/%C3%A9t%C3%A9%23%25/#{page.key}"

    for {blob, host, path, token} <- [
          {avatar, "a.test", a_path, nil},
          {page, "b.test", b_path, "+/="}
        ] do
      assert_received {:s3_request, :put, ^path, _}
      assert_received {:s3_request, :get, ^path, _}
      uri = redirect(blob, "attachment")
      assert uri.host == host
      assert uri.path == path
      params = URI.decode_query(uri.query, %{}, :rfc3986)
      assert params["X-Amz-Security-Token"] == token
      assert params["X-Amz-Expires"] == "300"
      assert params["response-content-disposition"] =~ "attachment;"
      assert params["response-content-type"] == "image/png"
      assert params["X-Amz-Signature"]
      assert request(HonuWeb.Storage.Disk.url(conn(), blob)).status == 404
    end

    assert request(redirect(book.cover.blob)).resp_body == File.read!(@image)
    :ets.insert(a, {b_path, "unrelated", []})
    :ets.insert(b, {a_path, "unrelated", []})
    decoy = Disk.path_for(book.cover.blob.key, root_dir: services[:local][:root_dir])
    File.mkdir_p!(Path.dirname(decoy))
    File.write!(decoy, "unrelated")

    {:ok, staged} = Honu.upload_blob(@image)
    assert staged.service_name == "books"
    Repo.update!(change(staged, expires_at: @past))
    assert {:ok, _} = Honu.detach(user.avatar)
    Repo.delete!(user)
    Repo.delete!(book)

    assert {:ok, 6} = Tide.run(Repo, batch_size: 1)
    assert_received {:s3_request, :delete, ^a_path, _}
    assert_received {:s3_request, :delete, ^b_path, _}
    assert [{^b_path, "unrelated", []}] = :ets.tab2list(a)
    assert [{^a_path, "unrelated", []}] = :ets.tab2list(b)
    assert File.read!(decoy) == "unrelated"
    refute Disk.exists?(book.cover.blob, services[:local])
    refute Repo.exists?(Blob)
  end

  test "S3 signs a forced binary download for active content and ignores route query parameters" do
    user = user("valid") |> Repo.insert!()

    blob =
      Repo.update!(
        change(user.avatar.blob, content_type: "image/svg+xml", filename: "été \".svg")
      )

    url = StorageHelpers.blob_url(conn(), blob, "inline")
    response = request(url <> "?disposition=inline&content_type=image/svg+xml")
    [location] = Plug.Conn.get_resp_header(response, "location")
    params = URI.parse(location).query |> URI.decode_query(%{}, :rfc3986)
    assert params["response-content-type"] == "application/octet-stream"
    assert params["response-content-disposition"] =~ "attachment;"
    assert params["response-content-disposition"] =~ "filename*=UTF-8''%C3%A9t%C3%A9%20%22.svg"
    assert params["X-Amz-Signature"]
  end

  test "a staged blob keeps its service across a field change and a missing service is retryable",
       %{services: services, a: a} do
    {:ok, blob} = Honu.upload_blob(@image, service: :avatars)

    user =
      change(%User{}, username: "invalid")
      |> put_attachment(:documents, [blob])
      |> Honu.upload()
      |> Repo.insert!()

    refute_received {:selector, _}
    attached = hd(user.documents)
    assert attached.blob.service_name == "avatars"
    assert {:ok, healthy} = Honu.upload_blob(@image, service: :books)
    Repo.update!(change(healthy, expires_at: @past))
    configure(Keyword.delete(services, :avatars), :books)

    assert {:error, [{:unknown_service, "avatars"}]} = Honu.Storage.validate_services(Repo)
    assert {:error, {:unknown_service, "avatars"}} = Honu.read_blob(blob)
    assert request(StorageHelpers.blob_url(conn(), blob)).status == 404
    id = blob.id
    assert {:error, {:purge_pending, ^id, {:unknown_service, "avatars"}}} = Honu.purge(attached)
    assert Repo.get!(Blob, id).status == :deleted

    assert {:error, %{failed: 1, purged: 1, first_error: {^id, {:unknown_service, "avatars"}}}} =
             Tide.run(Repo, batch_size: 1)

    assert :ets.info(a, :size) == 1
    refute Repo.get(Blob, healthy.id)
    configure(services)
    assert :ok = Honu.Storage.validate_services(Repo)
    assert :ok = Honu.purge_blob(%{blob | service_name: "local"})
    assert :ets.info(a, :size) == 0
    refute Repo.get(Blob, id)
  end

  test "a lost response is checked at its original service, even after removing and restoring it",
       %{services: services, b: b} do
    failed =
      S3Client.client(
        owner: self(),
        objects: b,
        intercept: fn :put, perform ->
          perform.()
          raise "private HTTP error"
        end
      )

    configure(put_in(services, [:books, :s3_client], %{failed | endpoint: "b.test"}))

    for timeout <- [:infinity, 1000] do
      assert {:error, {:storage, :put, :failed}} =
               Honu.upload_blob(@image, service: :books, storage_opts: [timeout: timeout])
    end

    for blob <- Repo.all(Blob) do
      assert blob.status == :uploading and blob.service_name == "books"
      Repo.update!(change(blob, expires_at: @past))
    end

    configure(Keyword.delete(services, :books))

    assert {:error, %{failed: 2, first_error: {_, {:upload_status, {:unknown_service, "books"}}}}} =
             Tide.run(Repo)

    refute_received {:s3_request, :head, _, _}
    configure(services)
    assert :ok = perform_job(Tide.Oban, %{batch_size: 1})
    assert :ets.info(b, :size) == 0

    for _ <- 1..2 do
      assert_received {:s3_request, :put, path, _}
      assert_received {:s3_request, :head, ^path, _}
      assert_received {:s3_request, :delete, ^path, _}
    end
  end

  test "the supervised worker recovers expired leases across services" do
    for name <- [:avatars, :local, :books] do
      {:ok, blob} = Honu.upload_blob(@image, service: name)

      Repo.update!(
        change(blob,
          status: :purging,
          operation_id: Ecto.UUID.generate(),
          deleted_at: @past,
          expires_at: @past
        )
      )
    end

    pid = start_supervised!({Tide.GenServer, repo: Repo, batch_size: 1})
    :sys.get_state(pid)
    refute Repo.exists?(Blob)
  end

  test "per-call fallback applies only to undeclared destinations" do
    user =
      change(%HonuTest.User{}, username: "test")
      |> put_attachment(:avatar, @image)
      |> Honu.upload(service: :books)
      |> Repo.insert!()

    assert user.avatar.blob.service_name == "books"
  end

  test "legacy destination overrides cannot orphan a file or redirect cleanup", %{
    services: services
  } do
    for option <- [:prefix, :root_dir, :s3_bucket, :s3_client] do
      assert_raise ArgumentError, ~r/named service/, fn ->
        Honu.upload_blob(@image, storage_opts: [{option, "extra"}])
      end
    end

    assert_raise ArgumentError, fn -> Honu.upload_blob(@image, storage: S3) end
    refute Repo.exists?(Blob)
    {:ok, blob} = Honu.upload_blob(@image)
    assert Disk.exists?(blob, services[:local])
    assert_raise ArgumentError, fn -> Honu.purge_blob(blob, storage_opts: [prefix: "other"]) end
    assert :ok = Honu.purge_blob(blob)
    refute Disk.exists?(blob, services[:local])
  end

  test "invalid or ambiguous configuration fails before reserving", %{services: services} do
    for entry <- [
          [adapter: String],
          [adapter: Disk],
          [adapter: S3],
          [adapter: Disk, root_dir: "/", web_adapter: String]
        ] do
      configure([bad: entry], :bad)
      assert {:error, {:invalid_service, "bad"}} = Honu.upload_blob(@image)
    end

    configure(services, :missing)
    assert_raise ArgumentError, ~r/default_service/, fn -> Honu.upload_blob(@image) end
    configure(services ++ services)
    assert_raise ArgumentError, ~r/duplicate/, fn -> Honu.upload_blob(@image) end

    Application.put_env(:honu, Honu.Storage,
      services: services,
      default_service: :local,
      storage: Disk
    )

    assert_raise ArgumentError, ~r/flat/, fn -> Honu.upload_blob(@image) end
    refute Repo.exists?(Blob)
  end

  defp user(name) do
    change(%User{}, username: name)
    |> put_attachment(:avatar, @image)
    |> put_attachment(:documents, [@image, @image])
    |> Honu.upload(service: :books)
  end

  defp redirect(blob, mode \\ "inline") do
    response = request(StorageHelpers.blob_url(conn(), blob, mode))
    assert response.status == 302
    [location] = Plug.Conn.get_resp_header(response, "location")
    URI.parse(location)
  end

  defp conn, do: Plug.Test.conn(:get, "/")
  defp request(url) when is_binary(url), do: request(URI.parse(url))

  defp request(%URI{path: "/honu/" <> path, query: query}) do
    target = if query, do: "/" <> path <> "?" <> query, else: "/" <> path
    Plug.Test.conn(:get, target) |> HonuWeb.Router.call([])
  end
end
