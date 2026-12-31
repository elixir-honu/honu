defmodule Honu.AttachmentsTest do
  use HonuTest.DataCase, async: true

  import HonuTest.SchemaFixtures

  alias Honu.Attachments
  alias Honu.Storage.Disk
  alias Honu.Upload
  alias HonuTest.Book
  alias HonuTest.CustomUpload
  alias HonuTest.User

  test "attached?/1" do
    user = user_fixture()
    refute Honu.attached?(user.avatar)
    refute Honu.attached?(user.documents)

    refute Honu.attached?(nil)
    refute Honu.attached?([])

    user_with_attachments = user_with_attachments_fixture()
    assert Honu.attached?(user_with_attachments.avatar)
    assert Honu.attached?(user_with_attachments.documents)
  end

  test "compute_checksum_in_chunks/1" do
    checksum = Attachments.compute_checksum_in_chunks("test/support/images/elixir.png")
    assert checksum == "sha256-6GDIMkaMEHddIDm0E61FjZyKMeUOAGGk3/CrLCwOzpg="
  end

  test "a returned blob contains only stored fields, even before a fresh read" do
    user = user_with_attachments_fixture()

    for attachment <- [user.avatar | user.documents] do
      blob = attachment.blob
      refute Map.has_key?(blob, :path)
      refute Map.has_key?(blob, :upload)
      refute Map.has_key?(blob, :source)
      assert_blob(blob)
    end
  end

  test "a normalized custom upload is written with the selected filename and metadata" do
    source = %CustomUpload{file: "test/support/images/elixir.png", name: "original.png"}
    upload = %{Upload.new(source) | filename: "avatar.png", metadata: %{"alt" => "Photo"}}

    blob = user_fixture(%{"avatar" => upload}).avatar.blob

    assert blob.filename == "avatar.png"
    assert blob.metadata == %{"alt" => "Photo"}
    assert {:ok, contents} = Disk.read(blob)
    assert contents == File.read!(source.file)
  end

  describe "attachment" do
    test "insert with has_one and file map" do
      attrs = %{
        "username" => "username",
        "avatar" => %{"file" => "test/support/images/elixir.png"}
      }

      result =
        %User{}
        |> attachment_changeset(attrs)
        |> Honu.upload()
        |> Repo.insert()

      assert {:ok, %User{} = user} = result
      assert user.username == "username"
      assert_blob(user.avatar.blob)
    end

    test "insert with has_one and Plug.Upload" do
      attrs = %{
        "username" => "username",
        "avatar" => %Plug.Upload{
          path: "test/support/images/elixir.png",
          content_type: "image/png",
          filename: "elixir.png"
        }
      }

      result =
        %User{}
        |> attachment_changeset(attrs)
        |> Honu.upload()
        |> Repo.insert()

      assert {:ok, %User{} = user} = result
      assert user.username == "username"
      assert_blob(user.avatar.blob)
    end

    test "insert with has_many and file map" do
      attrs = %{
        "username" => "username",
        "documents" => [
          %{"file" => "test/support/images/elixir.png"},
          %{"file" => "test/support/images/elixir.png"}
        ]
      }

      result =
        %User{}
        |> attachment_changeset(attrs)
        |> Honu.upload()
        |> Repo.insert()

      assert {:ok, %User{} = user} = result
      assert user.username == "username"
      assert length(user.documents) == 2

      for document <- user.documents do
        assert_blob(document.blob)
      end
    end

    test "insert with has_many and Plug.Upload" do
      attrs = %{
        "username" => "username",
        "documents" => [
          %Plug.Upload{
            path: "test/support/images/elixir.png",
            content_type: "image/png",
            filename: "elixir.png"
          },
          %Plug.Upload{
            path: "test/support/images/elixir.png",
            content_type: "image/png",
            filename: "elixir.png"
          }
        ]
      }

      result =
        %User{}
        |> attachment_changeset(attrs)
        |> Honu.upload()
        |> Repo.insert()

      assert {:ok, %User{} = user} = result
      assert user.username == "username"
      assert length(user.documents) == 2

      for document <- user.documents do
        assert_blob(document.blob)
      end
    end

    test "insert with has_many, file map and extra attribute in attachment" do
      attrs = %{
        "title" => "title",
        "pages" => %{
          "0" => %{
            "file" => "test/support/images/elixir.png",
            "page_number" => 1
          },
          "1" => %{
            "file" => "test/support/images/elixir.png",
            "page_number" => 2
          }
        }
      }

      result =
        %Book{}
        |> attachment_changeset(attrs)
        |> Honu.upload()
        |> Repo.insert()

      assert {:ok, %Book{} = book} = result
      assert book.title == "title"
      assert length(book.pages) == 2

      for page <- book.pages do
        assert_blob(page.blob)
      end
    end

    test "insert with has_many, file map (atom) and extra attribute in attachment" do
      attrs = %{
        title: "title",
        pages: %{
          0 => %{
            file: "test/support/images/elixir.png",
            page_number: 1
          },
          1 => %{
            file: "test/support/images/elixir.png",
            page_number: 2
          }
        }
      }

      result =
        %Book{}
        |> attachment_changeset(attrs)
        |> Honu.upload()
        |> Repo.insert()

      assert {:ok, %Book{} = book} = result
      assert book.title == "title"
      assert length(book.pages) == 2

      for page <- book.pages do
        assert_blob(page.blob)
      end
    end

    test "insert with has_many, Plug.Upload and extra attribute in attachment" do
      attrs = %{
        "title" => "title",
        "pages" => %{
          "0" => %{
            "file" => %Plug.Upload{
              path: "test/support/images/elixir.png",
              content_type: "image/png",
              filename: "elixir.png"
            },
            "page_number" => 1
          },
          "1" => %{
            "file" => %Plug.Upload{
              path: "test/support/images/elixir.png",
              content_type: "image/png",
              filename: "elixir.png"
            },
            "page_number" => 2
          }
        }
      }

      result =
        %Book{}
        |> attachment_changeset(attrs)
        |> Honu.upload()
        |> Repo.insert()

      assert {:ok, %Book{} = book} = result
      assert book.title == "title"
      assert length(book.pages) == 2

      for page <- book.pages do
        assert_blob(page.blob)
      end
    end

    test "a rejected replacement keeps the original avatar and its file" do
      user = user_with_attachments_fixture()
      attrs = %{"username" => "", "avatar" => %{"file" => "test/support/images/elixir.png"}}

      result =
        user
        |> attachment_changeset(attrs)
        |> Honu.upload()
        |> Repo.update()

      assert {:error, changeset} = result
      assert {"can't be blank", _} = changeset.errors[:username]
      saved = Repo.get!(User, user.id) |> Repo.preload(:avatar)
      assert saved.username == user.username
      assert saved.avatar.blob_id == user.avatar.blob_id
      assert_blob(user.avatar.blob)
    end

    test "update with has_one and file map" do
      user = user_with_attachments_fixture()
      old_blob = user.avatar.blob

      attrs = %{
        "username" => "new username",
        "avatar" => %{"file" => "test/support/images/elixir.png"}
      }

      result =
        user
        |> attachment_changeset(attrs)
        |> Honu.upload()
        |> Repo.update()

      assert {:ok, %User{} = user} = result
      assert user.username == "new username"
      assert_blob(user.avatar.blob)
      assert_marked_for_deletion(old_blob)
    end

    test "update with has_one and Plug.Upload" do
      user = user_with_attachments_fixture()
      old_blob = user.avatar.blob

      attrs = %{
        "username" => "new username",
        "avatar" => %Plug.Upload{
          path: "test/support/images/elixir.png",
          content_type: "image/png",
          filename: "elixir.png"
        }
      }

      result =
        user
        |> attachment_changeset(attrs)
        |> Honu.upload()
        |> Repo.update()

      assert {:ok, %User{} = user} = result
      assert user.username == "new username"
      assert_blob(user.avatar.blob)
      assert_marked_for_deletion(old_blob)
    end

    test "update with has_many and file map" do
      user = user_with_attachments_fixture()
      old_blobs = Enum.map(user.documents, &Map.get(&1, :blob))

      attrs = %{
        "username" => "new username",
        "documents" => [
          %{"file" => "test/support/images/elixir.png"},
          %{"file" => "test/support/images/elixir.png"}
        ]
      }

      result =
        user
        |> attachment_changeset(attrs)
        |> Honu.upload()
        |> Repo.update()

      assert {:ok, %User{} = user} = result
      assert user.username == "new username"
      assert length(user.documents) == 2

      for document <- user.documents do
        assert_blob(document.blob)
      end

      for blob <- old_blobs do
        assert_marked_for_deletion(blob)
      end
    end

    test "update with has_many and Plug.Upload" do
      user = user_with_attachments_fixture()
      old_blobs = Enum.map(user.documents, &Map.get(&1, :blob))

      attrs = %{
        "username" => "new username",
        "documents" => [
          %Plug.Upload{
            path: "test/support/images/elixir.png",
            content_type: "image/png",
            filename: "elixir.png"
          },
          %Plug.Upload{
            path: "test/support/images/elixir.png",
            content_type: "image/png",
            filename: "elixir.png"
          }
        ]
      }

      result =
        user
        |> attachment_changeset(attrs)
        |> Honu.upload()
        |> Repo.update()

      assert {:ok, %User{} = user} = result
      assert user.username == "new username"
      assert length(user.documents) == 2

      for document <- user.documents do
        assert_blob(document.blob)
      end

      for blob <- old_blobs do
        assert_marked_for_deletion(blob)
      end
    end

    test "update with has_many, file map and extra attribute in attachment" do
      book = book_fixture()
      old_blobs = Enum.map(book.pages, &Map.get(&1, :blob))

      attrs = %{
        "title" => "new title",
        "pages" => %{
          "0" => %{
            "id" => List.first(book.pages).id,
            "file" => "test/support/images/elixir.png",
            "page_number" => 1
          },
          "1" => %{
            "id" => List.last(book.pages).id,
            "file" => "test/support/images/elixir.png",
            "page_number" => 2
          }
        }
      }

      result =
        book
        |> attachment_changeset(attrs)
        |> Honu.upload()
        |> Repo.update()

      assert {:ok, %Book{} = book} = result
      assert book.title == "new title"
      assert length(book.pages) == 2

      for page <- book.pages do
        assert_blob(page.blob)
      end

      for blob <- old_blobs do
        assert_marked_for_deletion(blob)
      end
    end

    test "update with has_many, Plug.Upload and extra attribute in attachment" do
      book = book_fixture()
      old_blobs = Enum.map(book.pages, &Map.get(&1, :blob))

      attrs = %{
        "title" => "new title",
        "pages" => %{
          "0" => %{
            "id" => List.first(book.pages).id,
            "file" => %Plug.Upload{
              path: "test/support/images/elixir.png",
              content_type: "image/png",
              filename: "elixir.png"
            },
            "page_number" => 1
          },
          "1" => %{
            "id" => List.last(book.pages).id,
            "file" => %Plug.Upload{
              path: "test/support/images/elixir.png",
              content_type: "image/png",
              filename: "elixir.png"
            },
            "page_number" => 2
          }
        }
      }

      result =
        book
        |> attachment_changeset(attrs)
        |> Honu.upload()
        |> Repo.update()

      assert {:ok, %Book{} = book} = result
      assert book.title == "new title"
      assert length(book.pages) == 2

      for page <- book.pages do
        assert_blob(page.blob)
      end

      for blob <- old_blobs do
        assert_marked_for_deletion(blob)
      end
    end

    test "appending two documents preserves both original attachments" do
      user = user_with_attachments_fixture()
      parent = Repo.get!(User, user.id)
      refute Ecto.assoc_loaded?(parent.documents)

      for _ <- 1..2 do
        assert {:ok, blob} = Honu.upload_blob("test/support/images/elixir.png")
        assert {:ok, added} = parent |> Honu.build_attachment(:documents, blob) |> Repo.insert()
        assert Honu.attached?(added)
      end

      documents = Repo.preload(parent, documents: :blob).documents
      assert length(documents) == 4

      assert Enum.all?(user.documents, fn original ->
               Enum.any?(documents, &(&1.id == original.id))
             end)

      assert Enum.all?(documents, &Honu.attached?/1)
    end

    test "update with has_many, update attribute only" do
      book = book_fixture()
      old_page = book.pages |> List.first()
      old_blob = book.pages |> List.last() |> Map.get(:blob)

      attrs = %{
        "title" => "new title",
        "pages" => %{
          "0" => %{
            "id" => List.first(book.pages).id,
            "page_number" => 2
          },
          "1" => %{
            "id" => List.last(book.pages).id,
            "file" => %Plug.Upload{
              path: "test/support/images/elixir.png",
              content_type: "image/png",
              filename: "elixir.png"
            },
            "page_number" => 1
          }
        }
      }

      result =
        book
        |> attachment_changeset(attrs)
        |> Honu.upload()
        |> Repo.update()

      assert {:ok, %Book{} = book} = result
      assert book.title == "new title"
      assert length(book.pages) == 2
      assert_blob(List.first(book.pages).blob)
      assert_marked_for_deletion(old_blob)

      [first, second] = Repo.preload(book, :pages, force: true).pages
      assert first.page_number == 1
      assert second.page_number == 2
      assert second.blob_id == old_page.blob_id
    end

    test "update with has_many, update attribute only (atom)" do
      book = book_fixture()
      old_page = book.pages |> List.first()
      old_blob = book.pages |> List.last() |> Map.get(:blob)

      attrs = %{
        title: "new title",
        pages: %{
          0 => %{
            id: List.first(book.pages).id,
            page_number: 2
          },
          1 => %{
            id: List.last(book.pages).id,
            file: %Plug.Upload{
              path: "test/support/images/elixir.png",
              content_type: "image/png",
              filename: "elixir.png"
            },
            page_number: 1
          }
        }
      }

      result =
        book
        |> attachment_changeset(attrs)
        |> Honu.upload()
        |> Repo.update()

      assert {:ok, %Book{} = book} = result
      assert book.title == "new title"
      assert length(book.pages) == 2
      assert_blob(List.first(book.pages).blob)
      assert_marked_for_deletion(old_blob)

      [first, second] = Repo.preload(book, :pages, force: true).pages
      assert first.page_number == 1
      assert second.page_number == 2
      assert second.blob_id == old_page.blob_id
    end

    test "update with has_one and no association" do
      user = user_fixture() |> Repo.preload(avatar: :blob)

      attrs = %{
        "username" => "new username",
        "avatar" => %{"file" => "test/support/images/elixir.png"}
      }

      result =
        user
        |> attachment_changeset(attrs)
        |> Honu.upload()
        |> Repo.update()

      assert {:ok, %User{} = user} = result
      assert user.username == "new username"
      assert_blob(user.avatar.blob)
    end

    test "update with has_many and no association" do
      user = user_fixture() |> Repo.preload(documents: :blob)

      attrs = %{
        "username" => "new username",
        "documents" => [
          %{"file" => "test/support/images/elixir.png"},
          %{"file" => "test/support/images/elixir.png"}
        ]
      }

      result =
        user
        |> attachment_changeset(attrs)
        |> Honu.upload()
        |> Repo.update()

      assert {:ok, %User{} = user} = result
      assert user.username == "new username"

      for document <- user.documents do
        assert_blob(document.blob)
      end
    end

    test "parent deletion with has_one" do
      user = user_fixture(%{"avatar" => %{"file" => "test/support/images/elixir.png"}})

      result = Repo.delete(user)

      assert {:ok, %User{} = user} = result
      refute Repo.get(User, user.id)
      assert_marked_for_deletion(user.avatar.blob)
    end

    test "parent deletion with has_many" do
      user = user_fixture(%{"documents" => [%{"file" => "test/support/images/elixir.png"}]})

      result = Repo.delete(user)

      assert {:ok, %User{} = user} = result
      refute Repo.get(User, user.id)

      for document <- user.documents do
        assert_marked_for_deletion(document.blob)
      end
    end

    test "parent deletion with all attachments" do
      user = user_with_attachments_fixture()

      result = Repo.delete(user)

      assert {:ok, %User{} = user} = result
      refute Repo.get(User, user.id)
      assert_marked_for_deletion(user.avatar.blob)

      for document <- user.documents do
        assert_marked_for_deletion(document.blob)
      end
    end
  end
end
