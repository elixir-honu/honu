defmodule Honu.Storage do
  alias Honu.Attachments.Blob
  alias Honu.Upload

  @type option :: {atom(), any()}

  @callback read(Blob.t(), [option]) :: {:ok, binary()} | {:error, String.t()}

  @doc """
  Transfers an upload to the blob's key. Use the blob for the final filename
  and metadata. The upload supplies the temporary path and original source.
  """
  @callback put(Blob.t(), Upload.t(), [option]) :: {:ok, Blob.t()} | {:error, String.t()}

  @callback delete(Blob.t(), [option]) :: :ok | {:error, String.t()}
  @callback exists?(Blob.t() | String.t(), [option]) :: true | false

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
