defprotocol Honu.Uploadable do
  @moduledoc """
  Describes a local file that Honu can normalize into a `Honu.Upload`.

  Implement this protocol for custom file sources. The file at `path/1` must
  remain readable during the upload and contain the bytes returned by
  `contents/1`. Only pass filesystem paths from trusted application code.
  """

  @spec contents(t()) :: {:ok, iodata()} | {:error, String.t()}
  def contents(source)

  @spec filename(t()) :: String.t()
  def filename(source)

  @spec content_type(t()) :: String.t() | nil
  def content_type(source)

  @spec path(t()) :: Path.t()
  def path(source)
end

defimpl Honu.Uploadable, for: Plug.Upload do
  def filename(upload), do: upload.filename
  def content_type(upload), do: upload.content_type
  def path(upload), do: upload.path
  def contents(upload), do: Honu.Uploadable.contents(upload.path)
end

defimpl Honu.Uploadable, for: BitString do
  def filename(file), do: Path.basename(file)
  def content_type(file), do: MIME.from_path(file)
  def path(file), do: Path.expand(file)

  def contents(file) do
    case File.read(file) do
      {:ok, contents} -> {:ok, contents}
      {:error, reason} -> {:error, "Could not read path: #{reason}"}
    end
  end
end
