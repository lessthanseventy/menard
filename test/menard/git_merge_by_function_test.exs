defmodule Menard.Git.MergeByFunctionTest do
  use ExUnit.Case, async: true

  alias Menard.Git.MergeByFunction

  @base """
  defmodule M do
    @moduledoc "m"

    @doc "x"
    def x(a), do: a

    def y(a, b), do: a + b

    def h, do: :h
  end
  """

  defp merge(ours, theirs, base \\ @base), do: MergeByFunction.merge(base, ours, theirs)

  test "each side adds a function after the same def: both kept, ours first, with their docs" do
    ours = String.replace(@base, "def x(a), do: a\n", "def x(a), do: a\n\n  @doc \"a\"\n  def a(v), do: v\n")

    theirs =
      String.replace(@base, "def x(a), do: a\n", "def x(a), do: a\n\n  @doc \"b\"\n  def b(v), do: v\n")

    assert {:ok, %{text: text, ours: ["M.a/1"], theirs: ["M.b/1"]}} = merge(ours, theirs)

    assert text == """
           defmodule M do
             @moduledoc "m"

             @doc "x"
             def x(a), do: a

             @doc "a"
             def a(v), do: v

             @doc "b"
             def b(v), do: v

             def y(a, b), do: a + b

             def h, do: :h
           end
           """
  end

  test "ours changes x/1 and theirs y/2: both changes" do
    ours = String.replace(@base, "def x(a), do: a", "def x(a), do: a * 2")
    theirs = String.replace(@base, "def y(a, b), do: a + b", "def y(a, b), do: a - b")

    assert {:ok, %{text: text, ours: ["M.x/1"], theirs: ["M.y/2"]}} = merge(ours, theirs)
    assert text == @base |> String.replace("do: a\n", "do: a * 2\n") |> String.replace("a + b", "a - b")
  end

  test "ours adds a clause to x/1 and theirs changes h/0: both" do
    ours = String.replace(@base, "def x(a), do: a\n", "def x(nil), do: 0\n  def x(a), do: a\n")
    theirs = String.replace(@base, "def h, do: :h", "def h, do: :hh")

    assert {:ok, %{text: text}} = merge(ours, theirs)
    assert text == String.replace(ours, "def h, do: :h", "def h, do: :hh")
  end

  test "both change x/1 differently: both_changed names it" do
    ours = String.replace(@base, "def x(a), do: a", "def x(a), do: a * 2")
    theirs = String.replace(@base, "def x(a), do: a", "def x(a), do: a * 3")

    assert merge(ours, theirs) == {:error, {:both_changed, ["M.x/1"]}}
  end

  test "theirs re-indents a heredoc line and ours edits the same function: both_changed, not ours alone" do
    base = ~s(defmodule H do\n  def t do\n    s = """\n    one\n    two\n    """\n\n    {s, 1}\n  end\nend\n)
    ours = String.replace(base, "{s, 1}", "{s, 2}")
    theirs = String.replace(base, "    two\n", "      two\n")

    assert merge(ours, theirs, base) == {:error, {:both_changed, ["H.t/0"]}}
  end

  test "both change x/1 the same way: taken once" do
    ours = String.replace(@base, "def x(a), do: a", "def x(a), do: a * 2")

    assert {:ok, %{text: ^ours}} = merge(ours, ours)
  end

  test "theirs deletes h/0 and ours leaves it: deleted, with its blank line" do
    theirs = String.replace(@base, "\n  def h, do: :h\n", "")

    assert {:ok, %{text: ^theirs, theirs: ["M.h/0"]}} = merge(@base, theirs)
  end

  test "theirs deletes the function between two others: one blank line stays" do
    theirs = String.replace(@base, "  def y(a, b), do: a + b\n\n", "")

    assert {:ok, %{text: ^theirs}} = merge(@base, theirs)
  end

  test "ours deletes h/0 and theirs changes it: both_changed" do
    ours = String.replace(@base, "\n  def h, do: :h\n", "")
    theirs = String.replace(@base, "def h, do: :h", "def h, do: :hh")

    assert merge(ours, theirs) == {:error, {:both_changed, ["M.h/0"]}}
  end

  test "both change @moduledoc differently: a conflict, not two moduledocs" do
    ours = String.replace(@base, ~s(@moduledoc "m"), ~s(@moduledoc "o"))
    theirs = String.replace(@base, ~s(@moduledoc "m"), ~s(@moduledoc "t"))

    assert merge(ours, theirs) == {:error, {:both_changed, ["M: @moduledoc"]}}
  end

  test "theirs adds the first function of an empty module" do
    base = "defmodule E do\nend\n"
    theirs = "defmodule E do\n  def e, do: 1\nend\n"

    assert {:ok, %{text: ^theirs}} = merge(base, theirs, base)
  end

  test "a two-module file: each side changes a different module" do
    base = """
    defmodule A do
      def a, do: 1
    end

    defmodule B do
      def b, do: 1
    end
    """

    ours = String.replace(base, "def a, do: 1", "def a, do: 2")
    theirs = String.replace(base, "def b, do: 1", "def b, do: 2\n\n  def c, do: 3")

    assert {:ok, %{text: text, ours: ["A.a/0"], theirs: ["B.b/0", "B.c/0"]}} = merge(ours, theirs, base)

    assert text == """
           defmodule A do
             def a, do: 2
           end

           defmodule B do
             def b, do: 2

             def c, do: 3
           end
           """
  end

  test "a module theirs added keeps its place after ours' modules" do
    base = "defmodule A do\n  def a, do: 1\nend\n"
    ours = base <> "\ndefmodule O do\nend\n"
    theirs = base <> "\ndefmodule T do\nend\n"

    assert {:ok, %{text: text}} = merge(ours, theirs, base)
    assert text == base <> "\ndefmodule O do\nend\n\ndefmodule T do\nend\n"
  end

  test "theirs changes a comment no unit owns: not merged by function" do
    base = "defmodule A do\n  def a, do: 1\n  # end\nend\n"
    theirs = String.replace(base, "# end", "# the end")
    ours = String.replace(base, "do: 1", "do: 2")

    assert merge(ours, theirs, base) == :unparsed
  end

  test "each side adds a test to one describe, and edits of one test collide" do
    base = """
    defmodule T do
      use ExUnit.Case

      describe "d" do
        test "one" do
          assert 1
        end
      end
    end
    """

    add = fn name ->
      String.replace(
        base,
        "    end\n  end",
        "    end\n\n    test \"#{name}\" do\n      assert 2\n    end\n  end"
      )
    end

    assert {:ok, %{text: text, ours: [~s(T: test "o")], theirs: [~s(T: test "t")]}} =
             merge(add.("o"), add.("t"), base)

    assert text ==
             String.replace(
               add.("o"),
               "  end\nend",
               "\n    test \"t\" do\n      assert 2\n    end\n  end\nend"
             )

    edit = fn n -> String.replace(base, "assert 1", "assert #{n}") end
    assert merge(edit.(3), edit.(4), base) == {:error, {:both_changed, [~s(T: test "one")]}}
  end

  test "a def's comment goes with it" do
    theirs = String.replace(@base, "  def h, do: :h\n", "  def h, do: :h\n\n  # why\n  def i, do: :i\n")

    assert {:ok, %{text: ^theirs, theirs: ["M.i/0"]}} = merge(@base, theirs)
  end

  test "a side that does not parse" do
    assert merge(@base, "defmodule M do\n", @base) == :unparsed
  end
end
