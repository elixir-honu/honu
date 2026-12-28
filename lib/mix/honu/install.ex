defmodule Mix.Honu.Install do
  @moduledoc false

  @config "config/config.exs"
  @formatter ".formatter.exs"
  @ignore ".gitignore"

  def changes(repo) do
    storage(repo) ++ formatter()
  end

  defp storage(repo) do
    settings = """
    if config_env() in [:dev, :test] do
      config :honu, Honu.Storage,
        repo: #{inspect(repo)},
        storage: Honu.Storage.Disk,
        root_dir: "storage/honu/\#{config_env()}"
    end
    """

    source = read(@config, "import Config\n")

    cond do
      Enum.any?(Path.wildcard("config/**/*.exs"), &(File.read!(&1) =~ "Honu.Storage")) ->
        Mix.shell().info("Keeping existing Honu.Storage configuration.")
        []

      line = config_import(source) ->
        {head, tail} = source |> String.split("\n") |> Enum.split(line)
        suffix = Enum.join(tail, "\n")
        blank = if suffix == "" or String.starts_with?(suffix, "\n"), do: "", else: "\n"
        config = Enum.join(head, "\n") <> "\n\n" <> settings <> blank <> suffix
        [{@config, config, settings} | ignore_uploads()]

      true ->
        Mix.shell().info("Review #{@config} and add the storage settings manually.\n#{settings}")
        []
    end
  end

  defp config_import(source) do
    case Code.string_to_quoted(source) do
      {:ok, {:__block__, _, [first | _]}} -> import_line(first, source)
      {:ok, first} -> import_line(first, source)
      _ -> nil
    end
  end

  defp import_line({:import, meta, [{:__aliases__, _, [:Config]}]}, source) do
    line = Enum.at(String.split(source, "\n"), meta[:line] - 1)
    if String.trim(line) == "import Config", do: meta[:line]
  end

  defp import_line(_, _), do: nil

  defp ignore_uploads do
    source = read(@ignore, "")

    if Enum.any?(
         String.split(source, "\n"),
         &(&1 in ["/storage/honu/", "/storage/", "/storage/*"])
       ) do
      []
    else
      newline = if source == "" or String.ends_with?(source, "\n"), do: "", else: "\n"
      [{@ignore, source <> newline <> "/storage/honu/\n", "/storage/honu/"}]
    end
  end

  defp formatter do
    source =
      read(@formatter, """
      [
        inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"]
      ]
      """)

    with {:ok, opts} when is_list(opts) <- Code.string_to_quoted(source),
         true <- Keyword.keyword?(opts),
         deps when is_list(deps) <- Keyword.get(opts, :import_deps, []),
         true <- Enum.all?(deps, &is_atom/1) do
      if :honu in deps do
        []
      else
        add_import(source, opts, deps ++ [:honu])
      end
    else
      _ -> manual_formatter()
    end
  end

  defp add_import(source, opts, deps) do
    entry = "import_deps: #{inspect(deps, limit: :infinity)}"

    updated =
      cond do
        Keyword.has_key?(opts, :import_deps) ->
          Regex.replace(~r/\bimport_deps:[ \t]*\[[^\]#\n]*\]/, source, entry, global: false)

        source =~ ~r/^\[\r?\n/m ->
          Regex.replace(~r/^\[/m, source, "[\n  #{entry},", global: false)

        opts == [] ->
          Regex.replace(~r/^\[\]/m, source, "[#{entry}]", global: false)

        true ->
          Regex.replace(~r/^\[/m, source, "[#{entry}, ", global: false)
      end

    with {:ok, result} when is_list(result) <- Code.string_to_quoted(updated),
         true <- Keyword.equal?(result, Keyword.put(opts, :import_deps, deps)) do
      [{@formatter, updated, "Add :honu to import_deps"}]
    else
      _ -> manual_formatter()
    end
  end

  defp manual_formatter do
    Mix.shell().info(
      "Add :honu to import_deps in #{@formatter} to format attachment declarations."
    )

    []
  end

  defp read(path, default) do
    case File.read(path) do
      {:ok, source} -> source
      {:error, :enoent} -> default
      {:error, reason} -> raise File.Error, reason: reason, action: "read", path: path
    end
  end
end
