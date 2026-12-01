defmodule Menard.SourceTest do
  use ExUnit.Case, async: true

  alias Menard.Source

  describe "parse" do
    # Sourceror hangs a last comment on the block's last argument, and a literal's block has for
    # its argument the literal itself: it raises, on Elixir that compiles
    for code <- ["[]\n# c", "1\n# c", "[a: 1]\n# c", "''\n\n# c", "# a\n:b\n# c\n  # d\n"] do
      test "a literal and a comment on a line after it: #{inspect(code)}" do
        assert {:ok, {:__block__, _, [_]}} = Source.parse(unquote(code))
      end
    end
  end

  describe "reindent" do
    test "code already indented is not indented twice" do
      # sliced from source: the first line lost its indent, the rest kept theirs
      code = "[\n      :a,\n      :b\n    ]"
      assert Source.reindent(code, "    ") == "[\n      :a,\n      :b\n    ]"
    end

    test "code written flush is indented once" do
      assert Source.reindent("[\n  :a\n]", "    ") == "[\n      :a\n    ]"
    end

    test "a blank line stays blank" do
      assert Source.reindent("a\n\nb", "  ") == "a\n\n  b"
    end

    test "the lines inside a multi-line string or sigil are its value, and never move" do
      # absinthe's @typedoc: a plain string whose closing quote sits at column 1
      string = "\"\n  A defined list type.\n\n  ## Options\n \""
      assert Source.reindent(string, "  ") == string

      # a sigil inside a call, as a statement placed mid-line after `->`
      call = "DOM.all(root, ~s<\n      #an id\n      :is(input)\n    >)"
      assert Source.reindent(call, "                  ") == call

      # the code around a literal still moves
      assert Source.reindent(~s|foo(\n"""\nkept\n""",\n:x)|, "  ") ==
               ~s|foo(\n  """\nkept\n""",\n  :x)|
    end

    test "a -> arm's literal lines stay too" do
      # an arm, `stmt`'s statement mid-line after `fn state ->`: only inside a fn does it parse
      arm = "-> DOM.all(root, ~s<\n      #an id\n    >)"
      assert Source.reindent(arm, "                  ") == arm
    end
  end

  describe "clamp" do
    test "an interpolated heredoc's end reaches past its closing quotes" do
      source = ~s(x = """\n  a \#{b}\n  """\n)
      {:ok, {:=, _, [_, heredoc]}} = Sourceror.parse_string(source)
      range = heredoc |> Sourceror.get_range() |> Source.clamp(source)
      assert Source.slice(source, range) == ~s("""\n  a \#{b}\n  """)
    end

    test "a literal that ends a line does not reach past it" do
      source = "x = false\ny\n"
      {:ok, {:__block__, _, [{:=, _, [_, literal]}, _]}} = Sourceror.parse_string(source)
      range = literal |> Sourceror.get_range() |> Source.clamp(source)
      assert range.end == [line: 1, column: 10]
    end

    test "a range never ends inside a string: escaped quotes around an interpolation" do
      # Sourceror ends `"n: \"#{x}\"} y"` one column early, before its closing quote, and every node that
      # ends in one inherits it: stmt insert_after put the new text INSIDE the string, where it parsed
      src = ~S"""
      case x do
        :a ->
          "a" <>
            "n: \"#{x}\"} y"

        _ ->
          2
      end
      """

      {:ok, {:case, _, [_, [{_, [arm | _]}]]}} = Sourceror.parse_string(src)
      assert Menard.Source.slice(src, Menard.Source.range(arm, src)) |> String.ends_with?(~S|"} y"|)

      out =
        Menard.Stmt.insert_after(
          "defmodule A do\n  def f(x) do\n" <> src <> "  end\nend\n",
          "f/1",
          "x",
          ":a ->",
          ":b -> 3"
        )

      {:ok, ast} = Code.string_to_quoted(out)

      {_, arms} =
        Macro.prewalk(ast, [], fn
          {:case, _, [_, [do: arms]]} = n, _ -> {n, arms}
          n, acc -> {n, acc}
        end)

      assert length(arms) == 3
    end

    for {name, literal} <- [
          sigil_paren: ~S|~s(a #{y} \) b)|,
          sigil_upper: ~S|~S"a\"b"|,
          sigil_modifiers: ~S|~r/a\/b/iu|,
          quoted_atom: ~S|:"a #{y} \" b"|,
          sigil_h: ~S|~H"<p a=\"#{y}\">"|
        ] do
      test "a range never ends inside a literal ending in an escaped delimiter: #{name}" do
        src = "z = " <> unquote(literal) <> "\nw = 1\n"
        {:ok, {:__block__, _, [{:=, _, [_, rhs]}, _]}} = Sourceror.parse_string(src)
        assert Menard.Source.slice(src, Menard.Source.range(rhs, src)) == unquote(literal)
      end
    end

    test "a node full of strings costs its strings, not the rest of the file for each" do
      # every interpolated string was read from its opening quote to the END of the file, grapheme
      # by grapheme: a long table of them took seconds per range. Counted in reductions, not timed:
      # a clock measures the host's load as much as the walk
      src =
        "x = [\n" <> String.duplicate(~S(  "a #{b} ) <> String.duplicate("c", 60) <> ~s(",\n), 1_000) <> "]\n"

      {:ok, {:=, _, [_, list]}} = Sourceror.parse_string(src)

      {:reductions, start} = Process.info(self(), :reductions)
      range = Menard.Source.range(list, src)
      {:reductions, done} = Process.info(self(), :reductions)

      assert range.end == [line: 1_002, column: 2]
      # about 3_700_000 here; one pass over the file's graphemes is 300_000, and the rest of the file
      # per string is 500 passes
      assert done - start < 20_000_000
    end

    test "patch on a CRLF file lands on the range's own line and keeps the CRLFs" do
      src = "a = 1\r\nb = 2\r\nc = 3\r\nd = 4\r\n"
      {:ok, ast} = Source.parse(src)
      {:__block__, _, [_, b, _, _]} = ast
      range = Source.range(b, src)

      assert Source.patch(src, range, "b = 20") == "a = 1\r\nb = 20\r\nc = 3\r\nd = 4\r\n"
    end

    test "patch on a CRLF file with a change sliced from it writes no doubled CR" do
      src = "a = 1\r\nb = 2\r\nc = 3\r\nd = 4\r\n"
      {:ok, ast} = Source.parse(src)
      {:__block__, _, [_, b, _, _]} = ast
      range = Source.range(b, src)

      assert Source.patch(src, range, "b =\r\n  20") == "a = 1\r\nb =\r\n  20\r\nc = 3\r\nd = 4\r\n"
    end

    test "patch on a mixed-ending file leaves the LF lines LF and the CRLF lines CRLF" do
      src = "a = 1\nb = 2\r\nc = 3\nd = 4\r\n"
      {:ok, ast} = Source.parse(src)
      {:__block__, _, [_, b, _, _]} = ast
      range = Source.range(b, src)

      assert Source.patch(src, range, "b = 20") == "a = 1\nb = 20\r\nc = 3\nd = 4\r\n"
    end

    test "render is Sourceror's to_string, reading no .formatter.exs of the cwd's" do
      # Sourceror reads the cwd's .formatter.exs through Mix.Tasks.Format on every call, and under
      # load that stalls
      assert Source.render(quote(do: a(1))) == "a(1)"
      assert Source.render(quote(do: alias(A.B))) == "alias A.B"
    end
  end
end
