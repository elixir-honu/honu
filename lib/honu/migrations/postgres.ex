if Code.ensure_loaded?(Ecto.Migration) do
  defmodule Honu.Migrations.Postgres do
    @moduledoc false

    import Ecto.Migration
    require Honu.Migration

    alias Honu.Migrations.Catalog
    alias Honu.Migrations.V3
    alias Honu.Migrations.V4
    alias Honu.Migrations.V5

    @blobs "honu_blobs"

    def install(opts) do
      opts = Keyword.validate!(opts, [:version])
      version = version!(opts[:version])
      {repo, prefix} = context!()

      Honu.Migration.create_blobs_table(timestamp_options(version))

      execute(
        fn ->
          if version in [3, 4, 5], do: V3.install(repo, prefix)
          if version == 5, do: V5.migrate(repo, prefix, 5, [])
          Catalog.mark(repo, prefix, @blobs, version, nil)
        end,
        fn ->
          ensure_removable!(repo, prefix, @blobs, version)
          if version in [3, 4, 5], do: V3.drop_function(repo, prefix)
        end
      )
    end

    def add_table(name, opts) do
      opts = Keyword.validate!(opts, [:version, :parent, :type, :fields, updated_at: true])
      version = version!(opts[:version])
      validate_table!(name, opts[:fields])
      parent = identifier!(opts[:parent])

      type =
        case opts[:type] do
          :id -> :bigint
          :binary_id -> :binary_id
          _ -> raise ArgumentError, "expected parent type :id or :binary_id"
        end

      unless is_boolean(opts[:updated_at]),
        do: raise(ArgumentError, "expected a boolean for :updated_at")

      {repo, prefix} = context!()
      updated_at = if opts[:updated_at], do: :updated_at, else: false

      execute(fn -> expect_version!(repo, prefix, @blobs, version) end, fn -> :ok end)

      create table(name, primary_key: false, prefix: prefix) do
        add(:id, :binary_id, primary_key: true)
        add(:name, :string, null: false)

        if version in [3, 4, 5] do
          add(:blob_id, :binary_id)
        else
          add(
            :blob_id,
            references(@blobs,
              prefix: prefix,
              column: :id,
              type: :binary_id,
              on_delete: :delete_all
            )
          )
        end

        add(
          :record_id,
          references(parent, prefix: prefix, column: :id, type: type, on_delete: :delete_all)
        )

        timestamps(Keyword.put(timestamp_options(version), :updated_at, updated_at))
      end

      create(unique_index(name, [:name, :record_id, :blob_id], prefix: prefix))

      execute(
        fn ->
          if version in [3, 4, 5], do: V3.add_table(repo, prefix, name, opts[:fields])
          Catalog.mark(repo, prefix, name, version, nil)
        end,
        fn -> ensure_removable!(repo, prefix, name, version) end
      )
    end

    def upgrade(opts) do
      opts = Keyword.validate!(opts, [:from, :to, :tables, :service_name, :service_names])
      from = Keyword.fetch!(opts, :from)
      to = version!(opts[:to])
      tables = opts[:tables]
      services = Keyword.take(opts, [:service_name, :service_names])

      cond do
        from == 4 and to == 5 and is_nil(tables) ->
          :ok

        services != [] ->
          raise ArgumentError, "service mappings require from: 4, to: 5"

        from == 3 and to == 4 and is_nil(tables) ->
          :ok

        from in [1, 2] and to in [2, 3] and from < to and is_map(tables) ->
          for {table, fields} <- tables, do: validate_table!(table, fields)

        true ->
          raise ArgumentError,
                "expected an upgrade to version 2 or 3 with a map of tables, from: 3, to: 4 or from: 4, to: 5"
      end

      {repo, prefix} = context!()

      execute(
        fn -> migrate(repo, prefix, tables, from, to, services) end,
        fn -> migrate(repo, prefix, tables, to, from, services) end
      )
    end

    defp migrate(repo, prefix, tables, from, to, services) do
      names =
        if 4 in [from, to] do
          V4.lock_and_discover(repo, prefix)
        else
          names = Map.keys(tables) |> Enum.sort()
          Catalog.verify!(repo, prefix, names)
          if 3 in [from, to], do: V3.lock(repo, prefix, names)
          names
        end

      metadata =
        for table <- [@blobs | names] do
          {version, comment} = Catalog.metadata(repo, prefix, table)
          {table, version, comment}
        end

      case metadata |> Enum.map(&elem(&1, 1)) |> Enum.uniq() do
        [^to] ->
          if to == 3 and from != 4, do: V3.verify!(repo, prefix, tables)

        [^from] ->
          cond do
            5 in [from, to] -> V5.migrate(repo, prefix, to, services)
            4 in [from, to] -> V4.migrate(repo, prefix, to)
            3 in [from, to] -> V3.migrate(repo, prefix, tables, from, to)
            true -> :ok
          end

          Enum.each(metadata, fn {table, _, comment} ->
            Catalog.mark(repo, prefix, table, to, comment)
          end)

        _ ->
          versions =
            Enum.map_join(metadata, ", ", fn {table, version, _} -> "#{table}=#{version}" end)

          raise ArgumentError, "expected Honu version #{from} in #{prefix}, found #{versions}"
      end
    end

    defp context! do
      repo = repo()
      prefix = Catalog.prefix(repo, prefix())

      unless repo.in_transaction?(),
        do: raise(ArgumentError, "Honu migrations require a transaction")

      {repo, prefix}
    end

    defp expect_version!(repo, prefix, table, version) do
      actual = Catalog.version(repo, prefix, table)

      if actual != version do
        raise ArgumentError,
              "expected #{prefix}.#{table} at Honu version #{version}, found #{actual}"
      end
    end

    defp ensure_removable!(repo, prefix, table, version) do
      expect_version!(repo, prefix, table, version)

      name = Catalog.qualified(prefix, table)

      repo.query!("LOCK TABLE #{name} IN ACCESS EXCLUSIVE MODE")

      if repo.query!("SELECT 1 FROM #{name} LIMIT 1").rows != [] do
        raise ArgumentError, "cannot roll back creation of nonempty table #{name}"
      end
    end

    defp timestamp_options(version) when version in [3, 4, 5], do: [type: :utc_datetime_usec]
    defp timestamp_options(2), do: []

    defp version!(version) when version in [2, 3, 4, 5], do: version

    defp version!(version),
      do: raise(ArgumentError, "unsupported Honu target version #{inspect(version)}")

    defp validate_table!(name, fields) do
      identifier!(name)

      unless name != @blobs and is_map(fields) and map_size(fields) > 0 and
               Enum.all?(fields, fn {field, cardinality} ->
                 is_binary(field) and field != "" and cardinality in [:one, :many]
               end) do
        raise ArgumentError, "review #{name} and specify each attachment name with :one or :many"
      end
    end

    defp identifier!(name) when is_binary(name) and byte_size(name) in 1..63 do
      if String.contains?(name, ["\0", "\""]), do: raise(ArgumentError, "invalid Honu table name")
      name
    end

    defp identifier!(_), do: raise(ArgumentError, "expected a PostgreSQL table name")
  end
end
