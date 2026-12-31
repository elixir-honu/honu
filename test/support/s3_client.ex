defmodule HonuTest.S3Client do
  @behaviour AWS.HTTPClient

  def client(opts \\ []) do
    AWS.Client.create("test-key", "test-secret", "eu-west-1")
    |> AWS.Client.put_endpoint("s3.example.test")
    |> AWS.Client.put_http_client({__MODULE__, opts})
  end

  @impl true
  def request(method, url, body, raw_headers, opts) do
    path = URI.parse(url).path
    owner = Keyword.get(opts, :owner, self())
    headers = Map.new(raw_headers, fn {name, value} -> {String.downcase(name), value} end)
    send(owner, {:s3_request, method, path, body})
    send(owner, {:s3_headers, method, headers})

    perform = fn -> respond(method, path, body, headers, opts[:objects]) end

    case opts[:intercept] do
      nil -> perform.()
      intercept -> intercept.(method, perform)
    end
  end

  defp respond(:put, path, body, headers, objects) do
    contents = IO.iodata_to_binary(body)
    metadata = Map.take(headers, ["x-amz-meta-honu-upload-id"])
    object = {path, contents, Map.to_list(metadata)}

    cond do
      headers["if-none-match"] != "*" -> response(400)
      not valid_checksum?(headers, contents) -> response(400)
      is_nil(objects) or :ets.insert_new(objects, object) -> response(200)
      true -> response(412)
    end
  end

  defp respond(:delete, path, _, _, objects) do
    if objects, do: :ets.delete(objects, path)
    response(204)
  end

  defp respond(method, path, _, _, objects) when method in [:head, :get] do
    case lookup(objects, path) do
      [] ->
        response(404)

      [{_, contents, headers}] ->
        etag = :crypto.hash(:md5, contents) |> Base.encode16(case: :lower)
        body = if method == :get, do: contents, else: ""
        response(200, body, [{"etag", ~s("#{etag}")} | headers])
    end
  end

  defp valid_checksum?(headers, contents) do
    algorithms = %{
      "content-md5" => :md5,
      "x-amz-checksum-sha256" => :sha256,
      "x-amz-checksum-sha512" => :sha512
    }

    case Map.to_list(Map.take(headers, Map.keys(algorithms))) do
      [{header, value}] -> value == Base.encode64(:crypto.hash(algorithms[header], contents))
      _ -> false
    end
  end

  defp lookup(nil, "/test-bucket/missing"), do: []
  defp lookup(nil, path), do: [{path, File.read!("test/support/images/elixir.png"), []}]
  defp lookup(objects, path), do: :ets.lookup(objects, path)

  def response(status, body \\ "", headers \\ []) do
    {:ok, %{status_code: status, headers: headers, body: body}}
  end
end
