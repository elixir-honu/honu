# LiveView uploads

Use the schemas and `Accounts.create_user/1` from the [user avatar guide](user_avatar.md).
LiveView writes the file to a temporary path on the server. Honu passes it
to your changeset as a `Plug.Upload`. The same code works with Disk and S3.

Honu supports LiveView 1.x as an optional dependency. Before enabling
uploads, use a version with the
[LiveView upload fix](https://github.com/phoenixframework/phoenix_live_view/security/advisories/GHSA-f5hf-p5g8-367m).
The examples use LiveView 1.2.18. Browser-direct uploads with `:external`
are unsupported for now.

## Save a form

Give `allow_upload/3` the same name as the attachment. Bind both
`phx-change` and `phx-submit` on the form.

```elixir
defmodule MyAppWeb.UserLive.New do
  use MyAppWeb, :live_view

  alias MyApp.Accounts
  alias MyApp.Accounts.User

  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:form, to_form(%{}, as: :user))
      |> allow_upload(:avatar, accept: ~w(.png .jpg .jpeg), max_entries: 1)

    {:ok, socket}
  end

  def render(assigns) do
    ~H"""
    <.form for={@form} id="user-form" phx-change="validate" phx-submit="save">
      <.input field={@form[:username]} label="Username" />
      <.live_file_input upload={@uploads.avatar} />
      <p :for={error <- upload_errors(@uploads.avatar)}>Upload error ({error})</p>
      <p :for={{message, _} <- @form[:avatar].errors}>{message}</p>
      <p :for={entry <- @uploads.avatar.entries}>
        {entry.client_name} ({entry.progress}%)
        <span :for={error <- upload_errors(@uploads.avatar, entry)}>{error}</span>
        <button type="button" phx-click="cancel" phx-value-ref={entry.ref}>Remove</button>
      </p>
      <button type="submit">Save</button>
    </.form>
    """
  end

  def handle_event("validate", %{"user" => params}, socket) do
    {:noreply, assign(socket, :form, to_form(params, as: :user))}
  end

  def handle_event("cancel", %{"ref" => ref}, socket) do
    {:noreply, cancel_upload(socket, :avatar, ref)}
  end

  def handle_event("save", %{"user" => params}, socket) do
    case HonuWeb.LiveView.consume_uploads(socket, User, params, &Accounts.create_user/1) do
      {:ok, user} ->
        {:noreply, push_navigate(socket, to: ~p"/users/#{user}")}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, :form, to_form(changeset))}

      {:error, {:upload, :avatar, _reason}} ->
        {:noreply, put_flash(socket, :error, "Check the selected avatar.")}
    end
  end
end
```

`HonuWeb.LiveView.consume_uploads/4` matches the allowed uploads to the
schema's attachments. It replaces the corresponding form params with the
completed files and calls the context once. For a collection, it passes a
list in selection order, even when the user selected only one file.

An empty input leaves the field out of the params. On edits, preload the
attachments you intend to replace. A new list replaces the whole collection.
To append a file, use the [individual upload](#stage-one-file) below.

The context calls `Honu.upload/2` before the database transaction. A successful
`{:ok, value}` consumes the entries. On a validation, storage or database
error, the user can correct the form and submit again in the same LiveView.
A retry uploads the selected files again. [Tide](tide.md) can clean up any
staged blobs left by the earlier attempt after they expire.

LiveView's `:accept` option checks client metadata. Use
`cast_attachment(:avatar, require_detected_type: true)` to require a recognized
file signature. Check which types your application accepts separately.

## Stage one file

For automatic uploads, set `auto_upload: true` and `progress: &handle_progress/3`
in `allow_upload/3`. Use `HonuWeb.LiveView.consume_upload/3` when an entry
finishes.

```elixir
defp handle_progress(:pages, %{done?: true} = entry, socket) do
  stage = &Honu.upload_blob(&1, service: :books)
  case HonuWeb.LiveView.consume_upload(socket, entry, stage) do
    {:ok, blob} -> {:noreply, assign(socket, :pending_page, blob)}
    {:error, _reason} -> {:noreply, put_flash(socket, :error, "Could not upload the page.")}
  end
end

defp handle_progress(:pages, _entry, socket), do: {:noreply, socket}
```

Use the [named service](installation.md#named-services) configured for
pages. Standalone staging has no parent field to inspect. Pass the
authorized Ecto `:prefix` as well for a tenant schema. A later attachment
keeps the staged service even if the field's selector changes. Check
mandatory placement before attaching. Limit concurrent transfers according
to the [memory cost](attachments.md#transfer-memory).

This example stages one new page at a time. Keep the returned blob in
the socket and [append it to the book](attachments.md#saving-staged-attachments)
when the user saves. Clear the assign after a successful insert. Never
accept a path or blob ID from the browser.

The individual callback receives a temporary `Plug.Upload`. Perform any
required content checks inside the callback before staging. A staged blob
only stores the resolved type and cannot satisfy `:require_detected_type`.
