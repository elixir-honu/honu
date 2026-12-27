defmodule HonuTest.S3Client do
  @behaviour AWS.HTTPClient

  def client do
    AWS.Client.create("test-key", "test-secret", "eu-west-1")
    |> AWS.Client.put_endpoint("s3.example.test")
    |> AWS.Client.put_http_client({__MODULE__, []})
  end

  @impl true
  def request(method, url, body, _headers, _opts) do
    path = URI.parse(url).path
    send(self(), {:s3_request, method, path, body})

    case method do
      :put ->
        {:ok, %{status_code: 200, headers: [], body: ""}}

      :delete ->
        {:ok, %{status_code: 204, headers: [], body: ""}}

      :get when path == "/test-bucket/missing" ->
        {:ok, %{status_code: 404, headers: [], body: ""}}

      :get ->
        {:ok,
         %{
           status_code: 200,
           headers: [{"etag", ~s("630523f18b6f5b4d56fa3e1b3510c2ac")}],
           body: File.read!("test/support/images/elixir.png")
         }}
    end
  end
end
