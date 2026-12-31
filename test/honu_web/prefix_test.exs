defmodule HonuWeb.PrefixTest do
  use HonuTest.MigrationCase, async: false

  alias Honu.Storage.Disk
  alias HonuTest.User
  alias HonuWeb.StorageHelpers

  @tag :tmp_dir
  test "both signed routes require the authorized scope even for identical keys",
       %{prefix: prefix, tmp_dir: dir} = context do
    legacy(context)
    tables = Honu.Migrations.Generator.tables([User, HonuTest.Book])
    assert :ok = migrate(context, 3, Honu.Migrations.Generator.upgrade(tables))
    upgrade_from_v3(context)

    old = Application.fetch_env!(:honu, Honu.Storage)
    on_exit(fn -> Application.put_env(:honu, Honu.Storage, old) end)
    local = [adapter: Disk, root_dir: dir]
    tenant = local ++ [prefix: "separate"]

    Application.put_env(:honu, Honu.Storage,
      repo: Repo,
      default_service: :local,
      services: [local: local, tenant: tenant]
    )

    public = HonuTest.SchemaFixtures.user_with_attachments_fixture().avatar.blob
    path = Path.join(dir, "tenant.txt")
    File.write!(path, "tenant contents")

    user =
      Ecto.put_meta(%User{}, prefix: prefix)
      |> User.changeset(%{username: "tenant"})
      |> Honu.Changeset.put_attachment(:avatar, path)
      |> Honu.upload(service: :tenant)
      |> Repo.insert!()

    blob = user.avatar.blob
    new_path = Disk.path_for(public.key, tenant)
    File.mkdir_p!(Path.dirname(new_path))
    File.rename!(Disk.path_for(blob.key, tenant), new_path)
    blob = Repo.update!(Ecto.Changeset.change(blob, key: public.key))
    url = StorageHelpers.blob_url(Plug.Test.conn(:get, "/"), blob)
    redirect = request(url, prefix)
    assert redirect.status == 302
    [location] = Plug.Conn.get_resp_header(redirect, "location")
    assert request(location, prefix).resp_body == "tenant contents"

    for link <- [url, location] do
      assert request(link, nil).status == 404
      assert request(link, "nonexistent").status == 404
    end

    wrong = StorageHelpers.blob_url(Plug.Test.conn(:get, "/"), %{blob | id: public.id})
    assert request(wrong, prefix).status == 404

    assert {:error, :undo} =
             Repo.transact(fn ->
               assert {:ok, _} = Honu.detach(user.avatar)
               for link <- [url, location], do: assert(request(link, prefix).status == 404)
               {:error, :undo}
             end)

    assert request(location, prefix).status == 200
    assert {:ok, _} = Honu.detach(user.avatar)
    for link <- [url, location], do: assert(request(link, prefix).status == 404)
    assert :ok = Honu.Tide.Oban.perform(%Oban.Job{args: %{"prefix" => prefix}})
    refute File.exists?(new_path)
    assert Disk.exists?(public, local)
  end

  defp request(url, prefix) do
    "/honu/" <> path = URI.parse(url).path

    Plug.Test.conn(:get, "/" <> path)
    |> Plug.Conn.assign(:honu_prefix, prefix)
    |> HonuWeb.Router.call([])
  end
end
