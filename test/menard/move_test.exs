defmodule Menard.MoveTest do
  # `clause move` to a file that does not exist yet: the module is named after the path, the way a
  # generator would, and with no mix project to name it from the move is refused toward `--as`.
  use ExUnit.Case, async: true

  alias Menard.Test.Host
  alias Menard.Verbs.Clause

  @moduletag :tmp_dir

  test "a missing destination in a mix project is created as the module its path names", %{tmp_dir: dir} do
    Host.mix_project(dir, :app)
    File.mkdir_p!(Path.join(dir, "lib"))
    from = Path.join(dir, "lib/a.ex")
    File.write!(from, "defmodule A do\n  def go, do: 1\n\n  def stays, do: 2\nend\n")
    dest = Path.join(dir, "lib/my_app/foo_bar.ex")

    # root: dir, or `left`'s lib/+test/ scan falls back to Menard.caller_dir() — mix test's cwd,
    # menard's own ~120-file tree, not this tmp fixture (that's what made this test slow and
    # timeout-prone under load: real AST work over the wrong, much bigger directory)
    assert {:ok, %{created: "MyApp.FooBar"}} = Menard.Move.run(from, dest, "go/0", root: dir)
    assert File.read!(dest) == "defmodule MyApp.FooBar do\n  def go, do: 1\nend\n"
    assert File.read!(from) == "defmodule A do\n  def stays, do: 2\nend\n"
  end

  test "a move given a version the source no longer has leaves the source as it is", %{tmp_dir: dir} do
    Host.mix_project(dir, :app)
    File.mkdir_p!(Path.join(dir, "lib"))
    from = Path.join(dir, "lib/a.ex")
    original = "defmodule A do\n  def go, do: 1\n\n  def stays, do: 2\nend\n"
    File.write!(from, original)
    version = Menard.remember(original)
    changed = String.replace(original, "stays, do: 2", "stays, do: 3")
    File.write!(from, changed)

    assert {:error, message} =
             Menard.Move.run(from, Path.join(dir, "lib/b.ex"), "go/0", root: dir, as: "B", version: version)

    assert message =~ "changed since"
    assert File.read!(from) == changed
  end

  test "a moved @decorate goes with its @doc, and the reply names the use its decorator needs", %{
    tmp_dir: dir
  } do
    Host.mix_project(dir, :app)
    File.mkdir_p!(Path.join(dir, "lib"))
    from = Path.join(dir, "lib/d.ex")

    File.write!(
      from,
      "defmodule D do\n  use Decorator.Define, cache: 0\n\n  @doc \"f\"\n  @decorate cache()\n  def f(x), do: x\n\n  def g(x), do: x\nend\n"
    )

    dest = Path.join(dir, "lib/e.ex")

    assert {:ok, %{unresolved: unresolved}} = Menard.Move.run(from, dest, "f/1", root: dir, as: "E")
    assert File.read!(dest) =~ "@doc \"f\"\n  @decorate cache()\n  def f(x), do: x"
    assert File.read!(from) == "defmodule D do\n  use Decorator.Define, cache: 0\n\n  def g(x), do: x\nend\n"
    assert Enum.any?(unresolved, &(&1 =~ "cache/0" and &1 =~ "use Decorator.Define"))
  end

  test "a require only the moved code used goes with it: an unused require warns", %{tmp_dir: dir} do
    Host.mix_project(dir, :app)
    File.mkdir_p!(Path.join(dir, "lib"))
    from = Path.join(dir, "lib/a.ex")

    File.write!(
      from,
      "defmodule A do\n  require Logger\n\n  def go, do: Logger.info(\"go\")\n\n  def stays, do: 2\nend\n"
    )

    dest = Path.join(dir, "lib/b.ex")

    assert {:ok, _} = Menard.Move.run(from, dest, "go/0", root: dir, as: "B")
    assert File.read!(dest) =~ "require Logger"
    assert File.read!(from) == "defmodule A do\n  def stays, do: 2\nend\n"
  end

  test "the new module takes the prefix the source carries past its own path", %{tmp_dir: dir} do
    Host.mix_project(dir, :app)
    File.mkdir_p!(Path.join(dir, "lib"))
    from = Path.join(dir, "lib/capture.ex")
    File.write!(from, "defmodule Acme.Capture do\n  def go, do: 1\n\n  def stays, do: 2\nend\n")
    dest = Path.join(dir, "lib/capture/writer.ex")

    assert {:ok, %{created: "Acme.Capture.Writer"}} = Menard.Move.run(from, dest, "go/0", root: dir)
    assert File.read!(dest) =~ "defmodule Acme.Capture.Writer do"
  end

  test "moved code that calls its new module by name calls it bare there, with no alias of itself", %{
    tmp_dir: dir
  } do
    File.mkdir_p!(Path.join(dir, "lib/app"))
    from = Path.join(dir, "lib/app/a.ex")
    dest = Path.join(dir, "lib/app/b.ex")

    File.write!(
      from,
      "defmodule App.A do\n  alias App.B\n  alias App.C\n\n  def go(x), do: B.step(x) + App.B.step(x) + C.other(x)\n\n  def stays, do: B.step(1)\nend\n"
    )

    File.write!(dest, "defmodule App.B do\n  def step(x), do: x\nend\n")

    assert {:ok, _} = Menard.Move.run(from, dest, "go/1", root: dir)
    moved = File.read!(dest)
    assert moved =~ "def go(x), do: step(x) + step(x) + C.other(x)"
    assert moved =~ "alias App.C"
    refute moved =~ "alias App.B"
  end

  test "a missing destination outside any mix project is refused, and nothing is written" do
    # off the repo: ExUnit's tmp_dir sits inside menard's own project, whose mix.exs would name it
    dir = Path.join(System.tmp_dir!(), "menard-move-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    from = Path.join(dir, "a.ex")
    File.write!(from, "defmodule A do\n  def go, do: 1\nend\n")
    dest = Path.join(dir, "b.ex")

    assert {:error, message} = Menard.Move.run(from, dest, "go/0")
    assert message == "#{dest} does not exist and is not inside a mix project — name it with --as Mod.Name"
    refute File.exists?(dest)
    assert File.read!(from) == "defmodule A do\n  def go, do: 1\nend\n"
  end

  test "public: true makes each moved function public in its new module (helpers into test/support)", %{
    tmp_dir: dir
  } do
    from = Path.join(dir, "a.ex")
    File.write!(from, "defmodule A do\n  def go, do: 2\n\n  defp help, do: 1\nend\n")
    dest = Path.join(dir, "b.ex")

    assert {:ok, %{published: ["help/0"]}} =
             Menard.Move.run(from, dest, "help/0", as: "B", public: true, root: dir)

    assert File.read!(dest) == "defmodule B do\n  def help, do: 1\nend\n"
  end

  test "a function a move makes public with no @doc or @spec is named under undocumented", %{tmp_dir: dir} do
    from = Path.join(dir, "a.ex")

    File.write!(
      from,
      "defmodule A do\n  def go, do: help() + shared()\n\n  defp help, do: 1\n\n  @doc \"d\"\n  @spec shared() :: 1\n  defp shared, do: 1\n\n  def stays, do: shared() + other()\n\n  defp other, do: 1\nend\n"
    )

    dest = Path.join(dir, "b.ex")

    assert {:ok, %{undocumented: undocumented, published: published}} =
             Menard.Move.run(from, dest, "go/0,other/0", as: "B", public: true, root: dir)

    assert "shared/0" in published
    assert undocumented == ["B (moduledoc)", "other/0", "go/0"]
  end

  test "a destination module with no @moduledoc is named under undocumented; a script's needs none", %{
    tmp_dir: dir
  } do
    from = Path.join(dir, "a.ex")
    source = "defmodule A do\n  def go, do: 1\n\n  def stays, do: 2\nend\n"
    move = fn dest, opts -> Menard.Move.run(from, Path.join(dir, dest), "go/0", [root: dir] ++ opts) end

    File.write!(from, source)
    assert {:ok, %{undocumented: ["B (moduledoc)"]}} = move.("b.ex", as: "B")

    File.write!(from, source)
    assert {:ok, %{undocumented: []}} = move.("c.ex", as: "C", moduledoc: "C.")

    File.write!(from, source)
    File.write!(Path.join(dir, "d.ex"), "defmodule D do\n  @moduledoc false\nend\n")
    assert {:ok, %{undocumented: []}} = move.("d.ex", [])

    File.write!(from, source)
    assert {:ok, %{undocumented: []}} = move.("e.exs", as: "E")
  end

  test "a dry run answers what the move would, and writes nothing", %{tmp_dir: dir} do
    Host.mix_project(dir, :app)
    File.mkdir_p!(Path.join(dir, "lib"))
    from = Path.join(dir, "lib/a.ex")

    source =
      "defmodule A do\n  def go, do: help() + stays()\n\n  defp help, do: 1\n\n  def stays, do: 2\nend\n"

    File.write!(from, source)
    File.write!(Path.join(dir, "lib/c.ex"), "defmodule C do\n  def c, do: A.go()\nend\n")
    dest = Path.join(dir, "lib/my_app/b.ex")
    move = %{verb: "move", file: from, name_arity: "go/0", to: dest, root: dir}
    before = Path.wildcard(Path.join(dir, "**/*"), match_dot: true)

    assert {:ok, dry} = Clause.run(Map.put(move, :dry_run, true))
    assert File.read!(from) == source
    assert Path.wildcard(Path.join(dir, "**/*"), match_dot: true) == before

    assert %{dry_run: true, created: "MyApp.B", carried: ["help/0"], qualified: ["stays/0"]} = dry
    assert dry.undocumented == ["MyApp.B (moduledoc)"]
    assert ["lib/c.ex:2:" <> _] = dry.left
    assert dry.did == "dry run, nothing written: move go/0 to b.ex"
    assert [%{file: ^dest, stages: [%{stage: :patch} | _]} = to, %{file: ^from}] = dry.changed
    refute is_map_key(to, :version)

    assert {:ok, real} = Clause.run(move)
    assert File.exists?(dest)

    real =
      real
      |> Map.delete(:note)
      |> Map.update!(:changed, fn files -> Enum.map(files, &Map.delete(&1, :version)) end)

    assert real == Map.drop(%{dry | did: real.did}, [:dry_run])
  end

  test "a documented function moved with public and delegate is not undocumented for the delegate it leaves",
       %{tmp_dir: dir} do
    from = Path.join(dir, "a.ex")
    File.write!(from, "defmodule A do\n  @doc \"d\"\n  @spec go() :: 1\n  def go, do: 1\nend\n")
    dest = Path.join(dir, "b.ex")

    assert {:ok, %{published: ["go/0"], undocumented: ["B (moduledoc)"]}} =
             Menard.Move.run(from, dest, "go/0", as: "B", public: true, delegate: true, root: dir)
  end

  test "a function whose clauses have a statement between them is refused: it would be left behind" do
    source =
      "defmodule A do\n  def over(a), do: a\n  defoverridable over: 1\n\n  def over(a), do: {:over, super(a)}\nend\n"

    dest = "defmodule B do\nend\n"

    assert {:error, message} = Menard.Move.plan(source, dest, ["over/1"], module: "B")
    assert message =~ "over/1"
    assert message =~ "defoverridable"
  end
end
