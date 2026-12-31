if Code.ensure_loaded?(Ecto.Migration) do
  defmodule Honu.Migrations.V4 do
    @moduledoc false

    alias Honu.Migrations.Catalog

    @hex "^[0-9a-f]{32}$"
    # A 16-byte digest has two padding characters and only two bits in its last digit.
    @md5 "^md5-[A-Za-z0-9+/]{21}[AQgw]==$"

    def lock_and_discover(repo, prefix) do
      table = Catalog.qualified(prefix, "honu_blobs")
      repo.query!("LOCK TABLE #{table} IN SHARE ROW EXCLUSIVE MODE", [], timeout: :infinity)
      Catalog.attachment_tables!(repo, prefix)
    end

    def migrate(repo, prefix, 4) do
      table = Catalog.qualified(prefix, "honu_blobs")
      {total, invalid} = counts(repo, table, "#{@hex}|#{@md5}")

      if invalid > 0 do
        raise Ecto.MigrationError,
              "Cannot upgrade Honu from version 3 to 4. Found #{invalid} invalid " <>
                "#{plural(invalid, "checksum")} in #{table}. Expected lowercase MD5 hex " <>
                "or md5-<base64_digest>. No rows changed."
      end

      repo.query!(
        """
        UPDATE #{table}
        SET checksum = 'md5-' || encode(decode(checksum, 'hex'), 'base64')
        WHERE checksum COLLATE "C" ~ $1
        """,
        [@hex],
        timeout: :infinity
      )

      verify!(repo, table, total, @md5)
    end

    def migrate(repo, prefix, 3) do
      table = Catalog.qualified(prefix, "honu_blobs")
      {total, invalid} = counts(repo, table, @md5)

      if invalid > 0 do
        raise Ecto.MigrationError,
              "Cannot downgrade Honu from version 4 to 3. Found #{invalid} #{plural(invalid, "blob")} " <>
                "in #{table} without a valid md5-<base64_digest> checksum. No rows changed. " <>
                "Repair invalid checksums or recompute MD5 from the original files before retrying. " <>
                "Honu does not rehash files automatically."
      end

      repo.query!(
        """
        UPDATE #{table}
        SET checksum = encode(decode(substr(checksum, 5), 'base64'), 'hex')
        """,
        [],
        timeout: :infinity
      )

      verify!(repo, table, total, @hex)
    end

    defp plural(1, noun), do: noun
    defp plural(_, noun), do: noun <> "s"

    defp counts(repo, table, format) do
      sql = """
      SELECT count(*), count(*) FILTER (WHERE checksum IS NULL OR checksum COLLATE "C" !~ $1)
      FROM #{table}
      """

      [[total, invalid]] = repo.query!(sql, [format], timeout: :infinity).rows
      {total, invalid}
    end

    defp verify!(repo, table, total, format) do
      unless counts(repo, table, format) == {total, 0} do
        raise Ecto.MigrationError, "Checksum conversion failed verification for #{table}"
      end
    end
  end
end
