defmodule Honu.Attachments do
  import Ecto.Query, warn: false
  require Logger

  alias Ecto.Changeset
  alias Ecto.Multi
  alias Honu.Attachments.Blob
  alias Honu.Storage
  alias Honu.Upload

  def attached?(%Blob{}), do: true
  def attached?(%Ecto.Association.NotLoaded{}), do: false
  def attached?(nil), do: false

  def attached?(struct) when is_struct(struct) do
    struct
    |> Map.get(:blob)
    |> attached?()
  end

  def attached?(list) when is_list(list) do
    list
    |> Enum.map(&attached?/1)
    |> Enum.all?()
  end

  def get_attachment_by_key!(key, repo) do
    repo.get_by!(Blob, key: key)
  end

  def delete_blob(%Blob{} = blob, repo) do
    Multi.new()
    |> Multi.delete(:record, blob)
    |> Multi.run(:delete_file, fn _repo, %{record: record} ->
      case Storage.config!(:storage).delete(record) do
        :ok -> {:ok, record}
        {:error, _} -> {:error, record}
      end
    end)
    |> repo.transact()
  end

  def compute_checksum_in_chunks(path) do
    File.stream!(path, 5120)
    |> Enum.reduce(:crypto.hash_init(:md5), fn chunk, acc ->
      :crypto.hash_update(acc, chunk)
    end)
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  def attachments_names(attrs, attachments_func)
      when is_map(attrs) and is_function(attachments_func, 0) do
    attachments_names(attrs, attachments_func.())
  end

  def attachments_names(attrs, attachments_list)
      when is_map(attrs) and is_list(attachments_list) do
    Enum.filter(attachments_list, fn x -> (attrs[x] || attrs[Atom.to_string(x)]) != nil end)
  end

  def create_record_with_attachment({record, changeset_func}, attrs, attachments_names)
      when is_function(changeset_func, 2) do
    changeset = changeset_func.(record, attrs)

    Multi.new()
    |> Multi.insert(:record, changeset)
    |> upload_blobs(changeset, attachments_names)
  end

  def update_record_with_attachment({record, changeset_func}, attrs, attachments_names)
      when is_function(changeset_func, 2) do
    changeset = changeset_func.(record, attrs)

    Multi.new()
    |> Multi.update(:record, changeset)
    |> upload_blobs(changeset, attachments_names)
  end

  def delete_record_with_attachment(record, attachments_names) do
    mark_attachments_for_deletion(record, attachments_names)
    |> Multi.prepend(Multi.delete(Multi.new(), :record, record))
  end

  defp upload_blobs(multi, changeset, names) do
    uploads = uploads_by_key(changeset, names)

    Multi.run(multi, :upload, fn _repo, %{record: record} ->
      storage = Storage.config!(:storage)

      record
      |> new_blobs(names, uploads)
      |> Enum.reduce_while([], &put_blob(&1, &2, storage))
      |> case do
        {:error, blob, reason, uploaded} ->
          Logger.error("Honu failed to upload blob #{blob.key}: #{inspect(reason)}")
          undo_uploads(uploaded, storage)
          {:error, record}

        _uploaded ->
          {:ok, record}
      end
    end)
  end

  # Match by key so order doesn't matter.
  defp uploads_by_key(changeset, names) do
    for name <- names,
        attachment <- List.wrap(Changeset.get_change(changeset, name)),
        %Changeset{action: :insert, params: %{"upload" => %Upload{} = upload}} = blob <-
          List.wrap(Changeset.get_change(attachment, :blob)),
        into: %{},
        do: {Changeset.get_field(blob, :key), upload}
  end

  defp new_blobs(record, names, uploads) do
    for name <- names,
        %{blob: %Blob{} = blob} <- List.wrap(Map.fetch!(record, name)),
        upload = Map.get(uploads, blob.key),
        do: {blob, upload}
  end

  defp put_blob({blob, upload}, uploaded, storage) do
    case storage.put(blob, upload, []) do
      {:ok, stored} -> {:cont, [stored | uploaded]}
      {:error, reason} -> {:halt, {:error, blob, reason, uploaded}}
    end
  rescue
    error ->
      undo_uploads(uploaded, storage)
      reraise error, __STACKTRACE__
  end

  # Tide can't find these files after a rollback.
  defp undo_uploads(uploaded, storage) do
    uploaded
    |> Task.async_stream(&delete_upload(&1, storage),
      max_concurrency: 4,
      ordered: false,
      timeout: :infinity
    )
    |> Stream.run()
  end

  defp delete_upload(blob, storage) do
    case storage.delete(blob) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error("Honu could not remove upload #{blob.key}: #{inspect(reason)}")
    end
  rescue
    error -> Logger.error("Honu could not remove upload #{blob.key}: #{Exception.message(error)}")
  end

  defp mark_attachments_for_deletion(record, attachments_names) do
    Enum.reduce(attachments_names, Multi.new(), fn name, multi ->
      Multi.update_all(
        multi,
        {:blob, name},
        get_blobs_query(record, name),
        set: [deleted_at: NaiveDateTime.utc_now()]
      )
    end)
  end

  defp get_blobs_query(record, attachment_name) do
    attachment =
      case Map.get(record, attachment_name) do
        att when is_list(att) -> Enum.map(att, fn x -> x.blob_id end)
        att -> [att.blob_id]
      end

    from(
      b in Blob,
      where: b.id in ^attachment,
      select: b
    )
  end
end
