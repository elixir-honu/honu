defmodule Honu.Changeset do
  @moduledoc """
  Cast attachments from form params or assign files from trusted code.

      import Ecto.Changeset
      import Honu.Changeset

      user
      |> cast(params, [:username])
      |> cast_attachment(:avatar, required: true, require_detected_type: true)

  Honu identifies new files when it builds a `Honu.Upload`. A strict field
  requires a recognized file signature. Applications decide which types
  they accept.

  A new file stays local until staged. A pending upload cannot be saved directly.
  """

  import Ecto.Changeset

  alias Ecto.Changeset
  alias Honu.Attachments.Blob
  alias Honu.Attachments.BlobClaim
  alias Honu.Attachments.Params
  alias Honu.Storage.Service
  alias Honu.Upload

  @doc """
  Casts a declared attachment from the parent changeset's params.

  Accepts a Plug upload or a map with a file and child fields. Collections
  accept lists and indexed maps. Use an existing attachment ID to edit its
  fields. A new file replaces that row. Omit the field to leave it alone,
  even when the form includes sort or drop controls. Submit an empty list
  or indexed map to remove all entries.

  Preload the association before replacing it on a saved record. If the
  child changeset requires the blob, preload it too, for example with
  `Repo.preload(book, pages: :blob)`.

  The related schema's `changeset/2` validates each child. Override it with
  `:with`. Use `:required` to require at least one attachment.

  Set `:require_detected_type` to `true` to reject new files identified only
  by their declared type or filename. Pass `:detect` to replace the signature
  detector as described in `Honu.Upload.new/2`. Existing rows can be reordered
  or edited without reading their files.
  """
  @spec cast_attachment(Changeset.t(), atom(), keyword()) :: Changeset.t()
  def cast_attachment(%Changeset{} = changeset, field, opts \\ []) do
    association = attachment!(changeset.data, field)

    case Map.fetch(changeset.params || %{}, Atom.to_string(field)) do
      {:ok, input} ->
        assign(changeset, association, input, :cast, opts)

      :error ->
        cast_assoc(
          changeset,
          field,
          Keyword.drop(opts, [:sort_param, :drop_param, :detect, :require_detected_type])
        )
    end
  end

  @doc """
  Sets the desired attachments from trusted application data.

  Accepts file paths, uploadable sources, normalized uploads and staged
  blobs returned by `Honu.upload_blob/2`.
  Use a map with a `:file` key to include child fields. Keep existing rows by
  including them in the list. Clear a single attachment with `nil` or a list
  with `[]`. Preload the association before replacing it on a saved record.

  Accepts the same `:detect` and `:require_detected_type` options as
  `cast_attachment/3`. Staged blobs only have a resolved type, so they cannot
  satisfy a new assignment that requires detection.
  """
  @spec put_attachment(Changeset.t(), atom(), term(), keyword()) :: Changeset.t()
  def put_attachment(%Changeset{} = changeset, field, value, opts \\ []) do
    opts = Keyword.validate!(opts, [:detect, :require_detected_type])
    assign(changeset, attachment!(changeset.data, field), value, :put, opts)
  end

  @doc false
  def upload(changeset, opts \\ [])
  def upload(%Changeset{valid?: false} = changeset, _opts), do: changeset

  def upload(%Changeset{data: %schema{} = parent} = changeset, opts) do
    opts = Keyword.put_new(opts, :prefix, Ecto.get_meta(parent, :prefix))

    fields =
      for field <- schema.__honu__(:attachments),
          children = get_change(changeset, field),
          Enum.any?(List.wrap(children), &pending?/1),
          do: {field, children}

    stage_batch(changeset, fields, opts)
  end

  defp stage_batch(changeset, [], _opts), do: changeset

  defp stage_batch(changeset, fields, opts) do
    registry = Service.registry()
    {fallback, opts} = Keyword.pop(opts, :service, registry.default)
    record = apply_changes(changeset)

    # Report every unavailable field before reserving any keys.
    {batch, checked} =
      Enum.map_reduce(fields, changeset, fn {field, children}, parent ->
        name = service_name(record, field, fallback)

        case Service.for_upload(registry, name) do
          {:ok, service} ->
            {{field, children, service}, parent}

          {:error, {reason, _}} ->
            {nil,
             add_error(parent, field, "storage service unavailable",
               validation: :upload,
               reason: reason
             )}
        end
      end)

    if checked.valid? do
      Enum.reduce_while(batch, checked, fn {field, children, service}, parent ->
        stage_children(parent, field, children, opts, service)
      end)
    else
      checked
    end
  end

  defp service_name(%schema{} = record, field, fallback) do
    case schema.__honu__(:service, field) do
      nil -> fallback
      fun when is_function(fun, 1) -> fun.(record)
      name -> name
    end
  end

  defp pending?(%Changeset{action: action} = child) when action in [:insert, :update] do
    match?(%Changeset{params: %{"upload" => %Upload{}}}, get_change(child, :blob))
  end

  defp pending?(_), do: false

  defp stage_children(parent, field, children, opts, service) do
    {staged, failed?} =
      Enum.map_reduce(List.wrap(children), false, fn
        child, true -> {child, true}
        child, false -> stage_child(child, opts, service)
      end)

    value = if is_list(children), do: staged, else: hd(staged)
    parent = %{parent | changes: Map.put(parent.changes, field, value)}

    if failed? do
      {:halt, add_error(parent, field, "could not upload file", validation: :upload)}
    else
      {:cont, parent}
    end
  end

  defp stage_child(%Changeset{action: action} = child, opts, service)
       when action in [:insert, :update] do
    case get_change(child, :blob) do
      %Changeset{params: %{"upload" => %Upload{} = upload}} = pending ->
        upload = %{
          upload
          | filename: get_field(pending, :filename),
            metadata: get_field(pending, :metadata)
        }

        case Blob.upload(upload, opts, service) do
          {:ok, blob} ->
            child = delete_change(child, :blob)
            data = %{child.data | blob: blob, blob_id: blob.id}
            child = %{child | data: data, params: Map.delete(child.params || %{}, "blob")}
            {BlobClaim.prepare_child(child), false}

          {:error, _} ->
            {child, true}
        end

      _ ->
        {child, false}
    end
  end

  defp stage_child(child, _opts, _service), do: {child, false}

  @doc false
  def build_attachment(record, field, %Blob{} = blob, attrs) do
    association = collection!(record, field)

    unless Ecto.get_meta(record, :state) == :loaded and
             Map.fetch!(record, association.owner_key) != nil do
      raise ArgumentError, "expected a persisted parent"
    end

    unless Ecto.get_meta(blob, :state) == :loaded and blob.id != nil do
      raise ArgumentError, "expected a persisted blob"
    end

    if blob.deleted_at, do: raise(ArgumentError, "cannot attach a deleted blob")

    record
    |> Ecto.build_assoc(field, blob: blob, blob_id: blob.id)
    |> Ecto.put_meta(prefix: Ecto.get_meta(record, :prefix))
    |> child_changeset(Params.child_attrs!(attrs), association, default_callback(association))
    |> BlobClaim.prepare_insert()
  end

  defp attachment!(%schema{}, field) do
    association = function_exported?(schema, :__honu__, 2) && schema.__honu__(:attachment, field)

    association ||
      raise ArgumentError, "#{inspect(field)} is not a Honu attachment on #{inspect(schema)}"
  end

  defp collection!(record, field) do
    case attachment!(record, field) do
      %{cardinality: :many} = association -> association
      _ -> raise ArgumentError, "expected a collection of attachments, got: #{inspect(field)}"
    end
  end

  defp default_callback(%{related: related}), do: &related.changeset/2

  defp assign(changeset, association, value, mode, opts) do
    field = association.field

    {strict?, opts} = Keyword.pop(opts, :require_detected_type, false)
    {upload_opts, opts} = Keyword.split(opts, [:detect])

    case Params.prepare(changeset.data, association, value, mode, upload_opts) do
      {:ok, input} ->
        params = Map.put(changeset.params || %{}, Atom.to_string(field), input)
        callback = Keyword.get(opts, :with, default_callback(association))
        opts = Keyword.put(opts, :with, child_callback(association, callback))

        result = cast_assoc(%{changeset | params: params}, field, opts)
        result = BlobClaim.prepare_parent(%{result | params: changeset.params})
        if strict?, do: require_detected_type(result, field), else: result

      :error ->
        message = Keyword.get(opts, :invalid_message, "is invalid")
        add_error(changeset, field, message, validation: :attachment)
    end
  end

  defp child_callback(association, callback) when is_function(callback, 3) do
    fn attachment, params, index ->
      child_changeset(attachment, params, association, &callback.(&1, &2, index))
    end
  end

  defp child_callback(association, callback) when is_function(callback, 2) do
    &child_changeset(&1, &2, association, callback)
  end

  defp child_changeset(attachment, params, association, callback) do
    fixed = for {key, value} <- association.where, not is_tuple(value), do: {key, value}
    attachment = struct!(attachment, fixed)
    params = Map.drop(params, Enum.map(fixed, fn {key, _} -> Atom.to_string(key) end))
    {file, attrs} = Map.pop(params, "file")

    case file do
      %Upload{} = upload ->
        blob_params = %{pending_upload: upload}
        child = callback.(attachment, Map.put(attrs, "blob", blob_params))

        if get_change(child, :blob) do
          child
        else
          put_assoc(child, :blob, Blob.changeset(%Blob{}, blob_params))
        end

      %Blob{} = blob ->
        callback.(%{attachment | blob_id: blob.id, blob: blob}, attrs)
        |> BlobClaim.prepare_child()

      nil ->
        callback.(attachment, attrs)
    end
  end

  defp require_detected_type(changeset, field) do
    validate_change(changeset, field, fn field, children ->
      if Enum.all?(List.wrap(children), &identified?/1) do
        []
      else
        [
          {field,
           {"could not identify the file type from its contents",
            validation: :require_detected_type}}
        ]
      end
    end)
  end

  defp identified?(%Changeset{action: :insert} = child) do
    case get_change(child, :blob) do
      %Changeset{params: %{"upload" => %Upload{detected_content_type: type}}} -> is_binary(type)
      _ -> false
    end
  end

  defp identified?(_), do: true
end
