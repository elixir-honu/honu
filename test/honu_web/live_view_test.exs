defmodule HonuWeb.LiveViewTest do
  use HonuTest.DataCase, async: false
  import HonuTest.StorageConfig

  import HonuTest.SchemaFixtures
  import Phoenix.LiveViewTest

  alias Honu.Attachments.Blob
  alias Honu.Storage.Disk
  alias HonuTest.StagingStorage
  alias HonuTest.User
  alias HonuTest.UserLive

  @endpoint HonuTest.Endpoint

  setup_all do
    start_supervised!({Phoenix.PubSub, name: HonuTest.PubSub})
    start_supervised!(@endpoint)
    :ok
  end

  test "saves one avatar and multiple documents through the usual attachment changeset" do
    view = user_form()
    upload_avatar(view)
    upload_documents(view)

    assert submit(view, "pat") =~ "Saved"
    refute render(view) =~ "avatar.jpg"
    refute render(view) =~ "first.txt"

    user = Repo.get_by!(User, username: "pat") |> Repo.preload(avatar: :blob, documents: :blob)
    avatar = user.avatar.blob
    assert Honu.attached?(avatar)
    assert avatar.filename == "avatar.jpg"
    assert avatar.content_type == "image/png"
    assert avatar.byte_size == byte_size(image())
    assert Honu.read_blob(avatar) == {:ok, image()}
    assert Enum.sort(Enum.map(user.documents, & &1.blob.filename)) == ["first.txt", "second.txt"]
    assert Enum.all?(user.documents, &Honu.attached?/1)
  end

  test "a progress callback can stage a completed entry before the form is submitted" do
    view = user_form()

    input =
      file_input(view, "#user", :draft, [
        %{name: "note.txt", content: "drafts", type: "text/plain"}
      ])

    render_upload(input, "note.txt", 50)
    refute Repo.exists?(Blob)

    html = render_upload(input, "note.txt", 50)

    assert %Blob{status: :staged, filename: "note.txt", content_type: "text/plain"} =
             blob = Repo.one!(Blob)

    assert html =~ blob.id
    assert Honu.read_blob(blob) == {:ok, "drafts"}
    refute Repo.exists?(User)
  end

  test "a failed save leaves the file available for the next submission" do
    view = user_form()
    upload_avatar(view)
    assert submit(view, "") =~ "Invalid form"
    assert render(view) =~ "avatar.jpg"
    refute Repo.exists?(Blob)

    assert submit(view, "pat") =~ "Saved"
    user = Repo.get_by!(User, username: "pat") |> Repo.preload(avatar: :blob)
    assert Honu.read_blob(user.avatar.blob) == {:ok, image()}
    assert Repo.aggregate(Blob, :count) == 1
  end

  test "a failed transfer keeps the whole selection available for retry" do
    owner = self()

    put = fn blob, file, opts ->
      send(owner, {:put, file.filename})

      if file.filename == "second.txt" do
        {:error, :timeout}
      else
        Disk.put(blob, file, opts)
      end
    end

    view = user_form()
    restore = configure_storage(StagingStorage, put: put)
    upload_avatar(view)
    upload_documents(view)

    assert submit(view, "pat") =~ "Invalid form"
    assert_receive {:put, first}
    assert_receive {:put, second}
    assert_receive {:put, third}
    assert [first, second, third] == ["avatar.jpg", "first.txt", "second.txt"]
    refute Repo.exists?(User)
    assert Enum.sort(Enum.map(Repo.all(Blob), & &1.status)) == [:staged, :staged, :uploading]

    restore.()
    assert submit(view, "pat") =~ "Saved"
    user = Repo.get_by!(User, username: "pat") |> Repo.preload(avatar: :blob, documents: :blob)
    assert Honu.attached?(user.avatar)
    assert length(user.documents) == 2
    assert Enum.all?(user.documents, &Honu.attached?/1)
  end

  test "an empty file input leaves existing attachments alone" do
    user = user_with_attachments_fixture()
    view = user_form(%{"user_id" => user.id})

    assert render_submit(view, "save", %{
             "user" => %{"username" => "pat", "avatar" => nil, "documents" => []}
           }) =~ "Saved"

    updated = Repo.get!(User, user.id) |> Repo.preload([:avatar, :documents])
    assert updated.username == "pat"
    assert updated.avatar.id == user.avatar.id

    assert Enum.sort(Enum.map(updated.documents, & &1.id)) ==
             Enum.sort(Enum.map(user.documents, & &1.id))
  end

  test "a complete WebP passes strict detection through LiveView and the changeset" do
    view = user_form()
    bytes = File.read!("test/support/images/elixir.webp")
    file = %{name: "avatar.webp", content: bytes, type: "image/webp"}
    view |> file_input("#user", :avatar, [file]) |> render_upload(file.name)
    assert submit(view, "pat") =~ "Saved"
    blob = Repo.one!(Blob)
    assert blob.content_type == "image/webp"
    assert Honu.read_blob(blob) == {:ok, bytes}
  end

  test "a recognized filename and declared type cannot bypass detection" do
    view = user_form()
    upload_avatar(view, "not an image")
    assert submit(view, "pat") =~ "Invalid form"
    refute Repo.exists?(User)
    refute Repo.exists?(Blob)
  end

  test "cancelling an avatar still saves a single file as a collection" do
    view = user_form()
    upload_avatar(view)
    view |> element("button", "Cancel") |> render_click()

    file = %{name: "note.txt", type: "text/plain", content: "note"}
    view |> file_input("#user", :documents, [file]) |> render_upload(file.name)
    assert submit(view, "pat") =~ "Saved"

    user = Repo.get_by!(User, username: "pat") |> Repo.preload([:avatar, documents: :blob])
    assert is_nil(user.avatar)
    assert [document] = user.documents
    assert Honu.read_blob(document.blob) == {:ok, "note"}
    assert Repo.aggregate(Blob, :count) == 1
  end

  test "a replacement marks the old avatar for cleanup" do
    user = user_with_attachments_fixture()
    view = user_form(%{"user_id" => user.id})
    upload_avatar(view)
    assert submit(view, "pat") =~ "Saved"

    updated = Repo.get!(User, user.id) |> Repo.preload(avatar: :blob)
    refute updated.avatar.id == user.avatar.id
    assert Honu.attached?(updated.avatar)
    assert_marked_for_deletion(user.avatar.blob)
  end

  test "a selection rejected by LiveView never reaches the save function" do
    view = user_form()

    upload =
      file_input(view, "#user", :avatar, [
        %{name: "note.txt", type: "text/plain", content: "note"}
      ])

    assert {:error, _} = render_upload(upload, "note.txt")
    assert submit(view, "pat") =~ "avatar invalid"
    refute Repo.exists?(User)
  end

  test "a single attachment cannot silently discard a second file" do
    view = user_form(%{"max_avatars" => 2})
    files = for name <- ["a.png", "b.png"], do: %{name: name, content: image(), type: "image/png"}
    input = file_input(view, "#user", :avatar, files)
    render_upload(input, "a.png")
    render_upload(input, "b.png")
    assert submit(view, "pat") =~ "avatar too_many_files"
    refute Repo.exists?(Blob)
    refute Repo.exists?(User)
  end

  test "an external uploader cannot supply a local path" do
    view = user_form(%{"external" => true})
    upload_avatar(view)
    assert submit(view, "pat") =~ "avatar unsupported_writer"
    refute Repo.exists?(Blob)
    refute Repo.exists?(User)
  end

  test "an incomplete transfer prevents the save" do
    view = user_form()
    upload_avatar(view, image(), 50)
    assert submit(view, "pat") =~ "avatar in_progress"
    refute Repo.exists?(User)
    refute Repo.exists?(Blob)
  end

  defp user_form(session \\ %{}) do
    {:ok, view, _} = live_isolated(Phoenix.ConnTest.build_conn(), UserLive, session: session)
    view
  end

  defp upload_avatar(view, bytes \\ image(), progress \\ 100) do
    file = %{name: "avatar.jpg", content: bytes, type: "image/jpeg"}
    avatar = file_input(view, "#user", :avatar, [file])
    render_upload(avatar, file.name, progress)
  end

  defp upload_documents(view) do
    files = [
      %{name: "first.txt", content: "first", type: "text/plain"},
      %{name: "second.txt", content: "second", type: "text/plain"}
    ]

    documents = file_input(view, "#user", :documents, files)
    render_upload(documents, "first.txt")
    render_upload(documents, "second.txt")
  end

  defp image, do: File.read!("test/support/images/elixir.png")

  defp submit(view, username) do
    view |> form("#user", user: %{username: username}) |> render_submit()
  end
end
