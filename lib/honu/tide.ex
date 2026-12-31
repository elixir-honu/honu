defmodule Honu.Tide do
  @moduledoc """
  Recovers abandoned uploads and purges files. The host can run this manually,
  supervise `Honu.Tide.GenServer` or schedule `Honu.Tide.Oban`.
  """

  import Ecto.Query
  import Honu.Attachments.BlobQuery, only: [database_now: 0]

  alias Honu.Attachments.Blob
  alias Honu.Attachments.BlobPurge
  alias Honu.Attachments.BlobReservation
  alias Honu.Telemetry

  @type result ::
          {:ok, non_neg_integer()}
          | {:error,
             %{purged: non_neg_integer(), failed: pos_integer(), first_error: {binary(), term()}}}

  @doc """
  Runs one cleanup pass outside a transaction. Returns the number of purged blobs.
  A failure includes the first affected blob ID and does not stop later batches.

  Expired staged files and confirmed abandoned uploads enter deletion retention.
  Missing or unverified uploads stay reserved for another scan or manual review.
  Purges apply to marks strictly before the UTC cutoff and to expired purge leases.

  Use `:retention_seconds` (default 0) or an explicit UTC `DateTime` for `:older_than`.
  The `:batch_size` defaults to 100. Accepts `:prefix`, `:purge_lease_seconds`,
  and `:storage_opts` (timeout only) as in `Honu.purge_blob/2`.
  """
  @spec run(module(), keyword()) :: result()
  def run(repo, opts \\ []) do
    {prefix, opts} = Keyword.pop(opts, :prefix)
    {size, opts} = Keyword.pop(opts, :batch_size, 100)
    {retention, opts} = Keyword.split(opts, [:retention_seconds, :older_than])

    unless is_integer(size) and size > 0 do
      raise ArgumentError, "batch_size must be a positive integer"
    end

    cutoff = cutoff(retention)
    context = BlobPurge.new!([{:repo, repo} | opts])

    Telemetry.tide_span(Honu.Storage.Service.pass_adapter(context.registry), fn ->
      run_pass(context, prefix, size, cutoff)
    end)
  end

  defp run_pass(%{repo: repo} = context, prefix, size, cutoff) do
    Honu.Migration.ensure_current!(repo, prefix)
    base = from b in Blob, prefix: ^prefix, order_by: b.id, limit: ^size
    now = now(repo)

    expired = from b in base, where: b.status in [:uploading, :staged] and b.expires_at <= ^now
    result = scan(expired, context, %{purged: 0, failed: 0, first_error: nil})

    now = now(repo)
    before = cutoff.(now)

    due =
      from b in base,
        where:
          (b.status == :deleted and b.deleted_at < ^before) or
            (b.status == :purging and b.expires_at <= ^now)

    case scan(due, context, result) do
      %{failed: 0, purged: count} -> {:ok, count}
      result -> {:error, result}
    end
  end

  @doc "Runs a full Tide pass. See `run/2`."
  @spec purge_deleted_blobs(module(), keyword()) :: result()
  def purge_deleted_blobs(repo, opts \\ []), do: run(repo, opts)

  defp now(repo) do
    repo.one!(from _ in fragment("SELECT 1"), select: type(database_now(), :utc_datetime_usec))
  end

  defp cutoff([]), do: & &1

  defp cutoff(older_than: %DateTime{time_zone: "Etc/UTC"} = cutoff), do: fn _ -> cutoff end

  defp cutoff(retention_seconds: seconds) when is_integer(seconds) and seconds >= 0 do
    fn now -> DateTime.add(now, -seconds, :second) end
  end

  defp cutoff(_) do
    raise ArgumentError,
          "use either a UTC DateTime for :older_than or non-negative :retention_seconds"
  end

  defp scan(query, context, result) do
    Stream.unfold(nil, fn cursor ->
      page = if cursor, do: where(query, [b], b.id > ^cursor), else: query

      case context.repo.all(page) do
        [] -> nil
        blobs -> {blobs, List.last(blobs).id}
      end
    end)
    |> Stream.concat()
    |> Enum.reduce(result, fn blob, result ->
      case process(BlobPurge.resolve(context, blob), blob) do
        :skipped ->
          result

        :ok ->
          %{result | purged: result.purged + 1}

        {:error, reason} ->
          %{
            result
            | failed: result.failed + 1,
              first_error: result.first_error || {blob.id, reason}
          }
      end
    end)
  end

  defp process(context, %Blob{status: :uploading} = blob) do
    case BlobPurge.upload_status(context, blob) do
      :owned ->
        case BlobReservation.mark_expired(context.repo, blob) do
          {1, _} -> Telemetry.tide_event(:recovered_upload, blob, context.storage)
          {0, _} -> :ok
        end

        :skipped

      {:error, {:storage, :upload_status, reason}} ->
        unresolved(context, blob, reason)

      {:error, reason} ->
        unresolved(context, blob, reason)

      status ->
        unresolved(context, blob, status)
    end
  end

  defp process(context, %Blob{status: :staged} = blob) do
    BlobReservation.mark_expired(context.repo, blob)
    :skipped
  end

  defp process(context, blob) do
    result = BlobPurge.purge_candidate(context, blob)

    if blob.status == :purging and result == :ok do
      Telemetry.tide_event(:recovered_purge, blob, context.storage)
    end

    result
  end

  defp unresolved(context, blob, reason) do
    Telemetry.tide_event(:unresolved_upload, blob, context.storage, reason)
    {:error, {:upload_status, reason}}
  end
end
