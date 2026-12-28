defmodule Honu.SchemaTest do
  use ExUnit.Case, async: true

  alias HonuTest.Book
  alias HonuTest.Profile
  alias HonuTest.User

  describe "__honu__/1" do
    test "lists attachment fields in declaration order" do
      assert User.__honu__(:attachments) == [:avatar, :documents]
      assert Book.__honu__(:attachments) == [:cover, :pages]
    end

    test "returns an empty list when only ordinary associations are declared" do
      assert Profile.__honu__(:attachments) == []
    end
  end

  describe "__honu__/2" do
    test "returns the original Ecto association metadata for each attachment" do
      assert User.__honu__(:attachment, :avatar) == User.__schema__(:association, :avatar)
      assert User.__honu__(:attachment, :documents) == User.__schema__(:association, :documents)
      assert Book.__honu__(:attachment, :cover) == Book.__schema__(:association, :cover)
      assert Book.__honu__(:attachment, :pages) == Book.__schema__(:association, :pages)
    end

    test "returns nil for ordinary associations, scalar fields and unknown names" do
      assert Profile.__schema__(:association, :user)
      assert Profile.__honu__(:attachment, :user) == nil
      assert User.__honu__(:attachment, :username) == nil
      assert User.__honu__(:attachment, :unknown) == nil
    end
  end

  test "has_one_attached/2 scopes attachments by name and record" do
    avatar = User.__schema__(:association, :avatar)
    assert avatar.cardinality == :one
    assert avatar.related_key == :record_id
    assert avatar.where == [name: "avatar"]
  end

  test "has_one_attached/3 keeps custom conditions alongside the attachment name" do
    cover = Book.__schema__(:association, :cover)
    assert cover.cardinality == :one
    assert cover.where[:name] == "cover"
    assert cover.where[:page_number] == 1
  end

  test "has_many_attached/2 scopes attachments by name and record" do
    documents = User.__schema__(:association, :documents)
    assert documents.cardinality == :many
    assert documents.related_key == :record_id
    assert documents.where == [name: "documents"]
  end

  test "has_many_attached/3 keeps the configured preload order" do
    pages = Book.__schema__(:association, :pages)
    assert pages.cardinality == :many
    assert pages.preload_order == [asc: :page_number]
  end
end
