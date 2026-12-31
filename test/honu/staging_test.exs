defmodule Honu.StagingTest do
  use HonuTest.MigrationCase, async: false
  import HonuTest.StorageConfig

  import Ecto.Changeset
  import Honu.Changeset
  import HonuTest.SchemaFixtures, only: [user_with_attachments_fixture: 0]

  alias Honu.Storage.Disk
  alias Honu.Upload
  alias HonuTest.Book
  alias HonuTest.BookAttachment
  alias HonuTest.StagingStorage
  alias HonuTest.User

  @moduletag :commit
  @moduletag :tmp_dir
  @image "test/support/images/elixir.png"

  setup %{prefix: prefix} = context do
    assert :ok = migrate(context, 1, "Honu.Migration.install(version: 5)")
    %{options: [prefix: prefix]}
  end

  describe "upload_blob/2" do
    @tag commit: false
    test "uses the repository's current schema when no prefix is set", %{prefix: prefix} do
      Repo.query!("SET LOCAL search_path TO #{prefix}")
      assert {:ok, blob} = Honu.upload_blob(@image)
      assert Honu.read_blob(blob) == File.read(@image)
      assert states(prefix) == ["staged"]
    end

    test "rejects invalid options before reserving", %{prefix: prefix, options: opts} do
      for bad <- [
            [checksum_algorithm: :unsupported],
            [checksum_algorithm: "sha256"],
            [checksum_algorithm: nil],
            [upload_lease_seconds: 0],
            [staged_ttl_seconds: -1],
            [storage_opts: :invalid],
            [storage_opts: [timeout: 0]]
          ] do
        assert_raise ArgumentError, fn -> Honu.upload_blob(@image, bad ++ opts) end
      end

      assert states(prefix) == []
    end

    test "the upload choice overrides configuration and reads always use the stored prefix",
         %{options: opts} do
      config = Application.fetch_env!(:honu, Honu.Storage)
      on_exit(fn -> Application.put_env(:honu, Honu.Storage, config) end)
      Application.put_env(:honu, Honu.Storage, Keyword.put(config, :checksum_algorithm, :md5))

      assert {:ok, configured} = Honu.upload_blob(@image, opts)
      assert configured.checksum == "md5-YwUj8YtvW01W+j4bNRDCrA=="
      assert {:ok, override} = Honu.upload_blob(@image, [checksum_algorithm: :sha512] ++ opts)
      assert "sha512-" <> _ = override.checksum

      Application.put_env(:honu, Honu.Storage, config)
      assert {:ok, default} = Honu.upload_blob(@image, opts)
      assert "sha256-" <> _ = default.checksum

      for blob <- [configured, override, default] do
        assert Honu.read_blob(blob) == File.read(@image)
      end
    end

    test "an adapter exception leaves the reservation and hides sensitive details", context do
      opts = intercept(context.options, fn _, _, _ -> raise "token at /private/path" end)
      assert {:error, {:storage, :put, :failed}} = Honu.upload_blob(@image, opts)
      assert states(context.prefix) == ["uploading"]
    end

    test "an adapter exit leaves an unresolved reservation", context do
      opts = intercept(context.options, fn _, _, _ -> exit(:timeout) end)
      assert {:error, {:storage, :put, :interrupted}} = Honu.upload_blob(@image, opts)
      assert states(context.prefix) == ["uploading"]
    end

    test "an uncatchable transfer exit leaves its owner and reservation alive", context do
      opts = intercept(context.options, fn _, _, _ -> Process.exit(self(), :kill) end)
      assert {:error, {:storage, :put, :interrupted}} = Honu.upload_blob(@image, opts)
      assert states(context.prefix) == ["uploading"]
    end

    test "another connection sees a committed reservation before storage starts", context do
      %{options: opts, prefix: prefix} = context

      observer =
        start_supervised!(
          {Postgrex,
           Keyword.take(Repo.config(), [:hostname, :port, :username, :password, :database])}
        )

      owner = self()

      opts =
        intercept(opts, fn blob, upload, opts ->
          result =
            Postgrex.query!(
              observer,
              """
              SELECT key, status, operation_id::text, expires_at > timezone('UTC', now())
              FROM #{prefix}.honu_blobs
              """,
              []
            )

          send(owner, {:before_transfer, result.rows, opts[:operation_id]})
          Disk.put(blob, upload, opts)
        end)

      assert {:ok, blob} = Honu.upload_blob(Upload.new(@image), opts)
      key = blob.key
      assert_received {:before_transfer, [[^key, "uploading", operation, true]], operation}
      assert is_binary(operation)
      assert blob.status == :staged
      assert is_nil(blob.operation_id)
      assert is_nil(blob.attachment_type)
      assert %DateTime{} = blob.expires_at
      assert Ecto.get_meta(blob, :state) == :loaded
      assert Ecto.get_meta(blob, :prefix) == prefix

      assert [["staged", nil, true]] =
               Repo.query!("""
               SELECT status, operation_id, expires_at BETWEEN timezone('UTC', now()) + interval '47 hours'
                 AND timezone('UTC', now()) + interval '48 hours' FROM #{prefix}.honu_blobs
               """).rows

      assert Honu.read_blob(blob) == File.read(@image)
    end

    test "stages separate keys for identical input and honors a shorter lifetime", %{
      options: opts,
      prefix: prefix
    } do
      opts = [staged_ttl_seconds: 300] ++ opts
      assert {:ok, first} = Honu.upload_blob(@image, opts)
      assert {:ok, second} = Honu.upload_blob(@image, opts)
      assert first.key != second.key
      assert first.checksum == second.checksum

      assert [[2]] =
               Repo.query!("""
               SELECT count(*) FROM #{prefix}.honu_blobs
               WHERE expires_at BETWEEN timezone('UTC', now()) + interval '4 minutes'
                 AND timezone('UTC', now()) + interval '5 minutes'
               """).rows
    end

    test "rejects a new upload inside an enclosing transaction before reading or reserving", %{
      options: opts,
      prefix: prefix
    } do
      changeset = change(%User{}) |> put_attachment(:avatar, @image)

      assert {:ok, :checked} =
               Repo.transact(fn ->
                 assert_raise ArgumentError, ~r/before.*transaction/, fn ->
                   Honu.upload(changeset, opts)
                 end

                 assert_raise ArgumentError, ~r/before.*transaction/, fn ->
                   Honu.upload_blob("gone", opts)
                 end

                 {:ok, :checked}
               end)

      assert states(prefix) == []
    end

    test "unavailable inputs fail before reservation", %{
      options: opts,
      prefix: prefix,
      tmp_dir: dir
    } do
      path = Path.join(dir, "upload")
      File.cp!(@image, path)
      upload = Upload.new(path)
      File.rm!(path)

      for source <- [path, upload] do
        assert {:error, {:source, :enoent}} = Honu.upload_blob(source, opts)
      end

      assert states(prefix) == []
    end

    test "a collision abandons only the reservation without touching the old file", %{
      options: opts,
      prefix: prefix
    } do
      owner = self()

      opts =
        intercept(opts, fn blob, upload, opts ->
          path = Disk.path_for(blob.key)
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, "original")
          send(owner, {:original, path})
          Disk.put(blob, upload, opts)
        end)

      assert {:error, {:storage, :put, :already_exists}} = Honu.upload_blob(@image, opts)
      assert_received {:original, path}
      assert File.read!(path) == "original"
      assert states(prefix) == []
    end

    test "an uncertain transfer stays identifiable by key and operation ID", %{
      options: opts,
      prefix: prefix
    } do
      owner = self()

      opts =
        intercept(opts, fn blob, upload, opts ->
          {:ok, _} = Disk.put(blob, upload, opts)
          send(owner, {:stored, blob.key, opts[:operation_id]})
          {:error, :timeout}
        end)

      assert {:error, {:storage, :put, :timeout}} = Honu.upload_blob(@image, opts)
      assert_received {:stored, key, operation}
      assert [[^key, "uploading", ^operation]] = reservations(prefix)
      assert Disk.exists?(key)
    end

    for timing <- [:before, :after] do
      test "a crash #{timing} the transfer leaves a committed reservation", %{
        options: opts,
        prefix: prefix
      } do
        timing = unquote(timing)
        crash_transfer(opts, prefix, timing)
      end
    end

    test "renewal extends a live reservation while the transfer is blocked", %{
      options: opts,
      prefix: prefix
    } do
      owner = self()

      opts =
        intercept([upload_lease_seconds: 3] ++ opts, fn blob, upload, opts ->
          send(owner, {:blocked, self(), blob.expires_at})

          receive do
            :resume -> Disk.put(blob, upload, opts)
          end
        end)

      ref = make_ref()
      event = Repo.config()[:telemetry_prefix] ++ [:query]
      :ok = :telemetry.attach(ref, event, &__MODULE__.observe_renewal/4, owner)
      on_exit(fn -> :telemetry.detach(ref) end)

      task = Task.async(fn -> Honu.upload_blob(@image, opts) end)
      assert_receive {:blocked, writer, deadline}, 2_000
      assert_receive :renewed, 4_000

      [[renewed]] =
        Repo.query!(
          "SELECT expires_at AT TIME ZONE 'UTC' FROM #{prefix}.honu_blobs WHERE status = 'uploading'"
        ).rows

      assert DateTime.after?(renewed, deadline)
      send(writer, :resume)
      assert {:ok, %{status: :staged}} = Task.await(task)
    end

    test "losing the lease during a transfer stops the writer without reclaiming a newer attempt",
         context do
      %{options: opts, prefix: prefix} = context
      owner = self()

      opts =
        intercept([upload_lease_seconds: 3] ++ opts, fn _, _, _ ->
          send(owner, {:waiting, self()})

          receive do
            :resume -> {:error, :unexpected}
          end
        end)

      task = Task.async(fn -> Honu.upload_blob(@image, opts) end)
      assert_receive {:waiting, pid}, 2_000
      ref = Process.monitor(pid)
      operation = Ecto.UUID.generate()
      Repo.query!("UPDATE #{prefix}.honu_blobs SET operation_id = $1::text::uuid", [operation])
      assert {:error, :lease_lost} = Task.await(task)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      assert [[_, "uploading", ^operation]] = reservations(prefix)
    end

    test "a successful late writer cannot stage an expired upload", %{
      options: opts,
      prefix: prefix
    } do
      opts =
        intercept(opts, fn blob, upload, opts ->
          Repo.query!(
            "UPDATE #{prefix}.honu_blobs SET expires_at = timezone('UTC', now()) - interval '1 minute'"
          )

          Disk.put(blob, upload, opts)
        end)

      assert {:error, :lease_lost} = Honu.upload_blob(@image, opts)
      assert states(prefix) == ["deleted"]
    end

    test "a stale writer cannot finalize another operation", %{options: opts, prefix: prefix} do
      operation = Ecto.UUID.generate()

      opts =
        intercept(opts, fn blob, upload, opts ->
          Repo.query!("UPDATE #{prefix}.honu_blobs SET operation_id = $1::text::uuid", [operation])

          Disk.put(blob, upload, opts)
        end)

      assert {:error, :lease_lost} = Honu.upload_blob(@image, opts)
      assert [[_, "uploading", ^operation]] = reservations(prefix)
    end
  end

  describe "read_blob/2" do
    test "checks the current row on every read and only transfers for live staged and attached blobs",
         context do
      %{options: opts, prefix: prefix} = context
      assert {:ok, blob} = Honu.upload_blob(@image, opts)
      configure_storage(StagingStorage, owner: self())
      opts = []
      assert Honu.read_blob(%{blob | checksum: "ignored"}, opts) == File.read(@image)
      assert_received {:read, %{status: :staged}}

      for values <- [
            "expires_at = timezone('UTC', now()) - interval '1 second'",
            "status = 'uploading', operation_id = gen_random_uuid(), expires_at = now() + interval '1 minute'",
            "status = 'deleted', operation_id = NULL, expires_at = NULL, deleted_at = now()",
            "status = 'purging', operation_id = gen_random_uuid(), expires_at = now() + interval '1 minute'"
          ] do
        Repo.query!("UPDATE #{prefix}.honu_blobs SET #{values}")
        assert {:error, :not_found} = Honu.read_blob(blob, opts)
      end

      refute_received {:read, _}

      Repo.query!("""
      UPDATE #{prefix}.honu_blobs SET status = 'attached', attachment_type = 'photos',
        operation_id = NULL, expires_at = NULL, deleted_at = NULL
      """)

      assert Honu.read_blob(blob, opts) == File.read(@image)
      assert_received {:read, %{status: :attached}}
      assert {:error, :not_found} = Honu.read_blob(%{blob | key: "other"}, opts)
      assert :ok = Disk.delete(blob)
      assert {:error, {:storage, :read, :enoent}} = Honu.read_blob(blob, opts)
      Repo.query!("DELETE FROM #{prefix}.honu_blobs")
      assert {:error, :not_found} = Honu.read_blob(blob, opts)
    end
  end

  describe "upload/2" do
    test "stages one and many attachments in order with the parent's prefix and final metadata",
         %{prefix: prefix} do
      page = fn attachment, params ->
        BookAttachment.changeset(attachment, params)
        |> update_change(:blob, fn blob ->
          change(blob, filename: "final.png", metadata: %{"alt" => "Page"})
        end)
      end

      book = Ecto.put_meta(%Book{}, prefix: prefix)

      params = %{
        "pages" => [
          %{"file" => %Plug.Upload{filename: "source.png", path: @image}, "page_number" => "3"}
        ]
      }

      staged =
        book
        |> cast(params, [])
        |> cast_attachment(:pages, with: page)
        |> put_attachment(:cover, @image)
        |> Honu.upload(checksum_algorithm: :md5)

      assert staged.valid?
      assert get_field(staged, :cover).blob.status == :staged
      assert "md5-" <> _ = get_field(staged, :cover).blob.checksum
      [child] = get_field(staged, :pages)
      assert "md5-" <> _ = child.blob.checksum
      assert child.page_number == 3
      assert child.blob.filename == "final.png"
      assert child.blob.metadata == %{"alt" => "Page"}
      assert child.blob.id == child.blob_id
      assert Honu.read_blob(child.blob) == File.read(@image)
      assert Honu.upload(staged) == staged
      assert states(prefix) == ["staged", "staged"]
    end

    test "skips invalid changesets, metadata edits and stored blobs even inside a transaction", %{
      options: opts,
      prefix: prefix
    } do
      invalid = change(%Book{}) |> put_attachment(:pages, [@image])
      refute invalid.valid?
      assert Honu.upload(invalid, opts) == invalid
      assert states(prefix) == []

      assert {:ok, blob} = Honu.upload_blob(@image, opts)
      stored = change(%User{}) |> put_attachment(:avatar, blob)

      page =
        %BookAttachment{
          id: Ecto.UUID.generate(),
          name: "pages",
          page_number: 1,
          blob: blob,
          blob_id: blob.id
        }
        |> Ecto.put_meta(state: :loaded)

      book = Ecto.put_meta(%Book{id: 1, pages: [page]}, state: :loaded)
      edit = change(book) |> put_attachment(:pages, [%{id: page.id, page_number: 3}])
      assert edit.valid?

      assert {:ok, :checked} =
               Repo.transact(fn ->
                 for changeset <- [stored, edit, invalid] do
                   assert Honu.upload(changeset, opts) == changeset
                 end

                 {:ok, :checked}
               end)

      assert states(prefix) == ["staged"]
    end

    @tag commit: false
    test "only stages the new file when replacing one document in a collection", context do
      user = user_with_attachments_fixture()
      [old, keep] = user.documents
      assert {:ok, ready} = Honu.upload_blob(@image, context.options)

      changeset =
        change(user)
        |> put_attachment(:documents, [%{id: old.id, file: @image}, keep, ready])
        |> Honu.upload(context.options)

      assert changeset.valid?
      assert [new, kept, staged] = get_field(changeset, :documents)
      assert new.blob.status == :staged
      assert new.blob_id != ready.id
      assert kept.blob_id == keep.blob_id
      assert staged.blob_id == ready.id

      assert Enum.any?(
               get_change(changeset, :documents),
               &(&1.action == :replace and &1.data.id == old.id)
             )

      assert Disk.exists?(old.blob)
      assert states(context.prefix) == ["staged", "staged"]
    end

    test "a partial batch keeps earlier uploads, stops at failure and exposes a safe field error",
         %{options: opts, prefix: prefix} do
      owner = self()

      opts =
        intercept(opts, fn blob, upload, opts ->
          send(owner, {:transfer, blob.filename})

          if blob.filename == "bad.png",
            do: {:error, "secret=/private/path"},
            else: Disk.put(blob, upload, opts)
        end)

      uploads =
        for filename <- ["first.png", "bad.png", "last.png"],
            do: %Plug.Upload{filename: filename, path: @image}

      changeset = change(%User{}) |> put_attachment(:documents, uploads) |> Honu.upload(opts)
      refute changeset.valid?
      assert {"could not upload file", [validation: :upload]} = changeset.errors[:documents]
      refute inspect(changeset.errors) =~ "secret"
      assert_received {:transfer, "first.png"}
      assert_received {:transfer, "bad.png"}
      refute_received {:transfer, _}
      [first, _, _] = get_field(changeset, :documents)
      assert first.blob.status == :staged
      assert Disk.exists?(first.blob)
      assert Enum.sort(states(prefix)) == ["staged", "uploading"]
    end
  end

  def observe_renewal(_, _, %{query: query}, owner) do
    if String.starts_with?(query, "UPDATE") and String.contains?(query, "expires_at"),
      do: send(owner, :renewed)
  end

  defp crash_transfer(opts, prefix, timing) do
    owner = self()

    opts =
      intercept(opts, fn blob, upload, opts ->
        if timing == :after, do: Disk.put(blob, upload, opts)
        send(owner, {:paused, self(), blob.key, opts[:operation_id]})

        receive do
          :resume -> {:ok, blob}
        end
      end)

    supervisor = start_supervised!(Task.Supervisor)
    writer = Task.Supervisor.async_nolink(supervisor, fn -> Honu.upload_blob(@image, opts) end)
    assert_receive {:paused, transfer, key, operation}, 2_000
    ref = Process.monitor(transfer)
    assert nil == Task.shutdown(writer, :brutal_kill)
    assert_receive {:DOWN, ^ref, :process, ^transfer, _}
    assert [[^key, "uploading", ^operation]] = reservations(prefix)
    assert Disk.exists?(key) == (timing == :after)
  end

  defp intercept(opts, put) do
    configure_storage(StagingStorage, put: put)
    opts
  end

  defp states(prefix),
    do: Repo.query!("SELECT status FROM #{prefix}.honu_blobs").rows |> List.flatten()

  defp reservations(prefix) do
    Repo.query!("SELECT key, status, operation_id::text FROM #{prefix}.honu_blobs").rows
  end
end
