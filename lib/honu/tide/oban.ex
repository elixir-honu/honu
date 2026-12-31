if Code.ensure_loaded?(Oban.Worker) do
  defmodule Honu.Tide.Oban do
    @moduledoc """
    Optional Oban worker. Schedule one job for all batches using the host's Oban
    configuration. The repo comes from `Honu.Storage`. Job arguments may specify
    `prefix`, `batch_size`, `purge_lease_seconds` and `retention_seconds`.
    """

    use Oban.Worker,
      max_attempts: 3,
      unique: [period: :infinity, states: :incomplete, fields: [:worker, :args], keys: [:prefix]]

    alias Honu.Storage
    alias Honu.Tide

    @impl true
    def perform(%Oban.Job{args: args}) do
      opts =
        Enum.map(args, fn
          {"prefix", prefix} when is_binary(prefix) -> {:prefix, prefix}
          {"purge_lease_seconds", seconds} -> {:purge_lease_seconds, seconds}
          {"batch_size", size} -> {:batch_size, size}
          {"retention_seconds", seconds} -> {:retention_seconds, seconds}
          {key, _} -> raise ArgumentError, "unknown Honu.Tide argument #{inspect(key)}"
        end)

      case Tide.run(Storage.config!(:repo), opts) do
        {:ok, _count} -> :ok
        {:error, failure} -> {:error, failure}
      end
    end
  end
end
