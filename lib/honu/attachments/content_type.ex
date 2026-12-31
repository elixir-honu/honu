defmodule Honu.Attachments.ContentType do
  @moduledoc false

  @binary "application/octet-stream"

  def detect!(path, opts) do
    detect = Keyword.get(opts, :detect, &signature/1)

    File.open!(path, [:read, :binary], fn file ->
      case IO.binread(file, 4096) do
        :eof -> nil
        {:error, reason} -> raise File.Error, reason: reason, action: "read", path: path
        header -> media_type(detect.(header))
      end
    end)
  end

  def resolve(detected, declared, filename) do
    detected || media_type(declared) || from_filename(filename)
  end

  defp from_filename(filename) when is_binary(filename), do: MIME.from_path(filename)
  defp from_filename(_), do: @binary

  defp media_type(value) when is_binary(value) do
    case Plug.Conn.Utils.content_type(value) do
      {:ok, "application", "octet-stream", _} -> nil
      {:ok, type, subtype, _} -> type <> "/" <> subtype
      :error -> nil
    end
  end

  defp media_type(_), do: nil

  defp signature(<<"\x89PNG\r\n\x1A\n", _::binary>>), do: "image/png"
  defp signature(<<0xFF, 0xD8, 0xFF, _::binary>>), do: "image/jpeg"
  defp signature(<<"GIF87a", _::binary>>), do: "image/gif"
  defp signature(<<"GIF89a", _::binary>>), do: "image/gif"

  defp signature(
         <<"RIFF", size::little-32, "WEBP", tag::binary-size(4), chunk::little-32, _byte,
           _::binary>>
       )
       when tag in ["VP8 ", "VP8L", "VP8X"] and chunk > 0 and size >= chunk + 12, do: "image/webp"

  defp signature(<<"%PDF-", _::binary>>), do: "application/pdf"
  defp signature(_), do: nil
end
