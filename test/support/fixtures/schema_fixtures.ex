defmodule HonuTest.SchemaFixtures do
  alias HonuTest.Book
  alias HonuTest.Repo
  alias HonuTest.User

  @image "test/support/images/elixir.png"

  def blob_fixture do
    {:ok, blob} = Honu.upload_blob(@image)
    blob
  end

  def deleted_blob_fixture(deleted_at) do
    blob_fixture()
    |> Ecto.Changeset.change(status: :deleted, expires_at: nil, deleted_at: deleted_at)
    |> Repo.update!()
  end

  def book_attributes(attrs \\ %{}) do
    Enum.into(attrs, %{
      "title" => "Book",
      "pages" => %{
        "0" => %{"file" => @image, "page_number" => 1},
        "1" => %{"file" => @image, "page_number" => 2}
      }
    })
  end

  def book_fixture(attrs \\ %{}) do
    %Book{}
    |> attachment_changeset(book_attributes(attrs))
    |> Honu.upload()
    |> Repo.insert!()
  end

  def user_attributes(attrs \\ %{}) do
    Enum.into(attrs, %{"username" => "user-#{System.unique_integer([:positive])}"})
  end

  def user_fixture(attrs \\ %{}) do
    %User{}
    |> attachment_changeset(user_attributes(attrs))
    |> Honu.upload()
    |> Repo.insert!()
  end

  def user_with_attachments_fixture(attrs \\ %{}) do
    attrs
    |> Enum.into(%{
      "avatar" => %{"file" => @image},
      "documents" => [%{"file" => @image}, %{"file" => @image}]
    })
    |> user_fixture()
  end

  def attachment_changeset(%schema{} = record, attrs) do
    changeset = schema.changeset(record, attrs)

    Enum.reduce(schema.__honu__(:attachments), changeset, fn field, changeset ->
      case Map.fetch(changeset.params, Atom.to_string(field)) do
        {:ok, value} -> Honu.Changeset.put_attachment(changeset, field, value)
        :error -> changeset
      end
    end)
  end
end
