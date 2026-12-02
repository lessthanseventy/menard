defmodule Menard.CrlfTest do
  # Every verb on a file of CRLF lines: what it changes in the LF file, each line still ending CRLF.
  use ExUnit.Case, async: true

  alias Menard.Attr
  alias Menard.Clause
  alias Menard.Directive
  alias Menard.Rename
  alias Menard.Stmt

  @lf """
  defmodule Crlf do
    alias A.B
    alias A.D

    @limit 3

    # about a
    @spec a(integer()) :: integer()
    def a(x), do: x + 1

    # about b
    def b(x), do: x * 2

    @doc "c"
    def c(x) do
      y = B.go(x)
      y + @limit
    end
  end
  """

  for {name, verb} <- [
        clause_replace: quote(do: &Clause.replace_body(&1, "b/1", "x", "x * 3")),
        clause_rewrite: quote(do: &Clause.rewrite(&1, "b/1", "x", "def b(y), do: y")),
        clause_rewrite_comment: quote(do: &Clause.rewrite(&1, "c/1", "x", "# why c\ndef c(x) do\n  x\nend")),
        clause_rewrite_comment_over: quote(do: &Clause.rewrite(&1, "b/1", "x", "# now b\ndef b(y), do: y")),
        clause_delete: quote(do: &Clause.delete(&1, "b/1", "x")),
        clause_delete_function: quote(do: &Clause.delete_function(&1, "a/1")),
        clause_insert_after: quote(do: &Clause.insert_after(&1, "a/1", "x", "def a2(x), do: x")),
        clause_insert_before: quote(do: &Clause.insert_before(&1, "b/1", "x", "def a2(x), do: x")),
        clause_insert_at: quote(do: &Clause.insert_at(&1, "Crlf", :bottom, "def z, do: 1")),
        clause_visibility: quote(do: &Clause.visibility(&1, "b/1", :private)),
        clause_spec: quote(do: &Clause.spec(&1, "b/1", "b(integer()) :: integer()")),
        clause_spec_replace: quote(do: &Clause.spec(&1, "a/1", "a(number()) :: number()")),
        clause_spec_remove: quote(do: &Clause.spec(&1, "a/1", nil)),
        clause_cut:
          quote(do: &Clause.cut(&1, [{10, 11}], %{{10, 11} => "  defdelegate b(x), to: B\n  # moved"})),
        stmt_replace: quote(do: &Stmt.replace(&1, "c/1", "x", "y + @limit", "y - @limit")),
        stmt_insert_after: quote(do: &Stmt.insert_after(&1, "c/1", "x", "y =", "z = 1")),
        stmt_insert_before: quote(do: &Stmt.insert_before(&1, "c/1", "x", "y =", "z = 1")),
        stmt_delete: quote(do: &Stmt.delete(&1, "c/1", "x", "y =")),
        attr_set: quote(do: &Attr.set(&1, "limit", "4")),
        attr_set_new: quote(do: &Attr.set(&1, "other", "4")),
        attr_delete: quote(do: &Attr.delete(&1, "limit")),
        directive_add: quote(do: &Directive.add(&1, :alias, "A.C")),
        directive_remove: quote(do: &Directive.remove(&1, :alias, "A.D")),
        rename: quote(do: &Rename.run(&1, "b", "bee"))
      ] do
    test "#{name}" do
      verb = unquote(verb)
      want = verb.(@lf)
      assert is_binary(want) and want != @lf
      assert verb.(String.replace(@lf, "\n", "\r\n")) == String.replace(want, "\n", "\r\n")
    end
  end
end
