defmodule Honu.Storage.UploadRecoveryTest do
  use HonuTest.MigrationCase, async: false

  alias Honu.Attachments.Blob
  alias Honu.Storage.S3
  alias Honu.Tide
  alias HonuTest.S3Client

  @moduletag :commit

  test "an expired reservation identifies a PUT completed after a timeout and a missing scan",
       %{prefix: prefix} = context do
    assert :ok = migrate(context, 1, "Honu.Migration.install(version: 4)")
    opts = [s3_client: delayed_client()]

    assert {:error, {:storage, :put, :timeout}} =
             Honu.upload_blob("test/support/images/elixir.png",
               prefix: prefix,
               storage: S3,
               storage_opts: [timeout: 200] ++ opts
             )

    assert_received {:accepted, complete}
    assert expired(prefix) == []

    blob = Repo.one!(Blob, prefix: prefix)
    assert %DateTime{} = blob.expires_at
    assert is_binary(blob.operation_id)
    assert blob.status == :uploading
    operation = blob.operation_id
    assert {:error, :not_found} = Honu.read_blob(blob, storage: S3, storage_opts: opts)

    Repo.query!("""
    UPDATE #{prefix}.honu_blobs SET expires_at = timezone('UTC', now()) - interval '1 second'
    """)

    key = blob.key
    assert [[^key, ^operation]] = expired(prefix)
    scan = [storage: S3, storage_opts: opts, prefix: prefix]

    assert {:error, %{first_error: {_, {:upload_status, :missing}}}} =
             Tide.purge_deleted_blobs(Repo, scan)

    refute_received {:s3_request, :delete, _, _}

    assert {:ok, %{status_code: 200}} = complete.()
    assert [[^key, ^operation]] = expired(prefix)
    assert :owned = S3.upload_status(blob, operation, opts)
    assert :conflict = S3.upload_status(blob, Ecto.UUID.generate(), opts)
    assert {:ok, 1} = Tide.purge_deleted_blobs(Repo, scan)
    assert_received {:s3_request, :delete, _, _}
    refute Repo.get(Blob, blob.id, prefix: prefix)
    assert :missing = S3.upload_status(blob, operation, opts)
  end

  defp expired(prefix) do
    Repo.query!("""
    SELECT key, operation_id::text FROM #{prefix}.honu_blobs
    WHERE status = 'uploading' AND expires_at <= timezone('UTC', now())
    """).rows
  end

  defp delayed_client do
    owner = self()
    objects = :ets.new(:objects, [:set, :public])

    S3Client.client(
      objects: objects,
      owner: owner,
      intercept: fn
        :put, perform ->
          send(owner, {:accepted, perform})

          receive do
            :respond -> perform.()
          end

        _, perform ->
          perform.()
      end
    )
  end
end
