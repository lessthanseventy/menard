defmodule Menard.SourceOddTextTest do
  use ExUnit.Case, async: true

  alias Menard.Source

  for {name, src} <- [
        combining: "x = {\"é\", :target, 1}\n",
        emoji: "x = {\"👩‍👩‍👧\", :target, 1}\n",
        flag: "x = {\"🇳🇴\", :target, 1}\n",
        crlf: "x = {\"é\", \"🇳🇴\", :target}\r\ny = :other\r\n"
      ] do
    test "a range after #{name} text slices to its node" do
      src = unquote(src)
      {:ok, ast} = Source.parse(src)

      {_, [node]} =
        Macro.prewalk(ast, [], fn
          {:__block__, _, [:target]} = n, acc -> {n, [n | acc]}
          n, acc -> {n, acc}
        end)

      assert Source.slice(src, Sourceror.get_range(node)) == ":target"
    end
  end
end
