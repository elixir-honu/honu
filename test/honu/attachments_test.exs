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
    refute Attachments.attached?(user.avatar)
    refute Attachments.attached?(user.documents)

    refute Attachments.attached?(Map.put(user, :avatar, nil))
    refute Attachments.attached?(Map.put(user, :documents, []))

    user_with_attachments = user_with_attachments_fixture()
    assert Attachments.attached?(user_with_attachments.avatar)
    assert Attachments.attached?(user_with_attachments.documents)
  end

  test "compute_checksum_in_chunks/1" do
    checksum = Attachments.compute_checksum_in_chunks("test/support/images/elixir.png")
    assert checksum == "630523f18b6f5b4d56fa3e1b3510c2ac"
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
    test "create_record_with_attachment/3 with has_one and file map" do
      attrs = %{
        "username" => "username",
        "avatar" => %{"file" => "test/support/images/elixir.png"}
      }

      result =
        Attachments.create_record_with_attachment(
          {%User{}, &User.changeset_with_attachments/2},
          attrs,
          Attachments.attachments_names(attrs, User.attachments())
        )
        |> Repo.transact()

      assert {:ok, %{record: %User{} = user}} = result
      assert user.username == "username"
      assert_blob(user.avatar.blob)
    end

    test "create_record_with_attachment/3 with has_one and Plug.Upload" do
      attrs = %{
        "username" => "username",
        "avatar" => %Plug.Upload{
          path: "test/support/images/elixir.png",
          content_type: "image/png",
          filename: "elixir.png"
        }
      }

      result =
        Attachments.create_record_with_attachment(
          {%User{}, &User.changeset_with_attachments/2},
          attrs,
          Attachments.attachments_names(attrs, User.attachments())
        )
        |> Repo.transact()

      assert {:ok, %{record: %User{} = user}} = result
      assert user.username == "username"
      assert_blob(user.avatar.blob)
    end

    test "create_record_with_attachment/3 with has_many and file map" do
      attrs = %{
        "username" => "username",
        "documents" => [
          %{"file" => "test/support/images/elixir.png"},
          %{"file" => "test/support/images/elixir.png"}
        ]
      }

      result =
        Attachments.create_record_with_attachment(
          {%User{}, &User.changeset_with_attachments/2},
          attrs,
          Attachments.attachments_names(attrs, User.attachments())
        )
        |> Repo.transact()

      assert {:ok, %{record: %User{} = user}} = result
      assert user.username == "username"
      assert length(user.documents) == 2

      for document <- user.documents do
        assert_blob(document.blob)
      end
    end

    test "create_record_with_attachment/3 with has_many and Plug.Upload" do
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
        Attachments.create_record_with_attachment(
          {%User{}, &User.changeset_with_attachments/2},
          attrs,
          Attachments.attachments_names(attrs, User.attachments())
        )
        |> Repo.transact()

      assert {:ok, %{record: %User{} = user}} = result
      assert user.username == "username"
      assert length(user.documents) == 2

      for document <- user.documents do
        assert_blob(document.blob)
      end
    end

    test "create_record_with_attachment/3 with has_many, file map and extra attribute in attachment" do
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
        Attachments.create_record_with_attachment(
          {%Book{}, &Book.changeset_with_attachments/2},
          attrs,
          Attachments.attachments_names(attrs, Book.attachments())
        )
        |> Repo.transact()

      assert {:ok, %{record: %Book{} = book}} = result
      assert book.title == "title"
      assert length(book.pages) == 2

      for page <- book.pages do
        assert_blob(page.blob)
      end
    end

    test "create_record_with_attachment/3 with has_many, file map (atom) and extra attribute in attachment" do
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
        Attachments.create_record_with_attachment(
          {%Book{}, &Book.changeset_with_attachments/2},
          attrs,
          Attachments.attachments_names(attrs, Book.attachments())
        )
        |> Repo.transact()

      assert {:ok, %{record: %Book{} = book}} = result
      assert book.title == "title"
      assert length(book.pages) == 2

      for page <- book.pages do
        assert_blob(page.blob)
      end
    end

    test "create_record_with_attachment/3 with has_many, Plug.Upload and extra attribute in attachment" do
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
        Attachments.create_record_with_attachment(
          {%Book{}, &Book.changeset_with_attachments/2},
          attrs,
          Attachments.attachments_names(attrs, Book.attachments())
        )
        |> Repo.transact()

      assert {:ok, %{record: %Book{} = book}} = result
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
        Attachments.update_record_with_attachment(
          {user, &User.changeset_with_attachments/2},
          attrs,
          [:avatar]
        )
        |> Repo.transact()

      assert {:error, :record, changeset, %{}} = result
      assert {"can't be blank", _} = changeset.errors[:username]
      saved = Repo.get!(User, user.id) |> Repo.preload(:avatar)
      assert saved.username == user.username
      assert saved.avatar.blob_id == user.avatar.blob_id
      assert_blob(user.avatar.blob)
    end

    test "update_record_with_attachment/3 with has_one and file map" do
      user = user_with_attachments_fixture()
      old_blob = user.avatar.blob

      attrs = %{
        "username" => "new username",
        "avatar" => %{"file" => "test/support/images/elixir.png"}
      }

      result =
        Attachments.update_record_with_attachment(
          {user, &User.changeset_with_attachments/2},
          attrs,
          Attachments.attachments_names(attrs, User.attachments())
        )
        |> Repo.transact()

      assert {:ok, %{record: %User{} = user}} = result
      assert user.username == "new username"
      assert_blob(user.avatar.blob)
      assert_marked_for_deletion(old_blob)
    end

    test "update_record_with_attachment/3 with has_one and Plug.Upload" do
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
        Attachments.update_record_with_attachment(
          {user, &User.changeset_with_attachments/2},
          attrs,
          Attachments.attachments_names(attrs, User.attachments())
        )
        |> Repo.transact()

      assert {:ok, %{record: %User{} = user}} = result
      assert user.username == "new username"
      assert_blob(user.avatar.blob)
      assert_marked_for_deletion(old_blob)
    end

    test "update_record_with_attachment/3 with has_many and file map" do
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
        Attachments.update_record_with_attachment(
          {user, &User.changeset_with_attachments/2},
          attrs,
          Attachments.attachments_names(attrs, User.attachments())
        )
        |> Repo.transact()

      assert {:ok, %{record: %User{} = user}} = result
      assert user.username == "new username"
      assert length(user.documents) == 2

      for document <- user.documents do
        assert_blob(document.blob)
      end

      for blob <- old_blobs do
        assert_marked_for_deletion(blob)
      end
    end

    test "update_record_with_attachment/3 with has_many and Plug.Upload" do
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
        Attachments.update_record_with_attachment(
          {user, &User.changeset_with_attachments/2},
          attrs,
          Attachments.attachments_names(attrs, User.attachments())
        )
        |> Repo.transact()

      assert {:ok, %{record: %User{} = user}} = result
      assert user.username == "new username"
      assert length(user.documents) == 2

      for document <- user.documents do
        assert_blob(document.blob)
      end

      for blob <- old_blobs do
        assert_marked_for_deletion(blob)
      end
    end

    test "update_record_with_attachment/3 with has_many, file map and extra attribute in attachment" do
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
        Attachments.update_record_with_attachment(
          {book, &Book.changeset_with_attachments/2},
          attrs,
          Attachments.attachments_names(attrs, Book.attachments())
        )
        |> Repo.transact()

      assert {:ok, %{record: %Book{} = book}} = result
      assert book.title == "new title"
      assert length(book.pages) == 2

      for page <- book.pages do
        assert_blob(page.blob)
      end

      for blob <- old_blobs do
        assert_marked_for_deletion(blob)
      end
    end

    test "update_record_with_attachment/3 with has_many, Plug.Upload and extra attribute in attachment" do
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
        Attachments.update_record_with_attachment(
          {book, &Book.changeset_with_attachments/2},
          attrs,
          Attachments.attachments_names(attrs, Book.attachments())
        )
        |> Repo.transact()

      assert {:ok, %{record: %Book{} = book}} = result
      assert book.title == "new title"
      assert length(book.pages) == 2

      for page <- book.pages do
        assert_blob(page.blob)
      end

      for blob <- old_blobs do
        assert_marked_for_deletion(blob)
      end
    end

    test "update_record_with_attachment/3 with has_many append" do
      user = user_with_attachments_fixture() |> Map.put(:documents, [])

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
        Attachments.update_record_with_attachment(
          {user, &User.changeset_with_attachments/2},
          attrs,
          Attachments.attachments_names(attrs, User.attachments())
        )
        |> Repo.transact()

      assert {:ok, %{record: %User{} = user}} = result
      assert user.username == "new username"

      user = Repo.preload(user, [documents: :blob], force: true)
      assert length(user.documents) == 4

      for document <- user.documents do
        assert_blob(document.blob)
      end
    end

    test "update_record_with_attachment/3 with has_many, update attribute only" do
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
        Attachments.update_record_with_attachment(
          {book, &Book.changeset_with_attachments/2},
          attrs,
          Attachments.attachments_names(attrs, Book.attachments())
        )
        |> Repo.transact()

      assert {:ok, %{record: %Book{} = book}} = result
      assert book.title == "new title"
      assert length(book.pages) == 2
      assert_blob(List.first(book.pages).blob)
      assert_marked_for_deletion(old_blob)

      [first, second] = Repo.preload(book, :pages, force: true).pages
      assert first.page_number == 1
      assert second.page_number == 2
      assert second.blob_id == old_page.blob_id
    end

    test "update_record_with_attachment/3 with has_many, update attribute only (atom)" do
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
        Attachments.update_record_with_attachment(
          {book, &Book.changeset_with_attachments/2},
          attrs,
          Attachments.attachments_names(attrs, Book.attachments())
        )
        |> Repo.transact()

      assert {:ok, %{record: %Book{} = book}} = result
      assert book.title == "new title"
      assert length(book.pages) == 2
      assert_blob(List.first(book.pages).blob)
      assert_marked_for_deletion(old_blob)

      [first, second] = Repo.preload(book, :pages, force: true).pages
      assert first.page_number == 1
      assert second.page_number == 2
      assert second.blob_id == old_page.blob_id
    end

    test "update_record_with_attachment/3 with has_one and no association" do
      user = user_fixture() |> Repo.preload(avatar: :blob)

      attrs = %{
        "username" => "new username",
        "avatar" => %{"file" => "test/support/images/elixir.png"}
      }

      result =
        Attachments.update_record_with_attachment(
          {user, &User.changeset_with_attachments/2},
          attrs,
          Attachments.attachments_names(attrs, User.attachments())
        )
        |> Repo.transact()

      assert {:ok, %{record: %User{} = user}} = result
      assert user.username == "new username"
      assert_blob(user.avatar.blob)
    end

    test "update_record_with_attachment/3 with has_many and no association" do
      user = user_fixture() |> Repo.preload(documents: :blob)

      attrs = %{
        "username" => "new username",
        "documents" => [
          %{"file" => "test/support/images/elixir.png"},
          %{"file" => "test/support/images/elixir.png"}
        ]
      }

      result =
        Attachments.update_record_with_attachment(
          {user, &User.changeset_with_attachments/2},
          attrs,
          Attachments.attachments_names(attrs, User.attachments())
        )
        |> Repo.transact()

      assert {:ok, %{record: %User{} = user}} = result
      assert user.username == "new username"

      for document <- user.documents do
        assert_blob(document.blob)
      end
    end

    test "delete_record_with_attachment/2 with has_one" do
      user = user_fixture(%{"avatar" => %{"file" => "test/support/images/elixir.png"}})

      result =
        Attachments.delete_record_with_attachment(user, [:avatar])
        |> Repo.transact()

      assert {:ok, %{record: %User{} = user}} = result
      refute Repo.get(User, user.id)
      assert_marked_for_deletion(user.avatar.blob)
    end

    test "delete_record_with_attachment/2 with has_many" do
      user = user_fixture(%{"documents" => [%{"file" => "test/support/images/elixir.png"}]})

      result =
        Attachments.delete_record_with_attachment(user, [:documents])
        |> Repo.transact()

      assert {:ok, %{record: %User{} = user}} = result
      refute Repo.get(User, user.id)

      for document <- user.documents do
        assert_marked_for_deletion(document.blob)
      end
    end

    test "delete_record_with_attachment/2 with all attachments" do
      user = user_with_attachments_fixture()

      result =
        Attachments.delete_record_with_attachment(user, User.attachments())
        |> Repo.transact()

      assert {:ok, %{record: %User{} = user}} = result
      refute Repo.get(User, user.id)
      assert_marked_for_deletion(user.avatar.blob)

      for document <- user.documents do
        assert_marked_for_deletion(document.blob)
      end
    end
  end
end
