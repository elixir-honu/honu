defmodule HonuTest.RestoringRepo do
  @moduledoc false

  alias HonuTest.Repo

  # Simulate another caller restoring a blob between the batch read and deletion.
  def all(query) do
    blobs = Repo.all(query)

    for blob <- blobs do
      blob |> Ecto.Changeset.change(deleted_at: nil) |> Repo.update!()
    end

    blobs
  end

  defdelegate transact(fun), to: Repo
  defdelegate delete_all(query), to: Repo
end
