defmodule Honu.PurgeRecoveryTest do
  use HonuTest.MigrationCase, async: false
  import HonuTest.StorageConfig

  alias Ecto.Adapters.SQL.Sandbox
  alias Honu.Attachments.Blob
  alias Honu.Migrations.Generator
  alias Honu.Storage.Disk
  alias Honu.Tide
  alias HonuTest.Book
  alias HonuTest.PurgeStorage
  alias HonuTest.User
  alias HonuTest.UserAttachment

  @moduletag :commit
  @past ~U[2020-01-01 00:00:00.000000Z]

  setup %{prefix: prefix} = context do
    legacy(context)
    assert :ok = migrate(context, 3, Generator.upgrade(Generator.tables([Book, User])))
    upgrade_from_v3(context)

    user =
      Ecto.put_meta(%User{}, prefix: prefix)
      |> User.changeset(%{username: "Taylor"})
      |> Honu.Changeset.put_attachment(:avatar, "test/support/images/elixir.png")
      |> Honu.upload()
      |> Repo.insert!()

    %{avatar: user.avatar, supervisor: start_supervised!(Task.Supervisor)}
  end

  test "a database failure after file deletion leaves a recoverable claim", %{
    avatar: avatar,
    prefix: prefix
  } do
    Repo.query!("CREATE TABLE #{prefix}.holds (blob_id uuid REFERENCES #{prefix}.honu_blobs(id))")
    id = avatar.blob_id
    Repo.query!("INSERT INTO #{prefix}.holds VALUES ($1)", [Ecto.UUID.dump!(id)])

    assert {:error, {:purge_pending, ^id, :finalization_failed}} = Honu.purge(avatar)
    refute Repo.get(UserAttachment, avatar.id, prefix: prefix)
    refute Disk.exists?(avatar.blob)
    claimed = Repo.get!(Blob, id, prefix: prefix)
    assert claimed.status == :purging

    Repo.query!("DELETE FROM #{prefix}.holds")
    expire(claimed)
    assert {:ok, 1} = Tide.run(Repo, prefix: prefix)
    refute Repo.get(Blob, id, prefix: prefix)
  end

  for stage <- [:before_delete, :after_delete] do
    test "Tide recovers a worker lost #{stage}", %{avatar: avatar, prefix: prefix} = context do
      stage = unquote(stage)
      {task, worker, claimed} = start_purge(context, stage)
      monitor = Process.monitor(worker)

      refute Repo.get(UserAttachment, avatar.id, prefix: prefix)
      saved = Repo.get!(Blob, avatar.blob_id, prefix: prefix)
      assert saved.status == :purging
      assert saved.operation_id == claimed.operation_id
      assert saved.deleted_at
      assert DateTime.diff(saved.expires_at, saved.deleted_at) in 60..61
      assert Disk.exists?(avatar.blob) == unquote(stage == :before_delete)

      assert {:ok, 0} = Tide.run(Repo, prefix: prefix)
      assert {:error, :not_available} = Honu.purge_blob(avatar.blob)

      Task.shutdown(task, :brutal_kill)
      assert_receive {:DOWN, ^monitor, :process, ^worker, _}, 2_000
      expire(saved)
      assert {:ok, 1} = Tide.run(Repo, prefix: prefix, retention_seconds: 3600)
      refute Repo.get(Blob, saved.id, prefix: prefix)
      refute Disk.exists?(saved)
    end
  end

  for result <- [:ok, {:error, :eacces}] do
    test "a late #{inspect(result)} cannot finalize or release another worker's lease",
         %{avatar: avatar, prefix: prefix} = context do
      {first, old_worker, old} = start_purge(context, :before_delete)
      expire(old)
      {second, new_worker, current} = start_purge(context, :retry)

      assert current.id == old.id
      assert current.operation_id != old.operation_id
      assert current.deleted_at == old.deleted_at
      send(old_worker, {:finish, unquote(Macro.escape(result))})
      id = avatar.blob_id
      assert {:error, {:purge_pending, ^id, :lease_lost}} = Task.await(first)
      assert Repo.get!(Blob, id, prefix: prefix).operation_id == current.operation_id

      send(new_worker, {:finish, :ok})
      assert {:ok, 1} = Task.await(second)
      refute Repo.get(Blob, id, prefix: prefix)
      refute Disk.exists?(avatar.blob)
    end
  end

  test "an expired worker cannot finalize even before another worker takes over", context do
    {task, worker, claimed} = start_purge(context, :after_delete)
    expire(claimed)
    send(worker, {:finish, :ok})
    assert {:error, {:purge_pending, _, :lease_lost}} = Task.await(task)
    assert :ok = Honu.purge_blob(claimed)
    refute Repo.get(Blob, claimed.id, prefix: context.prefix)
  end

  defp start_purge(%{supervisor: supervisor, avatar: avatar, prefix: prefix}, stage) do
    owner = self()

    delete = fn blob ->
      if stage == :after_delete, do: Disk.delete(blob)
      send(owner, {:deleting, self(), blob})

      receive do
        {:finish, :ok} -> Disk.delete(blob)
        {:finish, result} -> result
      end
    end

    restore = configure_storage(PurgeStorage, delete: delete)
    opts = [purge_lease_seconds: 60]

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Sandbox.unboxed_run(Repo, fn ->
          if stage == :retry do
            Tide.run(Repo, [prefix: prefix] ++ opts)
          else
            Honu.purge(avatar, opts)
          end
        end)
      end)

    assert_receive {:deleting, worker, claimed}, 2_000
    restore.()
    {task, worker, claimed}
  end

  defp expire(blob) do
    blob |> Ecto.Changeset.change(expires_at: @past) |> Repo.update!()
  end
end
