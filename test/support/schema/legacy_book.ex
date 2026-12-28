defmodule HonuTest.LegacyBook do
  use Ecto.Schema

  alias HonuTest.BookAttachment

  schema "books" do
    has_one :cover_image, BookAttachment, foreign_key: :record_id, where: [name: "cover"]
  end
end
