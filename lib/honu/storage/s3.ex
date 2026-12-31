defmodule Honu.Storage.S3 do
  @moduledoc """
  Uses conditional PUT requests for new keys. The endpoint must enforce
  `If-None-Match: *` and preserve user metadata. A tracked object's upload
  ID stays in its metadata for the lifetime of the object.

  Configure an algorithm the endpoint can verify. SHA-256 and SHA-512 use
  their respective `x-amz-checksum-*` headers. MD5 uses `Content-MD5`.
  """

  alias Honu.Attachments.Blob
  alias Honu.Storage
  alias Honu.Upload

  @behaviour Storage

  # Check the SDK calls at compile time whenever the optional dependency is installed.
  unless Code.ensure_loaded?(AWS.S3) do
    @compile {:no_warn_undefined, [AWS.Client, AWS.S3]}
  end

  @impl true
  def put(%Blob{} = blob, %Upload{} = upload, opts \\ []) do
    Storage.run(opts, fn ->
      with {:ok, contents} <- Honu.Uploadable.contents(upload.source),
           {:ok, checksum} <- Storage.verify(blob, contents) do
        input = %{
          "Body" => contents,
          checksum_header(checksum.algorithm) => checksum.base64,
          "ContentType" => blob.content_type,
          "IfNoneMatch" => "*",
          "Metadata" => metadata(opts[:operation_id])
        }

        case AWS.S3.put_object(client(opts), bucket(opts), path_for(blob.key, opts), input) do
          {:ok, _, %{status_code: 200}} -> {:ok, blob}
          {:error, {_, %{status_code: 412}}} -> {:error, :already_exists}
          {:error, {_, %{status_code: 409}}} -> {:error, :conflict}
          {:error, reason} -> error(reason)
        end
      end
    end)
  end

  defp checksum_header(:md5), do: "ContentMD5"
  defp checksum_header(:sha256), do: "ChecksumSHA256"
  defp checksum_header(:sha512), do: "ChecksumSHA512"

  defp metadata(nil), do: %{}
  defp metadata(id), do: %{"honu-upload-id" => Ecto.UUID.cast!(id)}

  @impl true
  def upload_status(%Blob{} = blob, operation, opts \\ []) do
    id = Ecto.UUID.cast!(operation)

    case head(blob.key, opts) do
      {:ok, headers} ->
        if header(headers, "x-amz-meta-honu-upload-id") == id, do: :owned, else: :conflict

      other ->
        other
    end
  end

  @impl true
  def delete(%Blob{} = blob, opts \\ []) do
    Storage.run(opts, fn ->
      case AWS.S3.delete_object(client(opts), bucket(opts), path_for(blob.key, opts), %{}) do
        {:ok, _, %{status_code: 204}} -> :ok
        {:error, reason} -> error(reason)
      end
    end)
  end

  @impl true
  def exists?(blob_or_key, opts \\ [])
  def exists?(%Blob{key: key}, opts), do: exists?(key, opts)

  def exists?(key, opts) when is_binary(key) do
    case head(key, opts) do
      {:ok, _} -> true
      :missing -> false
      {:error, _} = error -> error
    end
  end

  defp head(key, opts) do
    Storage.run(opts, fn ->
      case AWS.S3.head_object(client(opts), bucket(opts), path_for(key, opts), %{}) do
        {:ok, _, %{status_code: 200, headers: headers}} -> {:ok, headers}
        {:error, {_, %{status_code: 404}}} -> :missing
        {:error, reason} -> error(reason)
      end
    end)
  end

  @impl true
  def read(%Blob{} = blob, opts \\ []) do
    Storage.run(opts, fn ->
      case AWS.S3.get_object(client(opts), bucket(opts), path_for(blob.key, opts)) do
        {:ok, _, %{status_code: 200, body: body}} ->
          with {:ok, _} <- Storage.verify(blob, body) do
            {:ok, body}
          end

        {:error, reason} ->
          error(reason)
      end
    end)
  end

  defp error({_, %{status_code: code}}) when is_integer(code), do: {:error, {:http, code}}
  defp error(%{reason: reason}), do: error(reason)

  defp error(reason)
       when reason in [:timeout, :connect_timeout, :checkout_timeout, :recv_timeout],
       do: {:error, :timeout}

  defp error(_reason), do: {:error, :transport}

  defp header(headers, key) do
    Enum.find_value(headers, fn {name, value} ->
      if String.downcase(name) == key, do: value
    end)
  end

  defp bucket(opts), do: Storage.config!(:s3_bucket, opts)

  def client(opts \\ []) do
    unless Code.ensure_loaded?(AWS.S3) do
      raise """
      Could not find aws dependency.
      Please add :aws to your dependencies:
          {:aws, "~> 1.0"}
      """
    end

    case Storage.config(:s3_client, opts) do
      {:ok, client} when is_struct(client, AWS.Client) ->
        client

      {:ok, module} ->
        module.client()

      :error ->
        AWS.Client.create(
          Storage.config!(:s3_access_key_id, opts),
          Storage.config!(:s3_secret_access_key, opts),
          Storage.config!(:s3_region, opts)
        )
        |> maybe_put_endpoint(opts)
    end
  end

  def path_for(key, opts) do
    case Storage.config(:s3_root_dir, opts) do
      {:ok, dir} -> Path.join([dir, opts[:prefix] || "", key])
      :error -> Path.join(opts[:prefix] || "", key)
    end
  end

  defp maybe_put_endpoint(client, opts) do
    case Storage.config(:s3_endpoint, opts) do
      {:ok, endpoint} -> AWS.Client.put_endpoint(client, endpoint)
      :error -> client
    end
  end
end
