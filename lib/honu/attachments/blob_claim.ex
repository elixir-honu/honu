defmodule Honu.Attachments.BlobClaim do
  @moduledoc false

  import Ecto.Changeset
  import Ecto.Query, only: [from: 2]
  import Honu.Attachments.BlobQuery, only: [database_now: 0]

  alias Ecto.Changeset
  alias Honu.Attachments.Blob
  alias Honu.Migrations.V3

  def prepare_parent(changeset) do
    if (&lock_children/1) in changeset.prepare do
      changeset
    else
      prepare_changes(changeset, &lock_children/1)
    end
  end

  def prepare_child(changeset) do
    table = Ecto.get_meta(changeset.data, :source)

    changeset
    |> unique_constraint(:blob,
      name: V3.index(table, "singular"),
      message: "has already been replaced"
    )
    |> prepare_changes(&claim/1)
  end

  def prepare_insert(changeset) do
    prepare_changes(changeset, fn child ->
      lock_blobs(child, [child.data.blob])
      claim(child)
    end)
  end

  defp lock_children(%Changeset{data: %schema{}} = changeset) do
    blobs =
      for field <- schema.__honu__(:attachments),
          %Changeset{action: :insert} = child <- List.wrap(get_change(changeset, field)) do
        case child.data.blob do
          %Blob{} = blob ->
            blob

          _ ->
            raise ArgumentError,
                  "cannot save an unstaged Honu upload. Call Honu.upload/1 before saving the changeset"
        end
      end

    lock_blobs(changeset, blobs)
    changeset
  end

  defp lock_blobs(_changeset, []), do: :ok

  defp lock_blobs(changeset, blobs) do
    if Keyword.get(changeset.repo_opts, :on_conflict, :raise) != :raise do
      raise ArgumentError, "cannot use :on_conflict when attaching staged files"
    end

    ids = for blob <- blobs, staged_here?(blob, changeset), do: blob.id

    if ids != [] do
      query =
        from b in Blob,
          where: b.id in ^ids and b.status == :staged,
          order_by: b.id,
          lock: "FOR UPDATE",
          select: b.id

      changeset.repo.all(query, prefix: prefix(changeset))
    end
  end

  defp claim(changeset) do
    blob = changeset.data.blob
    type = Ecto.get_meta(changeset.data, :source)

    with true <- staged_here?(blob, changeset),
         true <- get_field(changeset, :blob_id) == blob.id,
         {1, [attached]} <- attach(changeset, blob, type) do
      changeset = delete_change(changeset, :blob)
      %{changeset | data: %{changeset.data | blob: attached}}
    else
      _ -> add_error(changeset, :blob, "is no longer available", validation: :claim)
    end
  end

  defp staged_here?(%Blob{status: :staged} = blob, changeset) do
    repo = changeset.repo

    Ecto.get_meta(blob, :prefix) == prefix(changeset) and
      Ecto.get_meta(blob, :context) == {:honu, repo, repo.get_dynamic_repo()}
  end

  defp staged_here?(_, _), do: false

  defp prefix(changeset) do
    Keyword.get(changeset.repo_opts, :prefix, Ecto.get_meta(changeset.data, :prefix))
  end

  defp attach(changeset, blob, type) do
    query =
      from b in Blob,
        where: b.id == ^blob.id and b.key == ^blob.key,
        where: b.status == :staged and b.expires_at > database_now(),
        update: [
          set: [
            status: :attached,
            attachment_type: ^type,
            expires_at: nil,
            updated_at: database_now()
          ]
        ],
        select: b

    changeset.repo.update_all(query, [], prefix: prefix(changeset))
  end
end
