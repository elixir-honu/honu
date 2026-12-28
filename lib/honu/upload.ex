defmodule Honu.Upload do
  @moduledoc """
  A temporary input for a file attachment.

  The original source and local path are only needed while transferring the
  file. Store the resulting blob for later use. A Plug upload's filename and
  content type come from the client and still require validation.
  """

  alias Honu.Uploadable

  @enforce_keys [:source, :path, :filename, :byte_size]
  @derive {Inspect, only: [:filename, :content_type, :byte_size]}
  defstruct [:source, :path, :filename, :content_type, :byte_size, :metadata]

  @type t :: %__MODULE__{
          source: Uploadable.t(),
          path: Path.t(),
          filename: String.t(),
          content_type: String.t() | nil,
          byte_size: non_neg_integer(),
          metadata: map() | nil
        }

  @doc """
  Normalizes an uploadable source without reading the file contents.

  Accepts a `Plug.Upload`, a trusted file path or a custom `Honu.Uploadable`.
  Raises if the file is unavailable or is not a regular file.
  """
  @spec new(Uploadable.t() | t()) :: t()
  def new(%__MODULE__{} = upload), do: upload

  def new(source) do
    path = Uploadable.path(source)
    stat = File.stat!(path)

    if stat.type != :regular do
      raise ArgumentError, "expected a regular file for upload"
    end

    %__MODULE__{
      source: source,
      path: path,
      filename: Uploadable.filename(source),
      content_type: Uploadable.content_type(source),
      byte_size: stat.size
    }
  end
end
