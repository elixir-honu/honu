[tag] = System.argv()
project = Mix.Project.config()
version = Keyword.fetch!(project, :version)

unless tag == "v#{version}" and match?(%Version{pre: [], build: nil}, Version.parse!(version)) do
  Mix.raise("Expected a stable tag matching v#{version}, got #{inspect(tag)}")
end

notes =
  with [_, entry | _] <- String.split(File.read!("CHANGELOG.md"), ~r/^## /m, parts: 3),
       [^version, body] <- String.split(entry, "\n", parts: 2) do
    String.trim(body)
  else
    _ -> Mix.raise("The first changelog entry must be ## #{version}")
  end

if notes == "", do: Mix.raise("Missing release notes for #{tag}")

source = "#{Keyword.fetch!(project, :source_url)}/blob/#{tag}/CHANGELOG.md"

Regex.replace(~r/\]\(([^)]+)\)/, notes, fn _, href ->
  "](#{URI.merge(source, href)})"
end)
|> IO.puts()
