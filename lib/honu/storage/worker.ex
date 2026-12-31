defmodule Honu.Storage.Worker do
  @moduledoc false

  # A linked task could take the owner down on an abnormal exit. Monitor in
  # both directions, including while the adapter is blocked in a remote call.
  def run(fun, timeout, renew \\ fn -> {:error, :timeout} end) do
    owner = self()
    callers = [owner | Process.get(:"$callers", [])]
    tag = make_ref()

    {pid, ref} =
      spawn_monitor(fn ->
        Process.put(:"$callers", callers)
        worker = self()
        spawn(fn -> watch(owner, worker) end)
        result = invoke(fun)
        exit({tag, result})
      end)

    try do
      await(ref, tag, timeout, renew)
    after
      Process.exit(pid, :kill)
      Process.demonitor(ref, [:flush])
    end
  end

  defp invoke(fun) do
    {:ok, fun.()}
  rescue
    _ -> {:error, :failed}
  catch
    _, _ -> {:error, :interrupted}
  end

  defp await(ref, tag, timeout, renew) do
    receive do
      {:DOWN, ^ref, :process, _, {^tag, result}} -> result
      {:DOWN, ^ref, :process, _, _} -> {:error, :interrupted}
    after
      timeout ->
        case renew.() do
          :ok -> await(ref, tag, timeout, renew)
          {:error, _} = error -> error
        end
    end
  end

  defp watch(owner, worker) do
    parent = Process.monitor(owner)
    child = Process.monitor(worker)

    receive do
      {:DOWN, ^parent, :process, _, _} -> Process.exit(worker, :kill)
      {:DOWN, ^child, :process, _, _} -> :ok
    end
  end
end
