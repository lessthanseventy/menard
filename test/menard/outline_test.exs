defmodule Menard.OutlineTest do
  # The outline is what an agent reads before it edits: every module's defs with arity, kind,
  # the spec/doc it carries, and the lines it spans — as data, from the source alone.
  use ExUnit.Case, async: true

  @tag :tmp_dir
  test "a file that is not Elixir is told so, not that it is broken", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "t.nix"), "{ a = 1; }\n")

    assert {:error, why} = Menard.Verbs.Outline.run(%{file: "t.nix", root: dir})
    assert why =~ "t.nix: outline reads Elixir"
    refute why =~ "not parseable"
  end

  alias Menard.Outline

  test "a module named under __MODULE__, one defined under an if, and a doc written as a sigil" do
    src = ~S'''
    defmodule Odd do
      @moduledoc ~S"""
      Odd things.
      """

      defmodule __MODULE__.Child do
        def a, do: 1
      end

      if Code.ensure_loaded?(Foo) do
        defmodule Inner do
          def b, do: 2
        end
      end

      @doc ~S"""
      Says `\d`.
      """
      def c, do: 3
    end
    '''

    assert {:ok,
            [%{module: "Odd", doc: "Odd things.", modules: nested, defs: [%{name: :c, doc: "Says `\\d`."}]}]} =
             Outline.run(src)

    assert Enum.map(nested, & &1.module) == ["Odd.Child", "Odd.Inner"]
  end

  @src """
  defmodule Demo.A do
    @moduledoc "the demo"

    @doc "adds one"
    @spec inc(integer()) :: integer()
    def inc(n), do: n + 1

    def inc(n, m) do
      n + m
    end

    defp hidden(_x), do: :ok

    defmodule Inner do
      def z, do: 1
    end
  end
  """

  @tests ~S'''
  defmodule DemoTest do
    use ExUnit.Case

    setup do
      {:ok, a: 1}
    end

    test "top" do
      for x <- [1], do: assert(x)
    end

    describe "group" do
      test "inner", %{a: a} do
        assert a
      end
    end

    for n <- [1, 2] do
      test "gen #{n}" do
        assert true
      end
    end

    defp helper, do: :ok
  end
  '''

  test "a test file's tests, describes and setups, with their lines; nothing inside a test is one" do
    # the tests were missing: outline of a test file listed its helpers alone, and `block list`
    # also named every `for` inside a test
    assert {:ok, [m]} = Outline.run(@tests)

    assert m.tests == [
             %{kind: :setup, label: nil, lines: {4, 6}},
             %{kind: :test, label: "top", lines: {8, 10}},
             %{
               kind: :describe,
               label: "group",
               lines: {12, 16},
               tests: [%{kind: :test, label: "inner", lines: {13, 15}}]
             },
             %{kind: :test, label: ~S'"gen #{n}"', lines: {19, 21}}
           ]

    assert [%{name: :helper}] = m.defs
  end

  test "modules, defs with arity and kind, the doc's first line, line spans" do
    assert {:ok, [a]} = Outline.run(@src)
    assert a.module == "Demo.A"
    assert a.doc == "the demo"
    assert a.lines == {1, 17}

    assert [
             %{
               name: :inc,
               arity: 1,
               kind: :def,
               doc: "adds one",
               spec: "inc(integer()) :: integer()",
               lines: {6, 6}
             },
             %{name: :inc, arity: 2, kind: :def, doc: nil, spec: nil, lines: {8, 10}},
             %{name: :hidden, arity: 1, kind: :defp, lines: {12, 12}}
           ] = Enum.map(a.defs, &Map.take(&1, [:name, :arity, :kind, :doc, :spec, :lines]))

    assert [%{module: "Demo.A.Inner", defs: [%{name: :z, arity: 0}]}] = a.modules
  end

  test "an unparseable source is an error" do
    assert {:error, _} = Outline.run("defmodule (")
  end

  @tag :tmp_dir
  test "a file that does not parse fails the verb, after the others are outlined", %{tmp_dir: dir} do
    # it said so on stderr and exited 0, so a caller that went by the status read nothing as fine
    good = Path.join(dir, "good.ex")
    bad = Path.join(dir, "bad.ex")
    File.write!(good, "defmodule Good do\n  def go, do: 1\nend\n")
    File.write!(bad, "defmodule (")

    out =
      ExUnit.CaptureIO.capture_io(fn ->
        assert_raise Mix.Error, ~r/bad\.ex: not parseable/, fn ->
          Mix.Tasks.Menard.Outline.run([bad, good])
        end
      end)

    assert out =~ "Good  L1-3"
  end

  @tag :tmp_dir
  test "the CLI takes the noun's other verbs and their flags: where FILE:LINE, map --all", %{tmp_dir: dir} do
    file = Path.join(dir, "a.ex")
    File.write!(file, "defmodule A do\n  def go, do: 1\nend\n")

    out = ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Menard.Outline.run(["where", file <> ":2"]) end)
    assert %{"at" => [%{"in" => "A.go/0", "line" => 2}]} = JSON.decode!(out)

    out = ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Menard.Outline.run(["map", "--all"]) end)
    assert %{"cut" => 0, "modules" => modules} = JSON.decode!(out)
    assert is_list(modules)
  end

  test "outline --json answers with the version, and line spans JSON can carry" do
    dir = Path.join(System.tmp_dir!(), "menard-outline-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    file = Path.join(dir, "a.ex")
    File.write!(file, "defmodule A do\n  def go, do: 1\nend\n")

    out = ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Menard.Outline.run(["--json", file]) end)
    reply = JSON.decode!(out)

    # the version an agent passes back on its first edit, and line spans as lists: JSON has no tuple
    assert "sha256:" <> _ = reply["version"]
    assert [%{"lines" => [1, 3]}] = reply["modules"]
  end

  test "each def carries its head, as the clause verbs address it: no defaults, guard kept" do
    src = """
    defmodule H do
      def lines(%{items: items}), do: items
      def f(source, opts \\\\ []) when is_binary(source), do: {source, opts}
      def z, do: 1
    end
    """

    assert {:ok, [h]} = Outline.run(src)
    assert Enum.map(h.defs, & &1.head) == ["%{items: items}", "source, opts when is_binary(source)", ""]

    # the address the verbs take: every printed head finds its clause
    for d <- h.defs do
      assert {:ok, _} = Menard.Clause.find(src, "#{d.name}/#{d.arity}", d.head, [])
    end
  end

  test "a function component's attr and slot lines are in its outline, as its head is" do
    # a component's attrs and slots are what calling it takes
    src = ~S'''
    defmodule Web.Components do
      use Phoenix.Component

      @doc "A button."
      attr :type, :string, default: nil
      attr :rest, :global
      slot :inner_block, required: true

      def button(assigns) do
        ~H"<button type={@type} {@rest}>{render_slot(@inner_block)}</button>"
      end

      def plain(x), do: x
    end
    '''

    assert {:ok, [m]} = Outline.run(src)
    [button, plain] = m.defs
    assert button.doc == "A button."

    assert button.attrs == [
             "attr :type, :string, default: nil",
             "attr :rest, :global",
             "slot :inner_block, required: true"
           ]

    assert plain.attrs == []
  end

  @tag :tmp_dir
  test "an outline leaves out the fields with nothing in them", %{tmp_dir: dir} do
    # every def said `"doc":null,"spec":null,"attrs":[]` over MCP: a field with nothing in it is left out
    file = Path.join(dir, "o.ex")
    File.write!(file, "defmodule O do\n  def go(x), do: x\nend\n")

    assert {:ok, %{modules: [module]}} = Menard.Verbs.Outline.run(%{file: file})
    assert [entry] = module.defs
    assert Map.keys(entry) |> Enum.sort() == [:arity, :head, :kind, :lines, :name]
    refute Map.has_key?(module, :tests)
    refute Map.has_key?(module, :doc)
  end
end
