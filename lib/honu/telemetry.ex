defmodule Honu.Telemetry do
  @moduledoc """
  Honu emits Telemetry events for uploads, trusted reads, purges and Tide.
  The host application chooses the handlers. No handler is installed by default.

  ## Timed operations

  The prefixes `[:honu, :upload]`, `[:honu, :read]`, `[:honu, :purge]` and `[:honu, :tide]`
  each emit `:start` followed by `:stop` or `:exception`.

  * `:start` measures `:system_time` and `:monotonic_time`.
  * `:stop` measures `:duration` and `:monotonic_time`. Metadata includes
    `:result` (`:ok` or `:error`). Upload, read and purge events measure `:byte_size`
    and include a normalized `:reason` on error. Tide measures `:purged` and
    `:failed` across all batches.
  * `:exception` measures `:duration` and `:monotonic_time`. Metadata includes
    `:kind` and the exception module or `:redacted` in `:reason`. Honu omits
    exception messages and stack traces and propagates the original failure.

  Times use native units. All spans include the storage module in
  `:storage` and share a `:telemetry_span_context` reference.

  Tide reports `:mixed` for multiple configured services and `:unavailable`
  when a service cannot be resolved. Blob events include `:service_name`.

  Uploads and purges start after committing the reservation or lease, before
  storage I/O. Reads start after resolving the current row and service.
  Blob metadata includes `:blob_id` and `:operation_id` (nil on reads). Rejected
  inputs and stale requests that start no transfer emit no transfer events.
  A returned error ends with `:stop`. Killing the process can leave a start
  event without a matching end event.

  ## Tide recovery

  Each event measures `%{count: 1}`. Metadata includes `:blob_id`, `:storage`,
  `:operation_id` and `:expires_at` from the original expired operation.

  * `[:honu, :tide, :unresolved_upload]` includes `:reason` when storage cannot
    confirm ownership. Each pass reports each unresolved attempt it checks.
  * `[:honu, :tide, :recovered_upload]` means Tide confirmed the upload and
    marked it for deletion. Retention still applies.
  * `[:honu, :tide, :recovered_purge]` means Tide finished an abandoned purge.
    The separate purge span carries the new lease's operation ID.

  Handlers run synchronously in the emitting process. Keep them short.
  Use IDs to investigate individual operations and avoid them as metric labels.
  """

  @doc false
  def blob_span(action, blob, storage, fun) do
    span(action, metadata(blob, storage), fn ->
      result = fun.()

      outcome =
        case result do
          {:error, reason} -> %{result: :error, reason: reason}
          _ -> %{result: :ok}
        end

      {result, %{byte_size: blob.byte_size}, outcome}
    end)
  end

  @doc false
  def tide_span(storage, fun) do
    span(:tide, %{storage: storage}, fn ->
      case fun.() do
        {:ok, count} = result ->
          {result, %{purged: count, failed: 0}, %{result: :ok}}

        {:error, failure} = result ->
          {result, Map.take(failure, [:purged, :failed]), %{result: :error}}
      end
    end)
  end

  @doc false
  def tide_event(event, blob, storage, reason \\ nil) do
    metadata = Map.put(metadata(blob, storage), :expires_at, blob.expires_at)
    metadata = if is_nil(reason), do: metadata, else: Map.put(metadata, :reason, reason)
    :telemetry.execute([:honu, :tide, event], %{count: 1}, metadata)
  end

  defp metadata(blob, storage) do
    %{
      blob_id: blob.id,
      service_name: blob.service_name,
      operation_id: blob.operation_id,
      storage: storage
    }
  end

  defp span(action, metadata, fun) do
    metadata = Map.put(metadata, :telemetry_span_context, make_ref())
    start = System.monotonic_time()
    measurements = %{monotonic_time: start, system_time: System.system_time()}
    :telemetry.execute([:honu, action, :start], measurements, metadata)

    try do
      fun.()
    catch
      kind, reason ->
        error = %{
          kind: kind,
          reason: if(is_exception(reason), do: reason.__struct__, else: :redacted)
        }

        :telemetry.execute(
          [:honu, action, :exception],
          elapsed(start),
          Map.merge(metadata, error)
        )

        :erlang.raise(kind, reason, __STACKTRACE__)
    else
      {result, measurements, outcome} ->
        :telemetry.execute(
          [:honu, action, :stop],
          Map.merge(measurements, elapsed(start)),
          Map.merge(metadata, outcome)
        )

        result
    end
  end

  defp elapsed(start) do
    now = System.monotonic_time()
    %{monotonic_time: now, duration: now - start}
  end
end
