defmodule HonuWeb.Storage.S3 do
  alias Honu.Attachments.Blob
  alias HonuWeb.Storage

  @behaviour Storage

  unless Code.ensure_loaded?(AWS.S3) do
    @compile {:no_warn_undefined, [AWS.Client, AWS.S3, AWS.Util, :aws_signature]}
  end

  @impl true
  def url(_conn, %Blob{} = blob, opts \\ []) do
    client = Honu.Storage.S3.client(opts)
    metadata = AWS.S3.metadata()
    host = build_host(client, metadata)
    path = Honu.Storage.S3.path_for(blob.key, opts) |> AWS.Util.encode_multi_segment_uri()
    bucket = Honu.Storage.config!(:s3_bucket, opts) |> AWS.Util.encode_uri()
    response = Storage.response(blob, Keyword.get(opts, :disposition, "inline"))

    query =
      URI.encode_query(
        %{
          "response-content-type" => response.type,
          "response-content-disposition" => response.header
        },
        :rfc3986
      )

    url =
      URI.merge("#{client.proto}://#{host}:#{client.port}", "/#{bucket}/#{path}?#{query}")
      |> to_string()

    now = DateTime.utc_now()

    :aws_signature.sign_v4_query_params(
      client.access_key_id,
      client.secret_access_key,
      client.region,
      metadata.signing_name,
      {{now.year, now.month, now.day}, {now.hour, now.minute, now.second}},
      "get",
      url,
      session_token: client.session_token || :undefined,
      uri_encode_path: false,
      body_digest: "UNSIGNED-PAYLOAD",
      ttl: ttl()
    )
  end

  defp ttl do
    case HonuWeb.Storage.config(:service_urls_expire_in) do
      {:ok, value} when is_integer(value) -> value
      _ -> 300
    end
  end

  # Match AWS.Request's S3 endpoint selection, including endpoint functions.
  defp build_host(%{region: "local", endpoint: nil}, _), do: "localhost"
  defp build_host(%{endpoint: host}, _) when is_binary(host), do: host

  defp build_host(%{endpoint: fun} = client, metadata) when is_function(fun, 1) do
    fun.(%{
      region: client.region,
      endpoint: fun,
      service: metadata.signing_name,
      global?: metadata.global?,
      hostname: metadata.hostname,
      endpoint_prefix: metadata.endpoint_prefix,
      account_id: nil
    })
  end

  defp build_host(client, metadata) do
    suffix =
      case client.endpoint do
        {:keep_prefixes, suffix} -> suffix
        nil -> AWS.Client.default_endpoint()
      end

    Enum.join([metadata.endpoint_prefix, client.region, suffix], ".")
  end
end
