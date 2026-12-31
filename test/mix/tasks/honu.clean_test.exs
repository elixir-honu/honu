defmodule Mix.Tasks.Honu.CleanTest do
  use ExUnit.Case, async: false

  @tag :tmp_dir
  test "retired clean task preserves files in every environment", %{tmp_dir: directory} do
    File.cd!(directory, fn ->
      files = ~w(storage/honu/dev/attached storage/other/file storage/honu/test/staged)

      for path <- files do
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, path)
      end

      assert ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Honu.Clean.run([]) end) =~ "Honu.Tide"
      for path <- files, do: assert(File.read!(path) == path)
    end)
  end
end
