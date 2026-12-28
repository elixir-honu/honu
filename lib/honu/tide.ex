defmodule Honu.Tide do
  @moduledoc """
  Permanently removes blobs marked for deletion. The host can run this manually,
  supervise `Honu.Tide.GenServer` or schedule `Honu.Tide.Oban`.
  """

  import Ecto.Query

  alias Honu.Attachments.Blob
  alias Honu.Storage

  @doc """
  Purges blobs marked strictly before a single UTC cutoff.

  Use `:retention_seconds` (default 0) or an explicit UTC `DateTime` for `:older_than`.
  The `:batch_size` (default 100) bounds the number of blobs read at once.
  Each deletion commits separately with a storage error leaving that blob marked for
  the next run and not preventing other deletions.
  """
  @spec purge_deleted_blobs(module(), keyword()) ::
          {:ok, non_neg_integer()}
          | {:error,
             %{purged: non_neg_integer(), failed: pos_integer(), first_error: {binary(), term()}}}
  def purge_deleted_blobs(repo, opts \\ []) do
    opts = Keyword.validate!(opts, [:older_than, :retention_seconds, batch_size: 100])
    batch_size = opts[:batch_size]

    unless is_integer(batch_size) and batch_size > 0 do
      raise ArgumentError, "batch_size must be a positive integer"
    end

    cutoff = cutoff(opts)
    storage = Storage.config!(:storage)

    repo
    |> candidates(cutoff, batch_size)
    |> Enum.reduce(%{purged: 0, failed: 0, first_error: nil}, fn blob, result ->
      case purge_blob(repo, storage, blob) do
        {:ok, :skipped} ->
          result

        {:ok, :purged} ->
          %{result | purged: result.purged + 1}

        {:error, reason} ->
          %{
            result
            | failed: result.failed + 1,
              first_error: result.first_error || {blob.id, reason}
          }
      end
    end)
    |> case do
      %{failed: 0, purged: count} -> {:ok, count}
      result -> {:error, result}
    end
  end

  defp candidates(repo, cutoff, batch_size) do
    query =
      from b in Blob,
        where: b.status == :deleted and b.deleted_at < ^cutoff,
        order_by: b.id,
        limit: ^batch_size

    # Advance past failures as well as successes. Offsets would skip rows as we delete.
    Stream.unfold(nil, fn cursor ->
      page = if cursor, do: where(query, [b], b.id > ^cursor), else: query

      case repo.all(page) do
        [] -> nil
        blobs -> {blobs, List.last(blobs).id}
      end
    end)
    |> Stream.concat()
  end

  defp cutoff(opts) do
    case {Keyword.fetch(opts, :older_than), Keyword.fetch(opts, :retention_seconds)} do
      {{:ok, %DateTime{time_zone: "Etc/UTC"} = cutoff}, :error} ->
        cutoff

      {:error, :error} ->
        DateTime.utc_now()

      {:error, {:ok, seconds}} when is_integer(seconds) and seconds >= 0 ->
        DateTime.add(DateTime.utc_now(), -seconds, :second)

      _ ->
        raise ArgumentError,
              "use either a UTC DateTime for :older_than or non-negative :retention_seconds"
    end
  end

  defp purge_blob(repo, storage, blob) do
    # Claim the exact deletion mark in the same transaction as the storage call.
    query =
      from b in Blob,
        where:
          b.status == :deleted and b.id == ^blob.id and b.key == ^blob.key and
            b.deleted_at == ^blob.deleted_at

    repo.transact(fn ->
      case repo.delete_all(query) do
        {0, _} ->
          {:ok, :skipped}

        {1, _} ->
          case storage.delete(blob) do
            :ok -> {:ok, :purged}
            {:error, reason} -> {:error, reason}
          end
      end
    end)
  end
end
