defmodule HonuTest.SchemaFixtures do
  alias Honu.Attachments
  alias Honu.Attachments.Blob
  alias Honu.Storage.Disk
  alias Honu.Upload
  alias HonuTest.Book
  alias HonuTest.Repo
  alias HonuTest.User

  @image "test/support/images/elixir.png"

  def blob_fixture(attrs \\ %{}) do
    upload = Upload.new(@image)
    attrs = Enum.into(attrs, Blob.build(upload))
    blob = %Blob{} |> Blob.changeset(attrs) |> Repo.insert!()
    {:ok, blob} = Disk.put(blob, upload)
    blob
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
    insert_with_attachments!(Book, book_attributes(attrs))
  end

  def user_attributes(attrs \\ %{}) do
    Enum.into(attrs, %{"username" => "user-#{System.unique_integer([:positive])}"})
  end

  def user_fixture(attrs \\ %{}) do
    insert_with_attachments!(User, user_attributes(attrs))
  end

  def user_with_attachments_fixture(attrs \\ %{}) do
    attrs
    |> Enum.into(%{
      "avatar" => %{"file" => @image},
      "documents" => [%{"file" => @image}, %{"file" => @image}]
    })
    |> user_fixture()
  end

  defp insert_with_attachments!(schema, attrs) do
    names = Attachments.attachments_names(attrs, schema.attachments())

    {:ok, %{record: record}} =
      Attachments.create_record_with_attachment(
        {struct!(schema), &schema.changeset_with_attachments/2},
        attrs,
        names
      )
      |> Repo.transact()

    record
  end
end
