defmodule Honu.Attachments do
  import Ecto.Query, only: [from: 2]

  alias Honu.Attachments.Blob
  alias Honu.Storage

  @doc false
  def detach(%schema{__meta__: %{state: :loaded}} = attachment, opts)
      when not is_nil(attachment.id) and not is_nil(attachment.record_id) and
             is_binary(attachment.name) and not is_nil(attachment.blob_id) do
    unless match?(%{related: Blob, owner_key: :blob_id}, schema.__schema__(:association, :blob)) do
      raise ArgumentError, "expected a Honu attachment"
    end

    opts = Keyword.validate!(opts, [:repo])
    repo = Storage.config!(:repo, opts)
    source = {Ecto.get_meta(attachment, :source), schema}

    query =
      from a in source,
        prefix: ^Ecto.get_meta(attachment, :prefix),
        where: a.record_id == ^attachment.record_id and a.name == ^attachment.name,
        where: a.id == ^attachment.id and a.blob_id == ^attachment.blob_id,
        select: a

    case repo.delete_all(query) do
      {1, [removed]} -> {:ok, Ecto.put_meta(removed, state: :deleted)}
      {0, _} -> {:error, :stale}
    end
  end

  def detach(_, _), do: raise(ArgumentError, "expected a persisted Honu attachment")

  def compute_checksum_in_chunks(path) do
    File.stream!(path, 5120)
    |> Enum.reduce(:crypto.hash_init(:md5), fn chunk, acc ->
      :crypto.hash_update(acc, chunk)
    end)
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end
end
