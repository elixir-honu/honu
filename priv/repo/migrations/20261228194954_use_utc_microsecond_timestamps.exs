defmodule HonuTest.Repo.Migrations.UseUtcMicrosecondTimestamps do
  use Ecto.Migration

  def up do
    for name <- [:users, :books, :honu_user_attachments, :honu_book_attachments, :honu_blobs] do
      alter table(name) do
        modify(:inserted_at, :utc_datetime_usec)
        modify(:updated_at, :utc_datetime_usec)
      end
    end

    alter table(:honu_blobs) do
      modify(:deleted_at, :utc_datetime_usec)
    end
  end

  def down, do: :ok
end
