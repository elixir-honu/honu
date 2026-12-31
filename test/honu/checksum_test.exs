defmodule Honu.ChecksumTest do
  use ExUnit.Case, async: true

  alias Honu.Checksum

  @tag :tmp_dir
  test "files and iodata agree for empty, small and multi-chunk inputs", %{tmp_dir: dir} do
    path = Path.join(dir, "upload")

    for bytes <- [[], ["he", ["llo"]], [:binary.copy(<<0, 255>>, 65_536), "tail"]] do
      File.write!(path, bytes)

      for algorithm <- [:md5, :sha256, :sha512] do
        digest = :crypto.hash(algorithm, bytes)
        base64 = Base.encode64(digest)
        stored = Checksum.file(path, algorithm)
        assert stored == "#{algorithm}-#{base64}"

        assert {:ok, %Checksum{algorithm: ^algorithm, digest: ^digest, base64: ^base64}} =
                 Checksum.verify(stored, bytes)

        assert {:error, :checksum_mismatch} = Checksum.verify(stored, [bytes, "!"])
      end
    end
  end

  test "rejects legacy, unsupported, truncated and noncanonical checksums" do
    for stored <- [
          nil,
          "5d41402abc4b2a76b9719d911017c592",
          "unknown-XUFAKrxLKna5cZ2REBfFkg==",
          "MD5-XUFAKrxLKna5cZ2REBfFkg==",
          "sha256-XUFAKrxLKna5cZ2REBfFkg==",
          "md5-XUFAKrxLKna5cZ2REBfFkg",
          "md5-XUFAKrxLKna5cZ2REBfFkh==",
          "md5-XUFAKrxLKna5cZ2REBfFkg!!",
          "md5-" <> Base.encode64(:binary.copy("a", 17))
        ] do
      assert {:error, :checksum_mismatch} = Checksum.parse(stored)
    end
  end
end
