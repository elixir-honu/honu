defmodule Honu.Storage.UploadRecoveryTest do
  use HonuTest.MigrationCase, async: false

  alias Honu.Attachments.Blob
  alias Honu.Storage.S3
  alias Honu.Upload
  alias HonuTest.S3Client

  @moduletag :commit

  test "an expired reservation identifies a PUT completed after a timeout and a missing scan",
       %{prefix: prefix} = context do
    assert :ok = migrate(context, 1, "Honu.Migration.install(version: 3)")
    upload = Upload.new("test/support/images/elixir.png")
    blob = struct!(Blob, Blob.build(upload))
    operation = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO #{prefix}.honu_blobs
        (id, key, filename, byte_size, checksum, inserted_at, updated_at, status, operation_id, expires_at)
      VALUES (gen_random_uuid(), $1, $2, $3, $4, now(), now(), 'uploading', $5::text::uuid,
              timezone('UTC', now()) + interval '15 minutes')
      """,
      [blob.key, blob.filename, blob.byte_size, blob.checksum, operation]
    )

    opts = [s3_client: delayed_client(), operation_id: operation]
    assert {:error, :timeout} = S3.put(blob, upload, [timeout: 200] ++ opts)
    assert_received {:accepted, complete}
    assert expired(prefix) == []

    Repo.query!("""
    UPDATE #{prefix}.honu_blobs SET expires_at = timezone('UTC', now()) - interval '1 second'
    """)

    key = blob.key
    assert [[^key, ^operation]] = expired(prefix)
    assert :missing = S3.upload_status(blob, operation, opts)
    refute_received {:s3_request, :delete, _, _}

    assert {:ok, %{status_code: 200}} = complete.()
    assert [[^key, ^operation]] = expired(prefix)
    assert :owned = S3.upload_status(blob, operation, opts)
    assert :conflict = S3.upload_status(blob, Ecto.UUID.generate(), opts)
    assert :ok = S3.delete(blob, opts)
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
