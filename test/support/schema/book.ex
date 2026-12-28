defmodule HonuTest.Book do
  use Ecto.Schema
  import Ecto.Changeset

  use Honu.Schema

  alias HonuTest.BookAttachment

  schema "books" do
    field :title, :string

    has_one_attached :cover, BookAttachment, where: [page_number: 1]
    has_many_attached :pages, BookAttachment, preload_order: [asc: :page_number]

    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  def changeset(book, attrs) do
    book
    |> cast(attrs, [:title])
    |> validate_required([:title])
  end
end
