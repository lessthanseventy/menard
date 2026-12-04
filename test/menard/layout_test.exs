defmodule Menard.LayoutTest do
  # A new private function goes below the module's public ones, whatever verb wrote it and wherever
  # the agent put it: the layout most Elixir is written in, kept by the tool rather than asked of
  # the agent.
  use ExUnit.Case, async: true

  alias Menard.Layout

  @before """
  defmodule T do
    def a, do: 1

    def b, do: 2

    defp c, do: 3
  end
  """

  test "a new defp goes to the module's end with its @decorate, not leaving it on the next def" do
    after_edit = """
    defmodule T do
      def a, do: helped(1)

      @decorate cache()
      defp helped(x), do: x

      def b, do: 2

      defp c, do: 3
    end
    """

    assert {code, [_moved]} = Layout.private_last(@before, after_edit)
    refute code =~ ~r/@decorate cache\(\)\n\s*def b/
    assert code =~ "@decorate cache()\n  defp helped(x), do: x"
  end

  test "a new defp above a public def goes to the module's end, with its comment and spec" do
    after_edit = """
    defmodule T do
      def a, do: helped(1)

      # what helps
      @spec helped(integer()) :: integer()
      defp helped(x), do: x
      defp helped(x, y), do: x + y

      def b, do: 2

      defp c, do: 3
    end
    """

    assert {code,
            [
              "helped/1 to the module's end, below its public functions",
              "helped/2 to the module's end, below its public functions"
            ]} = Layout.private_last(@before, after_edit)

    assert code == """
           defmodule T do
             def a, do: helped(1)

             def b, do: 2

             defp c, do: 3

             # what helps
             @spec helped(integer()) :: integer()
             defp helped(x), do: x

             defp helped(x, y), do: x + y
           end
           """
  end

  test "a new defp's clauses with no line between them leave one blank line where they were" do
    after_edit = """
    defmodule T do
      def a, do: helped(1)

      defp helped(1), do: 1
      defp helped(x), do: x

      def b, do: 2

      defp c, do: 3
    end
    """

    assert {code, [_moved]} = Layout.private_last(@before, after_edit)

    assert code == """
           defmodule T do
             def a, do: helped(1)

             def b, do: 2

             defp c, do: 3

             defp helped(1), do: 1
             defp helped(x), do: x
           end
           """
  end

  test "a defp renamed or given another arity stays where it is: no private function was added" do
    renamed = """
    defmodule T do
      defp z, do: 0

      def a, do: 1

      def b, do: 2
    end
    """

    was = String.replace(renamed, "defp z", "defp y")
    assert Layout.private_last(was, renamed) == {renamed, []}
  end

  test "a defp that sits between defs and is renamed stays in place when another defp is added" do
    was = """
    defmodule T do
      def a, do: 1

      defp m(x), do: x

      def b, do: 2

      defp n(x), do: x

      def c, do: 3
    end
    """

    after_edit = """
    defmodule T do
      def a, do: new_one(1)

      defp new_one(x), do: x

      defp m(x, y), do: x + y

      def b, do: 2

      defp n(x), do: x + 1

      def c, do: 3
    end
    """

    assert {code, ["new_one/1 to the module's end, below its public functions"]} =
             Layout.private_last(was, after_edit)

    assert code == """
           defmodule T do
             def a, do: new_one(1)

             defp m(x, y), do: x + y

             def b, do: 2

             defp n(x), do: x + 1

             def c, do: 3

             defp new_one(x), do: x
           end
           """
  end

  test "an original that does not parse (a rebase conflict) has nothing to compare: no layout move" do
    was = """
    defmodule T do
      def a, do: 1

      defp h, do: 2

      def b, do: 2
    <<<<<<< HEAD
      def c, do: 3
    =======
      def c, do: 4
    >>>>>>> abc
    end
    """

    resolved = String.replace(was, ~r/<<<<<<< HEAD\n.*>>>>>>> abc\n/s, "  def c, do: 4\n")
    assert Layout.private_last(was, resolved) == {resolved, []}
  end

  test "a new defp already below every public def stays" do
    code = String.replace(@before, "defp c, do: 3", "defp c, do: 3\n\n  defp d, do: 4")
    assert Layout.private_last(@before, code) == {code, []}
  end

  test "a nested module's new defp goes to that module's end" do
    was = "defmodule O do\n  defmodule I do\n    def a, do: 1\n  end\n\n  def o, do: 0\nend\n"

    now =
      "defmodule O do\n  defmodule I do\n    defp h, do: 2\n    def a, do: h()\n  end\n\n  def o, do: 0\nend\n"

    assert {code, ["h/0 to the module's end, below its public functions"]} = Layout.private_last(was, now)

    assert code ==
             "defmodule O do\n  defmodule I do\n    def a, do: h()\n\n    defp h, do: 2\n  end\n\n  def o, do: 0\nend\n"
  end

  test "a module the file defines twice is left as written" do
    was =
      "if x() do\n  defmodule T do\n    def a, do: 1\n  end\nelse\n  defmodule T do\n    def a, do: 2\n  end\nend\n"

    now =
      "if x() do\n  defmodule T do\n    def a, do: 1\n  end\nelse\n  defmodule T do\n    defp h, do: 3\n    def a, do: h()\n  end\nend\n"

    assert Layout.private_last(was, now) == {now, []}
  end

  test "code that does not parse is left to the parse check" do
    assert Layout.private_last(@before, "defmodule T do\n") == {"defmodule T do\n", []}
  end

  test "a new clause of a function, written apart from its others, joins them on the side it was written" do
    was = """
    defmodule T do
      def a, do: c(:x)

      def b, do: 2

      defp c(:x), do: 1
      defp c(_), do: 0
    end
    """

    # written above its others: it goes before them, where a catch-all last still comes last
    now = String.replace(was, "  def b, do: 2\n", "  defp c(:y), do: 2\n\n  def b, do: 2\n")
    assert {code, ["c/1: the new clause beside its others"]} = Layout.private_last(was, now)
    assert code =~ "  def b, do: 2\n\n  defp c(:y), do: 2\n\n  defp c(:x), do: 1\n  defp c(_), do: 0\nend\n"

    # written below them: after the last
    now =
      String.replace(
        was,
        "  defp c(_), do: 0\n",
        "  defp c(_), do: 0\n\n  def d, do: 4\n\n  defp c(:z), do: 3\n"
      )

    assert {code, ["c/1: the new clause beside its others"]} = Layout.private_last(was, now)
    assert code =~ "  defp c(_), do: 0\n\n  defp c(:z), do: 3\n\n  def d, do: 4\n"
  end

  test "a new module attribute under a function goes to the module's top, unless it is set more than once" do
    was = "defmodule T do\n  alias Foo.Bar\n\n  @top 1\n\n  def a, do: @top\n\n  defp b, do: 2\nend\n"

    # a new constant under a function goes up with the others, its comment with it
    now = String.replace(was, "  defp b, do: 2\n", "  # how many\n  @whole 3\n  defp b, do: @whole\n")
    assert {code, ["@whole to the module's top, above its functions"]} = Layout.private_last(was, now)

    assert code ==
             "defmodule T do\n  alias Foo.Bar\n\n  @top 1\n\n  # how many\n  @whole 3\n\n  def a, do: @top\n\n  defp b, do: @whole\nend\n"

    # set twice, its place is its meaning; and one that reads an attribute set below the first function
    twice = String.replace(was, "  defp b, do: 2\n", "  @n 1\n  def c, do: @n\n  @n 2\n  defp b, do: @n\n")
    assert {^twice, []} = Layout.private_last(was, twice)
  end

  test "a new private macro stays above the function that calls it" do
    after_edit = """
    defmodule T do
      defmacrop twice(x), do: quote(do: unquote(x) * 2)

      def a, do: twice(1)

      def b, do: 2

      defp c, do: 3
    end
    """

    assert {^after_edit, []} = Layout.private_last(@before, after_edit)
  end

  test "a new attribute nothing reads is the next function's own, and stays above it" do
    after_edit = """
    defmodule T do
      def a, do: 1

      @decorate cache()
      def b, do: 2

      defp c, do: 3
    end
    """

    assert {^after_edit, []} = Layout.private_last(@before, after_edit)
  end

  test "a new function written between another's clauses goes after its last clause" do
    # `clause rewrite` of one clause, a new helper written under it, between the function's clauses:
    # every write moves it
    was = """
    defmodule T do
      def a, do: go(1)

      defp go(1), do: :one
      defp go(n), do: n
    end
    """

    now =
      String.replace(
        was,
        "  defp go(1), do: :one\n",
        "  defp go(1), do: helped(:one)\n\n  defp helped(x), do: x\n"
      )

    assert {code, ["helped/1 after the last clause of go/1, not between its clauses"]} =
             Layout.private_last(was, now)

    assert code ==
             "defmodule T do\n  def a, do: go(1)\n\n  defp go(1), do: helped(:one)\n  defp go(n), do: n\n\n  defp helped(x), do: x\nend\n"
  end
end
