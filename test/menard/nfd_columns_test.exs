defmodule Menard.NfdColumnsTest do
  # Every verb on a file with a decomposed (NFD) identifier before the code it edits, on the same
  # line: the result is the plain-ASCII file's, with the name swapped back.
  use ExUnit.Case, async: true

  alias Menard.Clause
  alias Menard.Stmt

  @nfd "café"

  defp nfd(source), do: String.replace(source, "cafe", @nfd)

  for {name, source, verb} <- [
        {:clause_replace, "defmodule M do\n  def cafe(x), do: x; def b(x), do: x\nend\n",
         quote(do: &Clause.replace_body(&1, "b/1", "x", "x + 1"))},
        {:clause_rewrite, "defmodule M do\n  def cafe(x), do: x; def b(x), do: x\nend\n",
         quote(do: &Clause.rewrite(&1, "b/1", "x", "def b(y), do: y"))},
        {:stmt_replace, "defmodule M do\n  def a(x) do\n    cafe = 1; b = x + 1\n    b\n  end\nend\n",
         quote(do: &Stmt.replace(&1, "a/1", "x", "b = x + 1", "b = x + 100"))}
      ] do
    test "#{name}" do
      verb = unquote(verb)
      source = unquote(source)
      want = verb.(source)
      assert is_binary(want) and want != source
      assert verb.(nfd(source)) == nfd(want)
    end
  end

  test "rename --comments patches a comment after a decomposed name on its line" do
    source = "defmodule M do\n  def a(x), do: cafe = x # use total here\nend\n"
    want = Menard.Rename.run(source, "total", "sum", comments: true)
    assert want =~ "# use sum here"
    assert Menard.Rename.run(nfd(source), "total", "sum", comments: true) == nfd(want)
  end

  test "a comment keeps its own text when the columns are moved" do
    comment = "# #{@nfd} ❤️"
    {:ok, ast} = Menard.Source.quoted("x = \"#{@nfd}\"\n#{comment}\ny = 1\n")
    assert Menard.Source.render(ast) =~ comment
  end
end
