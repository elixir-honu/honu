defmodule HonuTest.User do
  use Ecto.Schema
  import Ecto.Changeset

  use Honu.Schema

  alias HonuTest.UserAttachment

  schema "users" do
    field :username, :string

    has_one_attached :avatar, UserAttachment
    has_many_attached :documents, UserAttachment

    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  def changeset(user, attrs) do
    user
    |> cast(attrs, [:username])
    |> validate_required([:username])
  end
end
