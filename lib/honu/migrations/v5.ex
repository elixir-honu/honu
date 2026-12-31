if Code.ensure_loaded?(Ecto.Migration) do
  defmodule Honu.Migrations.V5 do
    @moduledoc false

    alias Honu.Migrations.Catalog

    # The migration runs with the v4 write lock held. Never infer ownership
    # from a runtime default or from the presence of a key in a bucket.
    def migrate(repo, prefix, 5, opts) do
      table = Catalog.qualified(prefix, "honu_blobs")
      total = count(repo, table)
      inventory = inventory!(repo, table, total, opts)
      query(repo, "ALTER TABLE #{table} ADD COLUMN service_name text")
      backfill!(repo, table, total, inventory)
      verify!(table, total, count(repo, table))

      query(repo, """
      ALTER TABLE #{table}
        ALTER COLUMN service_name SET NOT NULL,
        ADD CONSTRAINT honu_service_name_present CHECK (btrim(service_name) <> '')
      """)
    end

    def migrate(repo, prefix, 4, opts) do
      table = Catalog.qualified(prefix, "honu_blobs")

      if count(repo, table) > 0 do
        legacy = name!(opts[:service_name])

        if count(repo, table, "service_name IS DISTINCT FROM $1", [legacy]) > 0 do
          raise Ecto.MigrationError,
                "Cannot downgrade #{table} with blobs outside the legacy service"
        end
      end

      query(repo, "ALTER TABLE #{table} DROP COLUMN service_name")
    end

    defp inventory!(_, _, 0, _), do: :empty

    defp inventory!(repo, table, total, opts) do
      case Keyword.fetch(opts, :service_names) do
        :error ->
          {:single, name!(opts[:service_name])}

        {:ok, mapping} when is_map(mapping) ->
          {ids, names} =
            Enum.map(mapping, fn {id, name} ->
              case Ecto.UUID.dump(id) do
                {:ok, uuid} -> {uuid, name!(name)}
                :error -> raise Ecto.MigrationError, "Expected blob UUIDs in :service_names"
              end
            end)
            |> Enum.unzip()

          unless length(ids) == total and MapSet.size(MapSet.new(ids)) == total and
                   count(repo, table, "id = ANY($1::uuid[])", [ids]) == total do
            raise Ecto.MigrationError,
                  "Expected exactly one :service_names entry per blob in #{table}"
          end

          {:mixed, [ids, names]}

        _ ->
          raise Ecto.MigrationError, "Expected a map of blob UUIDs to names in :service_names"
      end
    end

    defp name!(name) do
      unless is_binary(name) and name != "" and String.trim(name) == name and
               not String.contains?(name, <<0>>) do
        raise Ecto.MigrationError,
              "Specify a reviewed nonempty :service_name or a complete :service_names map for populated tables"
      end

      name
    end

    defp backfill!(_, _, _, :empty), do: :ok

    defp backfill!(repo, table, total, {:single, name}) do
      query(repo, "UPDATE #{table} SET service_name = $1", [name])
      verify!(table, total, count(repo, table, "service_name = $1", [name]))
    end

    defp backfill!(repo, table, total, {:mixed, params}) do
      inventory = "unnest($1::uuid[], $2::text[]) AS inventory(id, name)"

      query(
        repo,
        """
        UPDATE #{table} b SET service_name = inventory.name
        FROM #{inventory} WHERE b.id = inventory.id
        """,
        params
      )

      matched =
        count(
          repo,
          "#{table} b JOIN #{inventory} ON b.id = inventory.id",
          "b.service_name = inventory.name",
          params
        )

      verify!(table, total, matched)
    end

    defp verify!(table, total, actual) when total != actual,
      do: raise(Ecto.MigrationError, "Service backfill failed verification for #{table}")

    defp verify!(_, _, _), do: :ok

    defp count(repo, table, condition \\ "true", params \\ []) do
      [[n]] = query(repo, "SELECT count(*) FROM #{table} WHERE #{condition}", params).rows
      n
    end

    defp query(repo, sql, params \\ []),
      do: repo.query!(sql, params, timeout: :infinity, log: false)
  end
end
