# User avatar

Starting from a user schema module it is possible to add an avatar image to each user.

```elixir
defmodule MyApp.Accounts.User do
  use Ecto.Schema

  schema "users" do
    field :username, :string

    timestamps(type: :utc_datetime_usec)
  end
end
```

## Create the attachment table

If the installation migration already includes `honu_user_attachments`,
skip to the attachment schema. If you ran `mix honu.install` before
declaring the avatar, add the table in a new migration.

```bash
mix ecto.gen.migration create_user_attachments
```

Use the following in the generated migration, changing `:id` to
`:binary_id` for a UUID parent.

```elixir
def change do
  Honu.Migration.add_table("honu_user_attachments",
    version: 5,
    parent: "users",
    type: :id,
    fields: %{"avatar" => :one}
  )
end
```

## Define the attachment schema

Run `mix ecto.migrate` and create the module for the attachment table.
For a UUID parent, set `type: :binary_id` on the `:record` association.

```elixir
defmodule MyApp.Attachments.UserAttachment do
  use Ecto.Schema
  import Ecto.Changeset
  alias Honu.Attachments.Blob
  alias MyApp.Accounts.User

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "honu_user_attachments" do
    field :name, :string
    belongs_to :blob, Blob
    belongs_to :record, User, type: :integer

    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  def changeset(attachment, attrs) do
    attachment
    |> cast(attrs, [:name])
    |> validate_required([:name])
    |> cast_assoc(:blob, required: true, with: &Blob.changeset/2)
  end
end
```

## Cast and save an avatar

Declare the association on the parent. The attachment table can also hold
application fields such as the display order for a collection.

For this example, a user has only one avatar.

```elixir
defmodule MyApp.Accounts.User do
  use Ecto.Schema
  use Honu.Schema

  import Ecto.Changeset
  import Honu.Changeset, only: [cast_attachment: 3]

  alias MyApp.Attachments.UserAttachment

  schema "users" do
    field :username, :string

    has_one_attached :avatar, UserAttachment

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(user, attrs) do
    user
    |> cast(attrs, [:username])
    |> validate_required([:username])
    |> cast_attachment(:avatar, require_detected_type: true)
    |> validate_change(:avatar, fn :avatar, child ->
      case get_change(child, :blob) do
        nil -> []
        blob ->
          if get_field(blob, :content_type) in ~w(image/png image/jpeg image/webp),
            do: [],
            else: [avatar: "must be a PNG, JPEG or WebP image"]
      end
    end)
  end
end
```

Strict detection requires a recognized signature. The allowlist rejects
other recognized formats, such as PDF. Apply size limits and any additional
image validation before storage. For [named services](installation.md#named-services),
add `service: :avatars` to `has_one_attached` to place avatars on the
chosen provider. Other fields can use Disk or a different provider.

In the accounts context, stage the files from the validated form before saving.

```elixir
def create_user(attrs) do
  %User{}
  |> User.changeset(attrs)
  |> Honu.upload()
  |> Repo.insert()
end

def update_user(user, attrs) do
  user
  |> Repo.preload(avatar: :blob)
  |> User.changeset(attrs)
  |> Honu.upload()
  |> Repo.update()
end
```

Forms supply a `Plug.Upload`. For a trusted local file, use
`Honu.Changeset.put_attachment/3` instead.

```elixir
%User{}
|> User.changeset(%{username: "user123"})
|> Honu.Changeset.put_attachment(:avatar, "/path/to/image.png")
|> Honu.upload()
|> Repo.insert()
```

In a Phoenix template, use a multipart form. For a regular HTTP request,
the file field sends a `Plug.Upload`.

```heex
<.form :let={f} for={@changeset} id="user-form" action={@action} multipart>
  <label for={f[:username].id}>Username</label>
  <input id={f[:username].id} name={f[:username].name} value={f[:username].value} />
  <label for={f[:avatar].id}>Avatar</label>
  <input type="file" id={f[:avatar].id} name={f[:avatar].name} />
  <button type="submit">Save</button>
</.form>
```

With the [read routes](../README.md#signed-read-links) mounted at `/honu`,
authorize the viewer and load the avatar with `Repo.preload(user, avatar: :blob)` before rendering.

```heex
<img
  :if={Honu.attached?(@user.avatar)}
  src={HonuWeb.StorageHelpers.blob_url(@conn, @user.avatar.blob)}
  alt={@user.username}
/>
```
