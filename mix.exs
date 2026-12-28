defmodule Honu.MixProject do
  use Mix.Project

  @source_url "https://github.com/elixir-honu/honu"
  @version "0.3.3"

  def project do
    [
      app: :honu,
      version: @version,
      elixir: "~> 1.16",
      start_permanent: Mix.env() == :prod,
      description: description(),
      package: package(),
      aliases: aliases(),
      deps: deps(),
      elixirc_paths: elixirc_paths(Mix.env()),
      name: "Honu",
      source_url: @source_url
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [extra_applications: [:logger, :crypto]]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:ecto, "~> 3.15"},
      {:telemetry, "~> 1.0"},
      # Web
      {:plug, "~> 1.19"},
      # Storage
      {:aws, "~> 1.0 and >= 1.0.15", optional: true},
      # Optional cleanup worker
      {:ecto_sql, "~> 3.15", optional: true},
      {:oban, "~> 2.24", optional: true},
      # Test / doc
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},
      {:postgrex, "~> 0.23.1", only: :test}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp description do
    "A file attachment library for Ecto."
  end

  defp package do
    [
      files: ~w(lib .formatter.exs mix.exs README.md LICENSE* CHANGELOG*),
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url}
    ]
  end

  defp aliases do
    [
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]
    ]
  end
end
