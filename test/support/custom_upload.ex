defmodule HonuTest.CustomUpload do
  @moduledoc false
  defstruct [:file, :name]
end

defimpl Honu.Uploadable, for: HonuTest.CustomUpload do
  def path(source), do: source.file
  def filename(source), do: source.name
  def content_type(_source), do: "image/png"

  def contents(source) do
    send(self(), {:read_upload, source.name})
    File.read(source.file)
  end
end
