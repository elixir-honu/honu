defmodule Honu.Storage.Service do
  @moduledoc false

  alias Honu.Storage
  alias Honu.Storage.Disk
  alias Honu.Storage.S3

  @derive {Inspect, only: [:name, :adapter, :web_adapter]}
  defstruct [:name, :adapter, :web_adapter, :opts]

  @shared [:repo, :checksum_algorithm, :services, :default_service]

  # Resolve names against trusted configuration. Stored strings must never
  # be converted into atoms or treated as adapter module names.
  def registry do
    config = Application.fetch_env!(:honu, Storage)

    case Keyword.fetch(config, :services) do
      :error ->
        if Keyword.has_key?(config, :default_service),
          do: raise(ArgumentError, "configure :services when using :default_service")

        {adapter, opts} = Keyword.pop!(config, :storage)
        web = Application.get_env(:honu, HonuWeb.Storage, [])[:storage]
        entry = [adapter: adapter, web_adapter: web] ++ Keyword.drop(opts, @shared)
        %{default: "default", entries: %{"default" => entry}}

      {:ok, services} ->
        if Keyword.drop(config, @shared) != [] do
          raise ArgumentError, "move flat Honu storage settings into named services"
        end

        unless Keyword.keyword?(services) and services != [] do
          raise ArgumentError, "expected :services to be a nonempty keyword list"
        end

        entries = Map.new(services, fn {key, entry} -> {name!(key), entry} end)

        if map_size(entries) != length(services),
          do: raise(ArgumentError, "duplicate Honu service name")

        default = name!(config[:default_service])
        %{default: default, entries: entries}
    end
  end

  def name!(value) when is_atom(value) and value not in [nil, true, false],
    do: name!(Atom.to_string(value))

  def name!(value) when is_binary(value) do
    if value == "" or String.trim(value) != value or String.contains?(value, <<0>>),
      do: raise(ArgumentError, "expected a nonempty Honu service name")

    value
  end

  def name!(_), do: raise(ArgumentError, "expected a Honu service name")

  def for_upload(registry, name) do
    unless Map.has_key?(registry.entries, registry.default),
      do: raise(ArgumentError, "unknown Honu :default_service")

    fetch(registry, name!(name))
  end

  def fetch(%{entries: entries}, name) when is_binary(name) do
    case Map.fetch(entries, name) do
      :error -> {:error, {:unknown_service, name}}
      {:ok, entry} -> build(name, entry)
    end
  end

  defp build(name, opts) do
    unless Keyword.keyword?(opts) and map_size(Map.new(opts)) == length(opts),
      do: raise(ArgumentError)

    {adapter, opts} = Keyword.pop!(opts, :adapter)
    {web, opts} = Keyword.pop(opts, :web_adapter)
    web = web || default_web(adapter)

    if valid_adapter?(adapter) and valid_web?(web) and valid_settings?(adapter, opts) do
      Storage.timeout!(opts)
      {:ok, %__MODULE__{name: name, adapter: adapter, web_adapter: web, opts: opts}}
    else
      {:error, {:invalid_service, name}}
    end
  rescue
    _ in [ArgumentError, KeyError] -> {:error, {:invalid_service, name}}
  end

  defp default_web(Disk), do: HonuWeb.Storage.Disk
  defp default_web(S3), do: HonuWeb.Storage.S3
  defp default_web(_), do: nil

  defp valid_adapter?(adapter) do
    is_atom(adapter) and Code.ensure_loaded?(adapter) and
      Enum.all?([put: 3, read: 2, delete: 2, exists?: 2], fn {fun, arity} ->
        function_exported?(adapter, fun, arity)
      end)
  end

  defp valid_web?(nil), do: true

  defp valid_web?(web) do
    is_atom(web) and Code.ensure_loaded?(web) and
      function_exported?(web, :url, 3)
  end

  defp valid_settings?(Disk, opts),
    do: present?(opts[:root_dir]) and is_binary(Keyword.get(opts, :prefix, ""))

  defp valid_settings?(S3, opts) do
    present?(opts[:s3_bucket]) and Code.ensure_loaded?(AWS.S3) and
      is_binary(Keyword.get(opts, :prefix, "")) and is_binary(Keyword.get(opts, :s3_root_dir, "")) and
      valid_client?(Keyword.fetch(opts, :s3_client), opts)
  end

  defp valid_settings?(_, _opts), do: true

  defp valid_client?(:error, opts) do
    Enum.all?([:s3_access_key_id, :s3_secret_access_key, :s3_region], &present?(opts[&1]))
  end

  defp valid_client?({:ok, module}, _) when is_atom(module),
    do: Code.ensure_loaded?(module) and function_exported?(module, :client, 0)

  defp valid_client?({:ok, client}, _), do: is_struct(client, AWS.Client)

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  def runtime_opts!(opts) do
    unless Keyword.keyword?(opts) and Keyword.drop(opts, [:timeout]) == [] do
      raise ArgumentError,
            "only :timeout may be supplied in :storage_opts. Configure a named service for the storage location"
    end

    Storage.timeout!(opts)
    opts
  end

  def pass_adapter(%{entries: entries}) when map_size(entries) > 1, do: :mixed

  def pass_adapter(registry) do
    [name] = Map.keys(registry.entries)

    case fetch(registry, name) do
      {:ok, service} -> service.adapter
      _ -> :unavailable
    end
  end
end
