defmodule Honu.Checksum do
  @moduledoc """
  Blob checksums use a lowercase algorithm name, a hyphen and the padded
  Base64 digest. The configured algorithm applies only to new uploads.
  Storage adapters must verify existing bytes with the stored algorithm.
  """

  @algorithms [:md5, :sha256, :sha512]
  @type algorithm :: :md5 | :sha256 | :sha512
  @type t :: %__MODULE__{algorithm: algorithm(), digest: binary(), base64: String.t()}
  @enforce_keys [:algorithm, :digest, :base64]
  defstruct @enforce_keys

  @doc false
  def algorithm!(opts \\ []) do
    algorithm =
      Keyword.get_lazy(opts, :checksum_algorithm, fn ->
        Application.get_env(:honu, Honu.Storage, []) |> Keyword.get(:checksum_algorithm, :sha256)
      end)

    unless algorithm in @algorithms do
      raise ArgumentError,
            "expected :checksum_algorithm to be :md5, :sha256 or :sha512, got: #{inspect(algorithm)}"
    end

    algorithm
  end

  @doc "Computes the stored checksum of a file without loading it into memory."
  @spec file(Path.t(), algorithm()) :: String.t()
  def file(path, algorithm) when algorithm in @algorithms do
    digest =
      path
      |> File.stream!(64 * 1024)
      |> Enum.reduce(:crypto.hash_init(algorithm), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()

    Atom.to_string(algorithm) <> "-" <> Base.encode64(digest)
  end

  @doc "Parses a stored checksum and rejects unknown algorithms and noncanonical digests."
  @spec parse(String.t()) :: {:ok, t()} | {:error, :checksum_mismatch}
  def parse("md5-" <> encoded), do: decode(:md5, encoded, 16)
  def parse("sha256-" <> encoded), do: decode(:sha256, encoded, 32)
  def parse("sha512-" <> encoded), do: decode(:sha512, encoded, 64)
  def parse(_), do: {:error, :checksum_mismatch}

  defp decode(algorithm, encoded, size) do
    with true <- byte_size(encoded) == 4 * div(size + 2, 3),
         {:ok, digest} when byte_size(digest) == size <- Base.decode64(encoded),
         ^encoded <- Base.encode64(digest) do
      {:ok, %__MODULE__{algorithm: algorithm, digest: digest, base64: encoded}}
    else
      _ -> {:error, :checksum_mismatch}
    end
  end

  @doc "Verifies the bytes and returns the parsed checksum for use in upload headers."
  @spec verify(String.t(), iodata()) :: {:ok, t()} | {:error, :checksum_mismatch}
  def verify(stored, bytes) do
    with {:ok, checksum} <- parse(stored),
         true <- :crypto.hash(checksum.algorithm, bytes) == checksum.digest do
      {:ok, checksum}
    else
      _ -> {:error, :checksum_mismatch}
    end
  end
end
