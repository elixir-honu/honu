# Mermaid lays out the states and labels. Adjust only the connectors that need
# a shared stem or a straight return path.
defmodule Lifecycle do
  def render(svg) do
    # Mermaid emits the paths in transition order from lifecycle.mmd.
    [reserve, verify, expire, save, _detach, claim, _remove, abandon, reject] =
      for [_, d] <- Regex.scan(~r/<path d="([^"]+)" id="my-svg-edge\d+"/, svg) do
        points = for [_, x, y] <- Regex.scan(~r/[ML]([\d.]+),([\d.]+)/, d), do: {x, y}
        %{d: d, points: points}
      end

    svg
    |> split(reserve, verify, abandon)
    |> split(verify, expire, save)
    |> straighten(claim)
    |> straighten(reject)
  end

  defp split(svg, incoming, left, right) do
    {center, _} = List.last(incoming.points)
    [{_, bottom} | _] = left.points
    {y, ""} = Float.parse(bottom)
    junction = Float.round(y + 20, 3)

    svg
    |> String.replace(left.d, "M#{center},#{bottom}V#{junction}" <> branch(left.points))
    |> String.replace(right.d, "M#{center},#{junction}" <> branch(right.points))
  end

  defp branch([_, {x, _} | rest]) do
    "H#{x}" <> Enum.map_join(rest, fn {x, y} -> "L#{x},#{y}" end)
  end

  defp straighten(svg, path) do
    {x, from} = hd(path.points)
    {_, to} = List.last(path.points)
    String.replace(svg, path.d, "M#{x},#{from}V#{to}")
  end
end

base = Path.expand("../guides/assets/lifecycle", __DIR__)
{svg, 0} = System.cmd("mmdc", ["-q", "-i", base <> ".mmd", "-o", "-", "-e", "svg"])
File.write!(base <> ".svg", Lifecycle.render(svg))
