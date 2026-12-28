defmodule HonuTest.Repo.Migrations.UpgradeHonuToV3 do
  use Ecto.Migration

  def change do
    Honu.Migration.upgrade(
      from: 1,
      to: 3,
      tables: %{
        "honu_book_attachments" => %{"cover" => :one, "pages" => :many},
        "honu_user_attachments" => %{"avatar" => :one, "documents" => :many}
      }
    )
  end
end
