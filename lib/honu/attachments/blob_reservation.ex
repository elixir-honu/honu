defmodule Honu.Attachments.BlobReservation do
  @moduledoc false

  import Ecto.Query
  import Honu.Attachments.BlobQuery, only: [database_now: 0, deadline: 1]

  alias Honu.Attachments.Blob

  def reserve(repo, prefix, attrs, lease) do
    Honu.Migration.ensure_current!(repo, prefix)
    timestamp = from _ in fragment("SELECT 1"), select: database_now()
    expiry = from _ in fragment("SELECT 1"), select: deadline(lease)

    row =
      Map.merge(attrs, %{
        status: :uploading,
        operation_id: Ecto.UUID.generate(),
        expires_at: expiry,
        inserted_at: timestamp,
        updated_at: timestamp
      })

    case repo.insert_all(Blob, [row],
           prefix: prefix,
           returning: true,
           on_conflict: :nothing,
           conflict_target: [:key]
         ) do
      {1, [blob]} -> {:ok, blob}
      {0, _} -> {:error, :key_conflict}
    end
  end

  def renew(repo, blob, seconds) do
    query =
      from b in live(blob),
        update: [
          set: [
            expires_at: deadline(seconds),
            updated_at: database_now()
          ]
        ]

    case repo.update_all(query, []) do
      {1, _} -> :ok
      {0, _} -> {:error, :lease_lost}
    end
  end

  def complete(repo, blob, ttl) do
    query =
      from b in live(blob),
        update: [
          set: [
            status: :staged,
            operation_id: nil,
            expires_at: deadline(ttl),
            updated_at: database_now()
          ]
        ],
        select: b

    case repo.update_all(query, []) do
      {1, [staged]} ->
        {:ok, Ecto.put_meta(staged, context: {:honu, repo, repo.get_dynamic_repo()})}

      {0, _} ->
        mark_expired(repo, blob)
        {:error, :lease_lost}
    end
  end

  def abandon_collision(repo, blob) do
    repo.delete_all(attempt(blob))
  end

  def mark_expired(repo, blob) do
    target =
      case blob.status do
        :uploading ->
          attempt(blob)

        :staged ->
          from b in Blob,
            prefix: ^Ecto.get_meta(blob, :prefix),
            where:
              b.id == ^blob.id and b.key == ^blob.key and b.service_name == ^blob.service_name and
                b.status == :staged
      end

    query =
      from b in target,
        where: b.expires_at <= database_now(),
        update: [
          set: [
            status: :deleted,
            operation_id: nil,
            expires_at: nil,
            deleted_at: database_now(),
            updated_at: database_now()
          ]
        ]

    repo.update_all(query, [])
  end

  defp live(blob) do
    from b in attempt(blob), where: b.expires_at > database_now()
  end

  defp attempt(blob) do
    from b in Blob,
      prefix: ^Ecto.get_meta(blob, :prefix),
      where:
        b.id == ^blob.id and b.key == ^blob.key and b.service_name == ^blob.service_name and
          b.status == :uploading and
          b.operation_id == ^blob.operation_id
  end
end
