# User avatar

Starting from a user schema module it is possible to add an avatar image to each user.

```elixir
defmodule MyApp.Accounts.User do
  use Ecto.Schema
  import Ecto.Changeset

  schema "users" do
    field :username, :string

    timestamps(type: :utc_datetime_usec)
  end
end
```

### Using the 0.4.0 installer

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
    version: 3,
    parent: "users",
    type: :id,
    fields: %{"avatar" => :one}
  )
end
```

### Attachment schema

Create the module for the attachment table.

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

### Cast and save an avatar

Declare the association on the parent. The attachment table can also hold
application fields such as the display order for a collection.

For this example, a user only was one avatar.

```elixir
defmodule MyApp.Accounts.User do
  use Ecto.Schema
  use Honu.Schema

  import Ecto.Changeset
  import Honu.Changeset, only: [cast_attachment: 2]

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
    |> cast_attachment(:avatar)
  end
end
```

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

It's also possible to create a user with an avatar in a form:

```elixir
<.form let={f} for={@changeset} action={@action} multipart>
  <%= if @changeset.action do %>
    <div class="alert alert-danger">
      <p>Oops, something went wrong! Please check the errors below.</p>
    </div>
  <% end %>

  <%= label f, :username %>
  <%= text_input f, :username %>
  <%= error_tag f, :username %>

  <%= label f, :avatar %>
  <%= file_input f, :avatar %>
  <%= error_tag f, :avatar %>

  <div>
    <%= submit "Save" %>
  </div>
</.form>
```

If the serving router is mounted at `/honu`, use the URL helper after loading the avatar with `Repo.preload(user, avatar: :blob)`.

```elixir
<h1>Show User</h1>

<ul>

  <li>
    <strong>Username:</strong>
    <%= @user.username %>
  </li>

  <li>
    <strong>Avatar:</strong>
    <%= if Honu.attached?(@user.avatar) do %>
      <%= img_tag(HonuWeb.StorageHelpers.blob_url(@conn, @user.avatar.blob)) %>
    <% end %>
  </li>

</ul>

<span><%= link "Edit", to: Routes.user_path(@conn, :edit, @user) %></span> |
<span><%= link "Back", to: Routes.user_path(@conn, :index) %></span>
```
