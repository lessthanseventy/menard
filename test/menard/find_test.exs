defmodule Menard.FindTest do
  # The search verb: what grep is for code that knows what a call, a def, or an alias is.
  # Every hit is `{file, line, column, kind, text}` — data, not a coloured line.
  use ExUnit.Case, async: true

  alias Menard.Find

  @src """
  defmodule Demo do
    alias Server.Channels
    # Channels.general in a comment does not count
    def home(ws), do: Channels.general(ws.id)
    def other(ws), do: Server.Channels.general(ws.id)
    defp general(x), do: x
    def go, do: general(1) <> "Channels.general(2)"
  end
  """

  test "calls: a remote call by Mod.fun, aliased or fully qualified, not strings or comments" do
    hits = Find.calls(@src, "Server.Channels.general")
    assert Enum.map(hits, & &1.line) == [4, 5]
    assert Enum.all?(hits, &(&1.kind == :call))
    assert hd(hits).text =~ "Channels.general(ws.id)"
  end

  test "calls: a module named by the end of its name, as a grep for it is written" do
    # the read refusal answers `grep "Piped.on?"` with `find calls Piped.on?`, which found nothing:
    # Piped is Menard.Piped by the end of its name
    assert Enum.map(Find.calls(@src, "Channels.general"), & &1.line) == [4, 5]
    assert Find.calls(@src, "Nels.general") == []
  end

  test "calls: through an alias with as:" do
    src = "defmodule D do\n  alias Server.Channels, as: C\n  def go, do: C.general(1)\nend\n"
    assert [%{line: 3}] = Find.calls(src, "Server.Channels.general")
    assert [%{line: 2}] = Find.aliases(src, "Server.Channels")
  end

  test "calls: a local call by bare name" do
    assert [%{line: 7}] = Find.calls(@src, "general")
  end

  test "calls: a @spec or @callback names the function and calls nothing; a hit's text is code" do
    src = """
    defmodule A do
      @callback total(integer()) :: integer()
      @spec total(integer()) :: integer()
      def total(x), do: x

      def go do
        # total(2) in a comment
        total(1)
      end
    end
    """

    assert [%{line: 8, text: "total(1)"}] = Find.calls(src, "total")
  end

  test "calls: an alias is its own module's, not the whole file's" do
    src = """
    defmodule One do
      alias Shop.Cart, as: A
      def go, do: A.total(1)
    end

    defmodule Two do
      alias Other.Thing, as: A
      def go, do: A.total(2)

      defmodule In do
        def go, do: A.total(3)
      end
    end
    """

    assert [%{line: 3}] = Find.calls(src, "Shop.Cart.total")
    assert [%{line: 8}, %{line: 11}] = Find.calls(src, "Other.Thing.total")
  end

  test "calls: a bare call in a module that imports the target's module" do
    # `find calls Menard.Verbs.edit lib`, where every writing verb calls it as `edit(…)` under
    # `import Menard.Verbs`
    src = """
    defmodule A do
      import Menard.Verbs
      def go(p), do: edit(p)
    end

    defmodule B do
      import Menard.Verbs, only: [other: 1]
      def go(p), do: edit(p)
    end

    defmodule C do
      import Menard.Verbs, except: [edit: 1]
      def edit(p), do: p
      def go(p), do: edit(p)
    end

    defmodule D do
      alias Menard.Verbs
      import Verbs, only: [edit: 1]
      def go(p), do: edit(p) + Verbs.edit(p)
    end
    """

    assert [%{line: 3}, %{line: 20, column: 18}, %{line: 20, column: 28}] =
             Find.calls(src, "Menard.Verbs.edit")
  end

  test "calls: `__MODULE__.fun()` is a call to the module it is written in" do
    src = """
    defmodule A do
      def go, do: __MODULE__.x()

      defmodule Inner do
        def go, do: __MODULE__.x() + __MODULE__.Deep.x()
      end
    end
    """

    assert [%{line: 2, text: "__MODULE__.x()"}] = Find.calls(src, "A.x")
    assert [%{line: 5, column: 17}] = Find.calls(src, "A.Inner.x")
    assert [%{line: 5, column: 34}] = Find.calls(src, "A.Inner.Deep.x")
  end

  test "calls parses the source once: its passes share the parse cache" do
    # traced in a fresh process, whose parse cache is cold; a process cannot be its own tracer
    src = @src
    task = Task.async(fn -> receive(do: (:go -> Find.calls(src, "Server.Channels.general"))) end)
    Code.ensure_loaded!(Sourceror)
    :erlang.trace_pattern({Sourceror, :parse_string, 1}, true, [])
    :erlang.trace(task.pid, true, [:call])
    send(task.pid, :go)
    assert [_, _] = Task.await(task)
    ref = :erlang.trace_delivered(task.pid)
    # a delivery guarantee, not a measure: the default 100 ms can be missed under load
    assert_receive {:trace_delivered, _, ^ref}, 5_000
    :erlang.trace_pattern({Sourceror, :parse_string, 1}, false, [])

    parses =
      Stream.repeatedly(fn -> receive(do: ({:trace, _, :call, {_, _, [^src]}} -> 1), after: (0 -> nil)) end)

    assert parses |> Enum.take_while(& &1) |> length() == 1
  end

  test "a name the source never mentions makes no atom: the VM never collects one" do
    name = "never_found_#{System.unique_integer([:positive])}"
    assert Find.calls(@src, name) == []
    assert Find.calls(@src, "Server.Channels.#{name}") == []
    assert Find.defs(@src, name <> "/1") == []
    assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
  end

  test "defs: by name, any arity or a given one" do
    assert [%{line: 6, kind: :defp, text: "defp general(x)"}] = Find.defs(@src, "general")
    assert [] = Find.defs(@src, "general/2")
    assert [%{line: 4}] = Find.defs(@src, "home/1")
  end

  test "aliases: where a module is aliased" do
    assert [%{line: 2, kind: :alias}] = Find.aliases(@src, "Server.Channels")
  end

  test "calls resolves `alias __MODULE__.X` against the module it sits in" do
    src = """
    defmodule A do
      alias __MODULE__.Inner
      def go, do: Inner.x()
    end
    """

    assert [%{line: 3}] = Find.calls(src, "A.Inner.x")
  end

  test "the CLI: the kind once, a directory searched, a path that matches nothing named" do
    dir = Path.join(System.tmp_dir!(), "menard-find-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "lib/deep"))
    on_exit(fn -> File.rm_rf!(dir) end)
    File.write!(Path.join(dir, "lib/deep/a.ex"), "defmodule A do\n  def go(x), do: x\nend\n")
    find = fn args -> ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Menard.Find.run(args) end) end

    # the kind once: `def go(x)`, not `def def go(x)`
    assert find.(["defs", "go", Path.join(dir, "lib/deep/a.ex")]) =~ ~r/:2:3 def go\(x\)\n\z/

    # a directory is searched, not a File.Error
    assert find.(["defs", "go", Path.join(dir, "lib")]) =~ "a.ex:2:3 def go(x)"

    # a path that matches nothing is named, not an empty answer that reads as "no references"
    missing = Path.join(dir, "lib/nope.ex")
    assert_raise Mix.Error, ~r/nope\.ex matches no file/, fn -> find.(["defs", "go", missing]) end
  end

  @tag :tmp_dir
  test "the hits are capped near 12,000 characters, and what the cap cut is counted", %{tmp_dir: dir} do
    calls = Enum.map_join(1..400, "\n", &"  def f#{&1}, do: wanted(#{&1})")
    File.write!(Path.join(dir, "many.ex"), "defmodule Many do\n#{calls}\n  def wanted(x), do: x\nend\n")

    File.write!(
      Path.join(dir, "few.ex"),
      "defmodule Few do\n  def f, do: wanted()\n  def wanted, do: 1\nend\n"
    )

    find = &Menard.Verbs.Find.run(%{kind: "calls", target: "wanted", files: [Path.join(dir, &1)]})

    assert {:ok, %{hits: [_], cut: 0}} = find.("few.ex")

    assert {:ok, %{hits: hits, cut: cut} = reply} = find.("many.ex")
    assert cut > 0
    assert length(hits) + cut == 400
    text = Menard.Verbs.Find.text(reply, %{kind: "calls", target: "wanted"})
    assert byte_size(text) < 12_100
    assert text =~ "… #{cut} more hits not shown"
  end

  test "calls: a call inside a ~H template, aliased or local, not text around it" do
    # callers in templates count beside the others
    src = ~S'''
    defmodule Card do
      alias Shop.Catalog

      def card(assigns) do
        ~H"""
        <.price cents={Catalog.price_with_tax(@product)} />
        <p :if={
          Catalog.price_with_tax(@p) > 0 and local(@p)
        }>Catalog.price_with_tax(1) in text</p>
        """
      end

      defp local(x), do: x
    end
    '''

    assert [%{line: 6, column: 20, kind: :call}, %{line: 8, column: 7}] =
             Find.calls(src, "Shop.Catalog.price_with_tax")

    assert hd(Find.calls(src, "Shop.Catalog.price_with_tax")).text =~ "Catalog.price_with_tax(@product)"
    assert [%{line: 8}] = Find.calls(src, "local")
  end

  @tag :tmp_dir
  test "left answers, never raises: an empty lib/, a file it cannot read", %{tmp_dir: root} do
    # a whole-function delete has already written when left runs: a raise here lost the reply
    File.mkdir_p!(Path.join(root, "lib"))
    File.mkdir_p!(Path.join(root, "test"))
    File.ln_s!("nowhere.exs", Path.join(root, "test/gone_test.exs"))
    file = Path.join(root, "a.ex")
    source = "defmodule A do\n  def run, do: go()\nend\n"
    File.write!(file, source)

    assert Find.left(root, file, source, "go/0") == [
             "a.ex:2: go()",
             "test/gone_test.exs: not read (no such file or directory)"
           ]
  end

  @tag :tmp_dir
  test "nothing found, the reply says where the name is written", %{tmp_dir: dir} do
    # the name is a config key: `{"hits":[]}` sends the agent back to grep. Nothing found, the reply
    # says where it is written
    file = Path.join(dir, "c.ex")

    File.write!(
      file,
      "defmodule C do\n  defstruct insert_trigger: true\n\n  def go(c), do: c.insert_trigger\nend\n"
    )

    assert {:ok, %{hits: [], mentions: mentions}} =
             Menard.Verbs.Find.run(%{kind: "defs", target: "insert_trigger", files: [file]})

    assert [_, _] = mentions
    assert hd(mentions) =~ "c.ex:2: defstruct insert_trigger: true"

    # found, nothing more
    File.write!(file, "defmodule C do\n  def insert_trigger, do: 1\nend\n")
    assert {:ok, reply} = Menard.Verbs.Find.run(%{kind: "defs", target: "insert_trigger", files: [file]})
    refute Map.has_key?(reply, :mentions)
  end

  @tag :tmp_dir
  test "a hit names the function it sits in, so no `where` or Read follows it", %{tmp_dir: dir} do
    file = Path.join(dir, "d.ex")

    File.write!(file, """
    defmodule Demo do
      alias Server.Channels
      def home(ws), do: Channels.general(ws.id)

      defmodule Inner do
        def go, do: Server.Channels.general(1)
      end
    end
    """)

    assert {:ok, %{hits: hits}} =
             Menard.Verbs.Find.run(%{
               kind: "calls",
               target: "Server.Channels.general",
               files: [file],
               root: dir
             })

    assert [%{line: 3, in: "Demo.home/1"}, %{line: 6, in: "Demo.Inner.go/0"}] = hits
  end

  test "a capture is a call: &fun/1 and &Mod.fun/1" do
    # `Enum.map(&line_total/1)` is a call, or `clause delete … line_total/1` answers `left: []` over
    # a module that then does not build
    source = """
    defmodule Shop.Cart do
      alias Shop.Price

      def totals(items), do: Enum.map(items, &line_total/1)
      def prices(items), do: Enum.map(items, &Price.of/1)
      defp line_total(item), do: item
    end
    """

    assert [%{line: 4}] = Find.calls(source, "line_total")
    # a remote one, once
    assert [%{line: 5}] = Find.calls(source, "Shop.Price.of")
  end

  @tag :tmp_dir
  test "a directory is the project's own files, and an empty answer says so", %{tmp_dir: dir} do
    # A directory is the project's own files, as the hooks prune it
    for dir_in <- ~w(lib deps/x/lib _build/dev/lib .git/hooks node_modules/y) do
      File.mkdir_p!(Path.join(dir, dir_in))
      File.write!(Path.join([dir, dir_in, "a.ex"]), "defmodule A, do: def go, do: B.run()\n")
    end

    assert {:ok, [only]} = Find.files([dir])
    assert only == Path.join(dir, "lib/a.ex")

    # nothing found: the CLI says so, and where the name is written, not nothing at all
    {out, 0} =
      System.cmd(Path.expand("bin/menard"), ["find", "calls", "insert_trigger", Path.join(dir, "lib")],
        stderr_to_stdout: true
      )

    assert out =~ "no calls of insert_trigger"
  end

  @tag :tmp_dir
  test "find takes a target with its arity, and verb for kind", %{tmp_dir: dir} do
    file = Path.join(dir, "f.ex")
    File.write!(file, "defmodule F do\n  def go(x), do: Shop.Cart.total(x)\nend\n")

    assert {:ok, %{hits: [%{line: 2}]}} =
             Menard.Verbs.Find.run(%{kind: "calls", target: "Shop.Cart.total/1", files: [file]})

    assert {:ok, %{hits: [%{line: 2}]}} =
             Menard.Verbs.Find.run(%{verb: "calls", target: "Shop.Cart.total", files: [file]})
  end

  @tag :tmp_dir
  test "defs with an arity that is no number is refused in a sentence", %{tmp_dir: dir} do
    file = Path.join(dir, "f.ex")
    File.write!(file, "defmodule F do\n  def go(x), do: x\nend\n")

    for target <- ["go/", "go/x"] do
      assert {:error, why} = Menard.Verbs.Find.run(%{kind: "defs", target: target, files: [file]})
      assert why =~ "NAME/ARITY"
    end
  end
end
