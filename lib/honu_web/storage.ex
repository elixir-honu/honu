defmodule HonuWeb.Storage do
  alias Honu.Attachments.Blob
  alias Honu.Attachments.BlobQuery

  @type option :: {atom(), any()}

  @callback url(Plug.Conn.t(), Blob.t()) :: String.t()
  # @callback url_for_direct_upload() :: {:ok, String.t()} | {:error, String.t()}
  # @callback headers_for_direct_upload() :: {:ok, map()} | {:error, String.t()}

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

  def namespace do
    Application.fetch_env!(:honu, __MODULE__)
    |> Keyword.fetch(:namespace)
    |> case do
      :error -> "honu"
      namespace -> namespace
    end
  end

  def base_url(conn) do
    "#{conn.scheme}://#{conn.host}:#{conn.port}"
  end

  def sanitized_filename(filename) do
    filename
  end

  def default_crypto_opts do
    # https://github.com/rails/rails/pull/6952#issuecomment-7661220
    [
      key_iterations: 1000,
      key_length: 256,
      key_digest: :sha256,
      max_age: config!(:service_urls_expire_in)
    ]
  end

  def permanent_opts do
    [signed_at: 0, max_age: 31_536_000_000]
  end

  def generate_data(data, opts \\ []) do
    HonuWeb.Token.sign(
      HonuWeb.Storage.config!(:secret_key_base),
      "blob_id",
      data,
      Keyword.merge(default_crypto_opts(), opts)
    )
    |> Base.url_encode64()
  end

  def generate_digest(data) do
    :crypto.mac(:hmac, :sha256, HonuWeb.Storage.config!(:secret_key_base), data)
    |> Base.encode16(case: :lower)
  end

  def content_disposition_with(filename, type \\ "inline") do
    disposition = Enum.find(["inline", "attachment"], "inline", fn x -> x == type end)

    %{
      disposition: disposition,
      filename: sanitized_filename(filename)
    }
  end

  def find_signed(signed_blob_id) do
    with {:ok, key} when is_binary(key) <- verify(signed_blob_id, permanent_opts()),
         %Blob{} = blob <- BlobQuery.attached_by_key(config!(:repo), key) do
      {:ok, blob}
    else
      _ -> :error
    end
  end

  def find_disk(encoded_key) do
    with {:ok, %{key: key, disposition: %{disposition: _, filename: _} = disposition}}
         when is_binary(key) <- verify(encoded_key, []),
         %Blob{} = blob <- BlobQuery.attached_by_key(config!(:repo), key) do
      {:ok, blob, disposition}
    else
      _ -> :error
    end
  end

  defp verify(encoded, opts) do
    with [data, digest] <- :binary.split(encoded, "--"),
         true <- Plug.Crypto.secure_compare(digest, generate_digest(data)),
         {:ok, token} <- Base.url_decode64(data) do
      HonuWeb.Token.verify(
        config!(:secret_key_base),
        "blob_id",
        token,
        Keyword.merge(default_crypto_opts(), opts)
      )
    else
      _ -> :error
    end
  end
end
