defprotocol Honu.Attachments.AttachmentMap do
  @spec build(t(), atom() | String.t()) :: map() | list()
  def build(struct, attachment_name)
end

defimpl Honu.Attachments.AttachmentMap, for: [Plug.Upload, Honu.Upload] do
  def build(upload, attachment_name) do
    @protocol.build(%{"file" => upload}, attachment_name)
  end
end

defimpl Honu.Attachments.AttachmentMap, for: List do
  def build(struct, attachment_name) do
    Enum.map(struct, &@protocol.build(&1, attachment_name))
  end
end

defimpl Honu.Attachments.AttachmentMap, for: Map do
  alias Honu.Attachments.Blob
  alias Honu.Upload

  def build(%{"file" => file} = attrs, attachment_name) do
    attrs
    |> Map.drop(["id", "file"])
    |> Map.put("name", to_string(attachment_name))
    |> Map.put("blob", blob_params(file))
  end

  def build(%{file: file} = attrs, attachment_name) do
    attrs
    |> Map.drop([:id, :file])
    |> Map.put(:name, to_string(attachment_name))
    |> Map.put(:blob, blob_params(file))
  end

  def build(%{"0" => map} = attrs, attachment_name) when is_map(map) do
    Enum.reduce(attrs, %{}, fn attachment, acc ->
      attachment
      |> build_one_with_index(attachment_name)
      |> Map.merge(acc)
    end)
  end

  def build(%{0 => map} = attrs, attachment_name) when is_map(map) do
    Enum.reduce(attrs, %{}, fn attachment, acc ->
      attachment
      |> build_one_with_index(attachment_name)
      |> Map.merge(acc)
    end)
  end

  def build(%{id: _} = attrs, attachment_name) do
    Map.merge(%{name: to_string(attachment_name)}, attrs)
  end

  def build(%{"id" => _} = attrs, attachment_name) do
    Map.merge(%{"name" => to_string(attachment_name)}, attrs)
  end

  defp blob_params(file) do
    upload = Upload.new(file)
    Map.put(Blob.build(upload), :upload, upload)
  end

  defp build_one_with_index({id, attrs}, attachment_name) when is_map(attrs) do
    attrs
    |> @protocol.build(attachment_name)
    |> then(&Map.put(%{}, id, &1))
  end
end
