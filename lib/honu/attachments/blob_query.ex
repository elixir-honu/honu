defmodule Honu.Attachments.BlobQuery do
  @moduledoc false

  import Ecto.Query

  alias Honu.Attachments.Blob

  defmacro database_now do
    quote do
      fragment("timezone('UTC', clock_timestamp())")
    end
  end

  defmacro deadline(seconds) do
    quote do
      fragment("? + ? * interval '1 second'", database_now(), type(^unquote(seconds), :integer))
    end
  end

  def attached(repo, nil, key, nil), do: repo.get_by(Blob, key: key, status: :attached)

  def attached(repo, id, key, prefix) do
    repo.get_by(Blob, [id: id, key: key, status: :attached], prefix: prefix)
  end

  def readable(repo, %Blob{id: id, key: key}, prefix) when is_binary(id) and is_binary(key) do
    query =
      from b in Blob,
        where: b.id == ^id and b.key == ^key,
        where:
          b.status == :attached or
            (b.status == :staged and b.expires_at > database_now())

    repo.one(query, prefix: prefix)
  end

  def readable(_repo, _blob, _prefix), do: nil
end
