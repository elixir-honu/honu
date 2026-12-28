defmodule HonuTest.Profile do
  use Ecto.Schema
  use Honu.Schema

  schema "profiles" do
    belongs_to :user, HonuTest.User
  end
end
