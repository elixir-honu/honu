defmodule Honu.Attachments.Reservation do
  @moduledoc false

  import Ecto.Query

  alias Honu.Attachments.Blob

  defmacrop database_now do
    quote do
      fragment("timezone('UTC', clock_timestamp())")
    end
  end

  defmacrop deadline(seconds) do
    quote do
      fragment("? + ? * interval '1 second'", database_now(), type(^unquote(seconds), :integer))
    end
  end

  def reserve(repo, prefix, attrs, lease) do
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
    fields = Blob.__schema__(:fields)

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
        select: struct(b, ^fields)

    case repo.update_all(query, []) do
      {1, [staged]} ->
        {:ok, staged}

      {0, _} ->
        mark_late_upload(repo, blob)
        {:error, :lease_lost}
    end
  end

  def abandon_collision(repo, blob) do
    repo.delete_all(attempt(blob))
  end

  defp mark_late_upload(repo, blob) do
    query =
      from b in attempt(blob),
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
        b.id == ^blob.id and b.key == ^blob.key and b.status == :uploading and
          b.operation_id == ^blob.operation_id
  end

  def readable(repo, %Blob{id: id, key: key}, prefix) when is_binary(id) and is_binary(key) do
    fields = Blob.__schema__(:fields)

    query =
      from b in Blob,
        where: b.id == ^id and b.key == ^key,
        where:
          b.status == :attached or
            (b.status == :staged and b.expires_at > database_now()),
        select: struct(b, ^fields)

    repo.one(query, prefix: prefix)
  end

  def readable(_repo, _blob, _prefix), do: nil
end
