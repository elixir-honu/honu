defmodule Honu.Storage do
  @moduledoc """
  Storage adapters create a key once. A collision never grants permission to
  replace or delete the existing object.

  The built-in adapters accept a per-call `:timeout` in milliseconds. By
  default the call runs inline. A timeout ends the local wait. The remote
  service may still finish the request.

  For adapters that track writes, pass a fresh UUID as `:operation_id` to
  `put/3`. Save the key and ID before starting the transfer. Never reuse
  either one for a second attempt. Only the reservation owner may resolve
  the outcome.
  """

  alias Honu.Attachments.Blob
  alias Honu.Checksum
  alias Honu.Upload

  @type option :: {atom(), any()}
  @type reason :: atom() | {:http, pos_integer()} | String.t()
  @type upload_status :: :owned | :missing | :conflict | {:error, reason()}

  @callback read(Blob.t(), [option]) :: {:ok, binary()} | {:error, reason()}

  @doc """
  Transfers the upload to a new key. Returns `{:error, :already_exists}`
  on a collision. A transport error or timeout may leave a complete object.
  """
  @callback put(Blob.t(), Upload.t(), [option]) :: {:ok, Blob.t()} | {:error, reason()}

  @doc "Deletes a confirmed object. A missing object counts as success."
  @callback delete(Blob.t(), [option]) :: :ok | {:error, reason()}
  @callback exists?(Blob.t() | String.t(), [option]) :: boolean() | {:error, reason()}

  @doc """
  Checks whether the object belongs to a specific upload attempt.
  A missing object may still arrive. Keep the reservation and check again.
  A conflict means ownership cannot be established.
  """
  @callback upload_status(Blob.t(), Ecto.UUID.t(), [option]) :: upload_status()

  @optional_callbacks upload_status: 3

  @doc false
  def timeout!(opts) do
    case Keyword.get(opts, :timeout, :infinity) do
      :infinity ->
        :infinity

      ms when is_integer(ms) and ms > 0 ->
        ms

      _ ->
        raise ArgumentError,
              "expected :timeout to be a positive number of milliseconds or :infinity"
    end
  end

  @doc false
  def call(action, fun) do
    case fun.() do
      {:ok, _} = result when action in [:read, :put] -> result
      :ok when action == :delete -> :ok
      status when action == :upload_status and status in [:owned, :missing, :conflict] -> status
      {:error, reason} when is_atom(reason) -> {:error, {:storage, action, reason}}
      {:error, {:http, code}} when is_integer(code) -> {:error, {:storage, action, {:http, code}}}
      _ -> {:error, {:storage, action, :failed}}
    end
  rescue
    _ -> {:error, {:storage, action, :failed}}
  catch
    _, _ -> {:error, {:storage, action, :interrupted}}
  end

  @doc false
  def run(opts, fun) do
    case timeout!(opts) do
      :infinity ->
        fun.()

      ms ->
        task = Task.async(fun)

        case Task.yield(task, ms) || Task.shutdown(task, :brutal_kill) do
          {:ok, result} -> result
          {:exit, _} -> {:error, :interrupted}
          nil -> {:error, :timeout}
        end
    end
  end

  @doc "Checks the byte count and checksum of a blob against the supplied contents."
  @spec verify(Blob.t(), iodata()) :: {:ok, Checksum.t()} | {:error, :checksum_mismatch}
  def verify(%Blob{} = blob, contents) do
    if IO.iodata_length(contents) == blob.byte_size do
      Checksum.verify(blob.checksum, contents)
    else
      {:error, :checksum_mismatch}
    end
  end

  def config(key, opts \\ []) do
    Application.fetch_env!(:honu, __MODULE__)
    |> Keyword.merge(opts)
    |> Keyword.fetch(key)
  end

  def config!(key, opts \\ []) do
    Application.fetch_env!(:honu, __MODULE__)
    |> Keyword.merge(opts)
    |> Keyword.fetch!(key)
  end
end
