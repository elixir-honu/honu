defmodule HonuWeb.Storage do
  @moduledoc """
  Generates signed routes and enforces the download policy. For a database
  prefix, assign the authorized prefix to `conn.assigns.honu_prefix`
  before forwarding to Honu. The default scope is nil.
  """

  alias Honu.Attachments.Blob
  alias Honu.Attachments.BlobQuery
  alias Honu.Storage.Service

  @callback url(Plug.Conn.t(), Blob.t(), keyword()) :: String.t()

  @images ~w(image/png image/jpeg image/gif image/webp)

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
    |> Keyword.get(:namespace, "honu")
    |> String.trim("/")
  end

  def base_url(conn) do
    "#{conn.scheme}://#{conn.host}:#{conn.port}"
  end

  def sanitized_filename(filename) do
    case filename |> String.replace(~r/[\p{Cc}\/\\]/u, "") |> String.trim() do
      name when name in ["", ".", ".."] -> "download"
      name -> name
    end
  end

  def default_crypto_opts do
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
      config!(:secret_key_base),
      "blob_id",
      data,
      Keyword.merge(default_crypto_opts(), opts)
    )
    |> Base.url_encode64()
  end

  def generate_digest(data) do
    :crypto.mac(:hmac, :sha256, config!(:secret_key_base), data)
    |> Base.encode16(case: :lower)
  end

  def content_disposition_with(filename, type \\ "inline") do
    %{disposition: disposition(type), filename: sanitized_filename(filename)}
  end

  defp disposition(type) when type in [:inline, "inline"], do: "inline"
  defp disposition(_), do: "attachment"

  def response(blob, requested) do
    allowed =
      Application.fetch_env!(:honu, __MODULE__) |> Keyword.get(:inline_content_types, @images)

    {type, mode} =
      if blob.content_type in @images and blob.content_type in allowed do
        {blob.content_type, disposition(requested)}
      else
        {"application/octet-stream", "attachment"}
      end

    name = sanitized_filename(blob.filename)
    fallback = name |> String.replace(~r/[^\x20-\x7E]/u, "_") |> String.replace("\"", "\\\"")
    encoded = URI.encode(name, &URI.char_unreserved?/1)
    header = "#{mode}; filename=\"#{fallback}\"; filename*=UTF-8''#{encoded}"
    %{type: type, disposition: mode, header: header}
  end

  def signed_url(conn, kind, blob, requested) do
    payload = %{
      kind: kind,
      id: blob.id,
      key: blob.key,
      prefix: Ecto.get_meta(blob, :prefix),
      disposition: disposition(requested)
    }

    data = generate_data(payload, lifetime(kind))
    segment = URI.encode(sanitized_filename(blob.filename), &URI.char_unreserved?/1)

    path =
      Path.join([
        "/",
        namespace(),
        "storage",
        Atom.to_string(kind),
        "#{data}--#{generate_digest(data)}",
        segment
      ])

    base_url(conn) |> URI.merge(path) |> to_string()
  end

  defp lifetime(:blobs), do: permanent_opts()
  defp lifetime(:disk), do: []

  def find(conn, kind, encoded) do
    prefix = conn.assigns[:honu_prefix]

    with {:ok, payload} <- verify(encoded, lifetime(kind)),
         {:ok, id, key, requested} <- identity(payload, kind, prefix),
         %Blob{} = blob <- BlobQuery.attached(config!(:repo), id, key, prefix),
         {:ok, service} <- Service.fetch(Service.registry(), blob.service_name) do
      {:ok, blob, service, response(blob, requested)}
    else
      _ -> :error
    end
  end

  defp identity(%{kind: kind, prefix: prefix, id: id, key: key, disposition: mode}, kind, prefix)
       when is_binary(id) and is_binary(key), do: {:ok, id, key, mode}

  # Pre-v5 tokens carried only a key. Never look them up in a tenant schema.
  defp identity(key, :blobs, nil) when is_binary(key), do: {:ok, nil, key, "inline"}

  defp identity(%{key: key, disposition: %{disposition: mode}}, :disk, nil) when is_binary(key),
    do: {:ok, nil, key, mode}

  defp identity(_, _, _), do: :error

  defp verify(encoded, opts) do
    size = byte_size(encoded) - 66

    with true <- size > 0,
         {data, "--" <> digest} <- :erlang.split_binary(encoded, size),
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
