defmodule Honu.Attachments.Blob do
  use Ecto.Schema
  import Ecto.Changeset

  alias Honu.Upload

  @type t() :: %__MODULE__{
          key: String.t(),
          filename: String.t(),
          content_type: String.t() | nil,
          metadata: map() | nil,
          byte_size: non_neg_integer(),
          checksum: String.t(),
          deleted_at: NaiveDateTime.t() | nil,
          inserted_at: NaiveDateTime.t()
        }

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "honu_blobs" do
    field :key, :string
    field :filename, :string
    field :content_type, :string
    field :metadata, :map
    field :byte_size, :integer
    field :checksum, :string
    field :deleted_at, :naive_datetime

    timestamps()
  end

  @doc false
  def changeset(blob, %{pending_upload: %Upload{} = upload}) do
    blob
    |> cast(%{upload: upload}, [])
    |> change(Map.take(upload, [:filename, :content_type, :byte_size, :metadata]))
    |> validate_required([:filename, :byte_size])
    |> prepare_changes(fn _ ->
      raise ArgumentError,
            "cannot save an unstaged Honu upload. Stage the file before saving the changeset"
    end)
  end

  def changeset(blob, attrs) do
    blob
    |> cast(attrs, [
      :key,
      :filename,
      :byte_size,
      :checksum,
      :content_type,
      :metadata,
      :deleted_at
    ])
    |> validate_required([:key, :filename, :byte_size, :checksum])
    |> unique_constraint(:key)
  end

  @doc "Builds blob attributes from a normalized upload, excluding the source and local path."
  @spec build(Upload.t()) :: map()
  def build(%Upload{} = upload) do
    %{
      key: Honu.SecureRandom.base36(28),
      filename: upload.filename,
      byte_size: upload.byte_size,
      checksum: Honu.Attachments.compute_checksum_in_chunks(upload.path),
      content_type: upload.content_type,
      metadata: upload.metadata
    }
  end
end
