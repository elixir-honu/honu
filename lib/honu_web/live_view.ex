defmodule HonuWeb.LiveView do
  @moduledoc """
  Use LiveView's local uploads with the same changeset as a multipart form.
  The application must include `:phoenix_live_view` to use these helpers.
  """

  alias Phoenix.LiveView
  alias Phoenix.LiveView.Socket
  alias Phoenix.LiveView.UploadEntry

  unless Code.ensure_loaded?(LiveView) do
    @compile {:no_warn_undefined, LiveView}
  end

  @type upload_error ::
          {:upload, atom() | String.t(),
           :invalid | :in_progress | :too_many_files | :unsupported_writer}

  @doc """
  Calls the save function once with the completed files in the form params.

      HonuWeb.LiveView.consume_uploads(socket, User, params, &Accounts.create_user/1)

  Match each `allow_upload/3` name to a Honu attachment on the schema.
  For those fields, Honu ignores browser params and supplies a `Plug.Upload`
  or a list of uploads in selection order. An empty input leaves the
  field out of the params. Other form fields pass through unchanged.

  Call from the submit handler with string keys. LiveView owns the
  temporary files until the save function returns. Call
  `Honu.upload/2` and finish saving in that function.
  Only `{:ok, value}` consumes the entries. Other results, including
  changeset and `Ecto.Multi` errors, leave them available for a retry.

  Returns the save result or `{:error, {:upload, field, reason}}` if an
  upload is invalid, incomplete or unsupported. Only local file writers
  that provide a server-side path are supported.
  """
  @spec consume_uploads(Socket.t(), module(), map(), (map() -> result)) ::
          result | {:error, upload_error()}
        when result: term()
  def consume_uploads(socket, schema, params, save)
      when is_struct(socket, Socket) and is_map(params) and is_function(save, 1) do
    uploads = socket.assigns[:uploads] || %{}

    fields =
      for field <- schema.__honu__(:attachments),
          config = uploads[field] || uploads[Atom.to_string(field)],
          config.allowed? do
        {field, schema.__honu__(:attachment, field).cardinality, config}
      end

    consume_fields(socket, fields, params, save)
  end

  @doc """
  Passes one completed entry to a function as a `Plug.Upload`.

  For example, stage a file from a LiveView progress callback when
  `entry.done?` is true.

      HonuWeb.LiveView.consume_upload(socket, entry, &Honu.upload_blob/1)

  Only `{:ok, value}` consumes the entry. Use the temporary file inside
  the callback and keep the returned blob for later attachment.
  """
  @spec consume_upload(Socket.t(), UploadEntry.t(), (Plug.Upload.t() -> result)) ::
          result | {:error, upload_error()}
        when result: term()
  def consume_upload(socket, entry, save)
      when is_struct(socket, Socket) and is_struct(entry, UploadEntry) and is_function(save, 1) do
    name = entry.upload_config
    config = socket.assigns[:uploads][name]

    if config && entry in config.entries && not entry.cancelled? do
      with :ok <- validate(config, [entry]) do
        consume_file(socket, entry, save)
      end
    else
      {:error, {:upload, name, :invalid}}
    end
  end

  defp consume_fields(_socket, [], params, save), do: save.(params)

  defp consume_fields(socket, [{field, cardinality, config} | rest], params, save) do
    name = Atom.to_string(field)
    params = Map.delete(params, name)
    entries = Enum.reject(config.entries, & &1.cancelled?)

    with :ok <- validate(config, entries) do
      case {cardinality, entries} do
        {_, []} ->
          consume_fields(socket, rest, params, save)

        {:one, [entry]} ->
          consume_file(socket, entry, fn file ->
            consume_fields(socket, rest, Map.put(params, name, file), save)
          end)

        {:one, _} ->
          {:error, {:upload, field, :too_many_files}}

        {:many, entries} ->
          with_files(socket, entries, [], fn files ->
            consume_fields(socket, rest, Map.put(params, name, files), save)
          end)
      end
    end
  end

  defp validate(config, entries) do
    cond do
      config.errors != [] or Enum.any?(entries, &(not &1.valid?)) ->
        {:error, {:upload, config.name, :invalid}}

      config.external && entries != [] ->
        {:error, {:upload, config.name, :unsupported_writer}}

      Enum.any?(entries, &(not &1.done?)) ->
        {:error, {:upload, config.name, :in_progress}}

      true ->
        :ok
    end
  end

  defp with_files(_socket, [], files, save), do: save.(Enum.reverse(files))

  defp with_files(socket, [entry | rest], files, save) do
    consume_file(socket, entry, fn file ->
      with_files(socket, rest, [file | files], save)
    end)
  end

  defp consume_file(socket, entry, save) do
    LiveView.consume_uploaded_entry(socket, entry, fn
      %{path: path} when is_binary(path) ->
        file = %Plug.Upload{
          path: path,
          filename: entry.client_name,
          content_type: entry.client_type
        }

        case save.(file) do
          {:ok, _} = result -> {:ok, result}
          result -> {:postpone, result}
        end

      _ ->
        {:postpone, {:error, {:upload, entry.upload_config, :unsupported_writer}}}
    end)
  end
end
