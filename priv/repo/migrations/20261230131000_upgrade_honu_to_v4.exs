defmodule HonuTest.Repo.Migrations.UpgradeHonuToV4 do
  use Ecto.Migration

  def change do
    Honu.Migration.upgrade(from: 3, to: 4)
  end
end
