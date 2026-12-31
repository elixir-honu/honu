defmodule HonuTest.UserLive do
  use Phoenix.LiveView

  import Honu.Changeset

  alias HonuTest.Repo
  alias HonuTest.User

  @impl true
  def mount(_params, session, socket) do
    user =
      case session["user_id"] do
        nil -> %User{}
        id -> User |> Repo.get!(id) |> Repo.preload(avatar: :blob, documents: :blob)
      end

    socket =
      socket
      |> assign(user: user, message: nil, upload_opts: [])
      |> allow_upload(:avatar, avatar_options(session))
      |> allow_upload(:documents, accept: :any, max_entries: 3)
      |> allow_upload(:draft, accept: :any, auto_upload: true, progress: &stage_draft/3)

    {:ok, socket}
  end

  defp avatar_options(%{"external" => true}) do
    external = fn _, socket ->
      {:ok, %{uploader: "External", path: "test/support/images/elixir.png"}, socket}
    end

    [accept: :any, external: external]
  end

  defp avatar_options(session) do
    [accept: ~w(.png .jpg .webp), max_entries: session["max_avatars"] || 1]
  end

  @impl true
  def render(assigns) do
    ~H"""
    <form id="user" phx-change="validate" phx-submit="save">
      <input name="user[username]" />
      <.live_file_input upload={@uploads.avatar} />
      <.live_file_input upload={@uploads.documents} />
      <.live_file_input upload={@uploads.draft} />
      <span :for={entry <- @uploads.avatar.entries ++ @uploads.documents.entries}>
        {entry.client_name}
      </span>
      <button :for={entry <- @uploads.avatar.entries} type="button" phx-click="cancel" phx-value-ref={entry.ref}>
        Cancel
      </button>
      <button>Save</button>
    </form>
    <p>{@message}</p>
    """
  end

  @impl true
  def handle_event("validate", _, socket), do: {:noreply, socket}

  def handle_event("cancel", %{"ref" => ref}, socket) do
    {:noreply, cancel_upload(socket, :avatar, ref)}
  end

  def handle_event("save", %{"user" => params}, socket) do
    result =
      HonuWeb.LiveView.consume_uploads(socket, User, params, fn attrs ->
        socket.assigns.user
        |> User.changeset(attrs)
        |> cast_attachment(:avatar, require_detected_type: true)
        |> cast_attachment(:documents)
        |> Honu.upload(socket.assigns.upload_opts)
        |> Repo.insert_or_update()
      end)

    message =
      case result do
        {:ok, _user} -> "Saved"
        {:error, %Ecto.Changeset{}} -> "Invalid form"
        {:error, {:upload, field, reason}} -> "#{field} #{reason}"
      end

    {:noreply, assign(socket, :message, message)}
  end

  @impl true
  def handle_info({:upload_opts, opts}, socket),
    do: {:noreply, assign(socket, :upload_opts, opts)}

  defp stage_draft(:draft, %{done?: true} = entry, socket) do
    {:ok, blob} = HonuWeb.LiveView.consume_upload(socket, entry, &Honu.upload_blob/1)
    {:noreply, assign(socket, :message, blob.id)}
  end

  defp stage_draft(:draft, _entry, socket), do: {:noreply, socket}
end
