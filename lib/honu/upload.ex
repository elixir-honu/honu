defmodule Honu.Upload do
  @moduledoc """
  A temporary input for a file attachment.

  `declared_content_type` is the type supplied by the source.
  `detected_content_type` comes from the file's bytes and may be `nil`.
  Only the resolved `content_type` goes into the blob.

  The original source and local path are only needed while transferring the
  file. Store the resulting blob for later use.
  """

  alias Honu.Attachments.ContentType
  alias Honu.Uploadable

  @enforce_keys [:source, :path, :filename, :byte_size]
  @derive {Inspect, only: [:filename, :content_type, :byte_size]}
  defstruct [
    :source,
    :path,
    :filename,
    :declared_content_type,
    :detected_content_type,
    :content_type,
    :byte_size,
    :metadata
  ]

  @type t :: %__MODULE__{
          source: Uploadable.t(),
          path: Path.t(),
          filename: String.t(),
          declared_content_type: String.t() | nil,
          detected_content_type: String.t() | nil,
          content_type: String.t(),
          byte_size: non_neg_integer(),
          metadata: map() | nil
        }

  @doc """
  Identifies a Plug upload, trusted file path or custom `Honu.Uploadable`.

  File signatures take precedence over the declared type and filename.
  If all three are unknown, the type is `application/octet-stream`.
  A file signature alone cannot establish that the whole file is valid.

  The built-in detector recognizes PNG, JPEG, GIF, WebP and PDF. Pass
  `:detect` to replace it with a function that receives up to the first
  4 KiB of the file and returns a MIME type or `nil`.

  An existing upload is returned unchanged. Raises if the file is unavailable
  or is not a regular file.
  """
  @spec new(Uploadable.t() | t(), keyword()) :: t()
  def new(source, opts \\ [])

  def new(%__MODULE__{} = upload, _opts), do: upload

  def new(source, opts) do
    opts = Keyword.validate!(opts, [:detect])
    path = Uploadable.path(source)
    stat = File.stat!(path)

    if stat.type != :regular do
      raise ArgumentError, "expected a regular file for upload"
    end

    filename = Uploadable.filename(source)
    declared = Uploadable.content_type(source)
    detected = ContentType.detect!(path, opts)

    %__MODULE__{
      source: source,
      path: path,
      filename: filename,
      declared_content_type: declared,
      detected_content_type: detected,
      content_type: ContentType.resolve(detected, declared, filename),
      byte_size: stat.size
    }
  end
end
