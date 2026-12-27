defmodule Honu.Tide.GenServer do
  @moduledoc """
  Optional cleanup process. Start it after the repository in your supervision tree.

      {Honu.Tide.GenServer, repo: MyApp.Repo, interval: :timer.hours(2)}

  Runs once on startup, then waits `:interval` milliseconds after each run.
  Accepts the same batch size and retention options as `Honu.Tide.purge_deleted_blobs/2`.
  """

  use GenServer
  require Logger

  alias Honu.Tide

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    {repo, opts} = Keyword.pop!(opts, :repo)
    {interval, opts} = Keyword.pop(opts, :interval, :timer.hours(2))

    unless is_integer(interval) and interval > 0 do
      raise ArgumentError, "interval must be a positive number of milliseconds"
    end

    send(self(), :purge)
    {:ok, %{repo: repo, interval: interval, opts: opts}}
  end

  @impl true
  def handle_info(:purge, state) do
    case Tide.purge_deleted_blobs(state.repo, state.opts) do
      {:ok, _count} -> :ok
      {:error, failure} -> Logger.error("Honu.Tide purge failed: #{inspect(failure)}")
    end

    Process.send_after(self(), :purge, state.interval)
    {:noreply, state}
  end
end
