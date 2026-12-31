defmodule Mix.Tasks.Honu.Clean do
  use Mix.Task

  @shortdoc "Explains how to clean up Honu files safely"

  @impl true
  def run(_args) do
    Mix.shell().info("""
    mix honu.clean has been retired. No files were removed.
    Use Honu.Tide.run(MyApp.Repo) to clean up expired and detached blobs.
    """)
  end
end
