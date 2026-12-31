defmodule Honu.TelemetryTest do
  use HonuTest.DataCase, async: false
  import HonuTest.StorageConfig

  import HonuTest.SchemaFixtures

  alias Honu.Attachments.Blob
  alias Honu.Storage.Disk
  alias Honu.Tide
  alias HonuTest.PurgeStorage
  alias HonuTest.StagingStorage

  @image "test/support/images/elixir.png"
  @past ~U[2020-01-01 00:00:00.000000Z]
  @spans for operation <- [:upload, :read, :purge, :tide],
             phase <- [:start, :stop, :exception],
             do: [:honu, operation, phase]
  @events @spans ++
            [
              [:honu, :tide, :unresolved_upload],
              [:honu, :tide, :recovered_upload],
              [:honu, :tide, :recovered_purge]
            ]

  setup do
    id = make_ref()
    :ok = :telemetry.attach_many(id, @events, &__MODULE__.observe/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
  end

  def observe([:honu | event], measurements, metadata, owner) when owner == self() do
    send(owner, {event, measurements, metadata})
  end

  def observe(_, _, _, _), do: :ok

  test "each upload starts with a reservation ID and ends with the original operation ID" do
    user = user_with_attachments_fixture()

    for attachment <- [user.avatar | user.documents] do
      blob = attachment.blob
      id = blob.id
      assert_received {[:upload, :start], start, %{blob_id: ^id, storage: Disk} = metadata}
      assert is_integer(start.system_time)
      assert is_binary(metadata.operation_id)
      assert is_reference(metadata.telemetry_span_context)

      assert_received {[:upload, :stop], stop, %{blob_id: ^id, result: :ok} = finished}
      assert finished == Map.put(metadata, :result, :ok)
      assert stop.duration == stop.monotonic_time - start.monotonic_time
      assert stop.byte_size == blob.byte_size
      refute inspect(finished) =~ blob.key
      refute inspect(finished) =~ blob.filename
    end

    refute_received {[:upload, _], _, _}
  end

  test "read spans include only the current identity and never the returned bytes" do
    blob = blob_fixture()
    assert {:ok, bytes} = Honu.read_blob(%{blob | service_name: "other"})
    assert_received {[:read, :start], _, %{storage: Disk, service_name: "default"} = start}
    assert_received {[:read, :stop], %{byte_size: size}, stop}
    assert size == byte_size(bytes)
    assert stop == Map.put(start, :result, :ok)
    assert start.blob_id == blob.id
    refute bytes in Map.values(stop)
  end

  test "a handled storage failure sees the start event before I/O and emits a safe stop event" do
    owner = self()

    put = fn blob, _upload, _opts ->
      send(owner, {:writing, blob.id, blob.operation_id})
      raise "private credentials at /private/file"
    end

    assert {:error, {:storage, :put, :failed}} =
             with_storage(StagingStorage, [put: put, token: "secret"], fn ->
               Honu.upload_blob(@image)
             end)

    assert_received {first, _, start}
    assert first == [:upload, :start]
    %{blob_id: id, operation_id: operation} = start
    assert_received {second, ^id, ^operation}
    assert second == :writing
    assert_received {[:upload, :stop], _, stop}
    assert stop == Map.merge(start, %{result: :error, reason: {:storage, :put, :failed}})

    assert Enum.sort(Map.keys(start)) == [
             :blob_id,
             :operation_id,
             :service_name,
             :storage,
             :telemetry_span_context
           ]

    refute_received {[:upload, :exception], _, _}
    assert Repo.get!(Blob, id).operation_id == operation
  end

  test "only a committed purge emits events and a pending error identifies the affected blob" do
    avatar = user_with_attachments_fixture().avatar
    id = avatar.blob_id
    assert {:error, :not_available} = Honu.purge_blob(avatar.blob)
    assert {:error, :stale} = Honu.purge(%{avatar | name: "documents"})
    refute_received {[:purge, _], _, _}

    fail = fn _ -> {:error, :eacces} end
    reason = {:storage, :delete, :eacces}

    assert {:error, {:purge_pending, ^id, ^reason}} =
             with_storage(PurgeStorage, [delete: fail], fn -> Honu.purge(avatar) end)

    assert_received {[:purge, :start], _, %{blob_id: ^id, storage: PurgeStorage} = start}
    assert_received {[:purge, :stop], _, stop}
    assert stop == Map.merge(start, %{result: :error, reason: reason})

    assert :ok = Honu.purge_blob(avatar.blob)
    assert_received {[:purge, :start], _, %{blob_id: ^id, storage: Disk} = retry}
    assert start.operation_id != retry.operation_id
    assert_received {[:purge, :stop], measurements, finished}
    assert finished == Map.put(retry, :result, :ok)
    assert measurements.duration >= 0
    assert measurements.byte_size == avatar.blob.byte_size
  end

  test "Tide reports every unresolved upload and counts successful purges across batches" do
    missing = interrupted_upload()
    conflict = interrupted_upload()
    :ok = Disk.delete(missing)
    deleted = deleted_blob_fixture(@past)

    assert {:error, %{failed: 2, purged: 1}} = Tide.run(Repo, batch_size: 1)
    assert_received {[:tide, :start], _, %{storage: Disk} = start}

    for {blob, reason} <- [{missing, :missing}, {conflict, :conflict}] do
      id = blob.id
      assert_received {[:tide, :unresolved_upload], %{count: 1}, %{blob_id: ^id} = metadata}

      assert metadata == %{
               blob_id: id,
               operation_id: blob.operation_id,
               expires_at: @past,
               storage: Disk,
               service_name: "default",
               reason: reason
             }
    end

    id = deleted.id
    assert_received {[:purge, :stop], _, %{blob_id: ^id, result: :ok}}
    assert_received {[:tide, :stop], %{purged: 1, failed: 2}, stop}
    assert stop == Map.put(start, :result, :error)
    refute_received {[:tide, :recovered_purge], _, _}
    refute_received {[:tide, :unresolved_upload], _, _}
  end

  test "a later scan identifies the same operation as a timed out upload" do
    put = fn blob, upload, opts ->
      {:ok, _} = Disk.put(blob, upload, opts)
      {:error, :timeout}
    end

    assert {:error, {:storage, :put, :timeout}} =
             with_storage(StagingStorage, [put: put], fn -> Honu.upload_blob(@image) end)

    assert_received {[:upload, :start], _, %{blob_id: id, operation_id: operation}}
    assert_received {[:upload, :stop], _, %{result: :error, reason: {:storage, :put, :timeout}}}

    blob = Repo.get!(Blob, id)
    assert {:ok, 0} = Tide.run(Repo)
    refute_received {[:tide, :unresolved_upload], _, _}

    blob |> Ecto.Changeset.change(expires_at: @past) |> Repo.update!()

    for _ <- 1..2 do
      assert {:error, %{failed: 1}} = Tide.run(Repo)

      assert_received {[:tide, :unresolved_upload], %{count: 1},
                       %{blob_id: ^id, operation_id: ^operation, reason: :conflict}}
    end

    assert Disk.exists?(blob)
    assert Repo.get!(Blob, id).operation_id == operation
  end

  test "Tide does not report recovery when the upload changed during inspection" do
    blob = interrupted_upload()
    new_operation = Ecto.UUID.generate()

    inspect_upload = fn current, _operation ->
      current |> Ecto.Changeset.change(operation_id: new_operation) |> Repo.update!()
      :owned
    end

    assert {:ok, 0} =
             with_storage(PurgeStorage, [upload_status: inspect_upload], fn -> Tide.run(Repo) end)

    refute_received {[:tide, :recovered_upload], _, _}
    assert Repo.get!(Blob, blob.id).operation_id == new_operation
  end

  test "a confirmed interrupted upload is reported only when Tide marks that attempt deleted" do
    upload = interrupted_upload()
    operation = upload.operation_id
    owned = fn _, _ -> :owned end
    configure_storage(PurgeStorage, upload_status: owned)
    opts = [retention_seconds: 3600]

    assert {:ok, 0} = Tide.run(Repo, opts)
    assert_received {[:tide, :recovered_upload], %{count: 1}, %{operation_id: ^operation}}
    assert_marked_for_deletion(upload)
    assert {:ok, 0} = Tide.run(Repo, opts)
    refute_received {[:tide, :recovered_upload], _, _}
  end

  test "Tide reports the abandoned operation only after a successful recovery" do
    previous = Ecto.UUID.generate()

    blob =
      deleted_blob_fixture(@past)
      |> Ecto.Changeset.change(status: :purging, operation_id: previous, expires_at: @past)
      |> Repo.update!()

    assert {:ok, 1} = Tide.purge_deleted_blobs(Repo)
    id = blob.id
    assert_received {[:purge, :stop], _, %{blob_id: ^id, result: :ok, operation_id: new}}
    assert new != previous

    assert_received {[:tide, :recovered_purge], %{count: 1},
                     %{blob_id: ^id, operation_id: ^previous}}

    assert_received {[:tide, :stop], %{purged: 1, failed: 0}, %{result: :ok}}
  end

  test "unexpected exceptions propagate without exposing messages or stack arguments" do
    assert_raise RuntimeError, "secret database error", fn -> Tide.run(__MODULE__) end
    assert_received {[:tide, :start], _, start}
    assert_received {[:tide, :exception], %{duration: duration}, metadata}
    assert duration >= 0
    assert metadata == Map.merge(start, %{kind: :error, reason: RuntimeError})
    refute_received {[:tide, :stop], _, _}
  end

  def in_transaction?, do: false
  def query!(_, _, _), do: raise("secret database error")

  defp interrupted_upload do
    blob_fixture()
    |> Ecto.Changeset.change(
      status: :uploading,
      operation_id: Ecto.UUID.generate(),
      expires_at: @past
    )
    |> Repo.update!()
  end
end
