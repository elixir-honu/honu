defmodule HonuTest.ClaimingRepo do
  @moduledoc false

  alias HonuTest.Repo

  def all(query) do
    blobs = Repo.all(query)

    for blob <- blobs do
      blob
      |> Ecto.Changeset.change(
        status: :purging,
        operation_id: Ecto.UUID.generate(),
        expires_at: DateTime.add(DateTime.utc_now(), 300)
      )
      |> Repo.update!()
    end

    blobs
  end

  defdelegate in_transaction?(), to: Repo
  defdelegate query!(sql, params, opts), to: Repo
  defdelegate one!(query), to: Repo
  defdelegate update_all(query, updates), to: Repo
end
