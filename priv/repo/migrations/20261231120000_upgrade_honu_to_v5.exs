defmodule HonuTest.Repo.Migrations.UpgradeHonuToV5 do
  use Ecto.Migration

  def change do
    Honu.Migration.upgrade(from: 4, to: 5, service_name: "default")
  end
end
