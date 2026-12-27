defmodule Honu.SchemaTest do
  use ExUnit.Case, async: true

  alias HonuTest.Book
  alias HonuTest.User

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
