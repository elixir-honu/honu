defmodule Honu.Attachments.Params do
  @moduledoc false

  alias Honu.Attachments.Blob
  alias Honu.Upload

  @reserved ~w(name service service_name record record_id blob blob_id key path upload pending_upload attachment_type
               checksum byte_size filename content_type declared_content_type detected_content_type metadata)

  def prepare(parent, association, value, mode, upload_opts) do
    current = Map.fetch!(parent, association.field)

    if Ecto.get_meta(parent, :state) == :loaded and not Ecto.assoc_loaded?(current) do
      raise "Please preload #{inspect(association.field)} before replacing attachments"
    end

    input = %{related: association.related, mode: mode, upload_opts: upload_opts}
    ids = for %{id: id} <- List.wrap(current), into: MapSet.new(), do: id

    case {association.cardinality, value} do
      {:one, nil} ->
        {:ok, nil}

      {:one, value} ->
        with {:ok, params} <- row(value, input, ids),
             do: {:ok, for_cast(params)}

      {:many, values} ->
        collection(values, input, ids)
    end
  end

  def child_attrs!(attrs) do
    params = attrs |> Map.new() |> stringify_keys()

    case Enum.find(["id", "file" | @reserved], &Map.has_key?(params, &1)) do
      nil -> params
      key -> raise ArgumentError, "cannot set #{key} on an attachment"
    end
  end

  defp collection(list, input, ids) when is_list(list) do
    list
    |> Enum.with_index(fn value, index -> {Integer.to_string(index), value} end)
    |> rows(input, ids)
  end

  defp collection(map, input, ids) when is_map(map) and not is_struct(map) do
    if Enum.all?(Map.keys(map), &index?/1), do: rows(map, input, ids), else: :error
  end

  defp collection(_, _, _), do: :error

  defp index?(key) when is_integer(key), do: key >= 0
  defp index?(key) when is_binary(key), do: key =~ ~r/\A[0-9]+\z/
  defp index?(_), do: false

  defp rows(values, input, ids) do
    values
    |> Enum.reduce_while({%{}, ids}, fn {index, value}, {acc, remaining} ->
      case row(value, input, remaining) do
        {:ok, params} ->
          {:cont, {Map.put(acc, index, for_cast(params)), MapSet.delete(remaining, params["id"])}}

        :error ->
          {:halt, :error}
      end
    end)
    |> case do
      :error -> :error
      {rows, _} -> {:ok, rows}
    end
  end

  defp for_cast(%{"file" => _} = params), do: Map.delete(params, "id")
  defp for_cast(params), do: params

  defp row(%related{id: id}, %{related: related, mode: :put} = input, ids),
    do: row(%{"id" => id}, input, ids)

  defp row(attrs, input, ids) when is_map(attrs) and not is_struct(attrs) do
    params = stringify_keys(attrs)
    id = params["id"]

    cond do
      Enum.any?(@reserved, &Map.has_key?(params, &1)) -> :error
      id != nil and not MapSet.member?(ids, id) -> :error
      Map.has_key?(params, "file") -> file(params["file"], params, input)
      id != nil -> {:ok, params}
      true -> :error
    end
  end

  defp row(value, input, _ids), do: file(value, %{}, input)

  defp file(%Plug.Upload{path: path} = file, attrs, input) when is_binary(path),
    do: new_upload(file, attrs, input.upload_opts)

  defp file(%Plug.Upload{}, _, _), do: :error

  defp file(%Blob{} = blob, attrs, %{mode: :put}) do
    if Ecto.get_meta(blob, :state) == :loaded and not is_nil(blob.id) and is_nil(blob.deleted_at) do
      {:ok, Map.put(attrs, "file", blob)}
    else
      :error
    end
  end

  defp file(value, attrs, %{mode: :put} = input) when is_binary(value) or is_struct(value),
    do: new_upload(value, attrs, input.upload_opts)

  defp file(_, _, _), do: :error

  defp new_upload(source, attrs, opts) do
    {:ok, Map.put(attrs, "file", Upload.new(source, opts))}
  rescue
    _error in [File.Error, ArgumentError, Protocol.UndefinedError] -> :error
  end

  defp stringify_keys(attrs) do
    Map.new(attrs, fn {key, value} -> {to_string(key), value} end)
  end
end
