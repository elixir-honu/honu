defmodule Honu do
  @moduledoc "File attachments for Ecto schemas."

  @doc """
  Appends a stored blob to a collection without loading its existing rows.
  Returns a child changeset for insertion.

      book
      |> Honu.build_attachment(:pages, blob, page_number: 3)
      |> Repo.insert()

  The parent and blob must already be saved. Honu sets the association name,
  owner and blob. The attachment schema validates the remaining attributes.
  To replace a single attachment, preload it and use
  `Honu.Changeset.put_attachment/3` on the parent changeset.
  """
  defdelegate build_attachment(record, field, blob, attrs \\ []), to: Honu.Changeset
end
