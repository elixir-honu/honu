defmodule Honu.TimestampsTest do
  use HonuTest.DataCase, async: true

  import HonuTest.SchemaFixtures

  alias Honu.Attachments.Blob
  alias HonuTest.Book
  alias HonuTest.BookAttachment
  alias HonuTest.User
  alias HonuTest.UserAttachment

  test "blob, attachment and parent timestamps use UTC microseconds" do
    for schema <- [User, Book, UserAttachment, BookAttachment, Blob],
        field <- [:inserted_at, :updated_at] do
      assert schema.__schema__(:type, field) == :utc_datetime_usec
    end

    assert Blob.__schema__(:type, :expires_at) == :utc_datetime_usec
    assert Blob.__schema__(:type, :deleted_at) == :utc_datetime_usec
  end

  test "a non-UTC PostgreSQL session preserves UTC instants through staging, attachment and deletion" do
    Repo.query!("SET LOCAL TIME ZONE 'Pacific/Auckland'")
    [[before]] = Repo.query!("SELECT clock_timestamp()").rows
    staged = blob_fixture()
    [[after_upload]] = Repo.query!("SELECT clock_timestamp()").rows

    assert_utc(staged.expires_at)
    assert DateTime.compare(staged.expires_at, DateTime.add(before, 172_800)) != :lt
    assert DateTime.compare(staged.expires_at, DateTime.add(after_upload, 172_800)) != :gt

    user = user_fixture(%{"avatar" => staged})
    saved = Repo.get!(User, user.id) |> Repo.preload(avatar: :blob)

    for {original, reloaded} <- [
          {user, saved},
          {user.avatar, saved.avatar},
          {user.avatar.blob, saved.avatar.blob}
        ] do
      assert_utc(reloaded.inserted_at)
      assert_utc(reloaded.updated_at)
      assert reloaded.inserted_at == original.inserted_at
      assert reloaded.updated_at == original.updated_at
    end

    Repo.delete!(user)
    deleted = Repo.get!(Blob, staged.id)
    [[after_delete]] = Repo.query!("SELECT clock_timestamp()").rows
    assert_utc(deleted.deleted_at)
    assert DateTime.compare(deleted.deleted_at, after_upload) != :lt
    assert DateTime.compare(deleted.deleted_at, after_delete) != :gt
  end

  defp assert_utc(value) do
    assert %DateTime{time_zone: "Etc/UTC", microsecond: {_, 6}} = value
  end
end
