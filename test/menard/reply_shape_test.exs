defmodule Menard.ReplyShapeTest do
  # One reply for every verb that writes, so a reader that is a program can rely on its keys: `did`,
  # and `changed`, a list even for one file, each entry the `file` with its `version` and `stages`.
  # A move also says what it `carried`, `published` and `left` and its `cycle`, empty or not.
  # Not async: its thirty writes each wait on the one formatter worker of this checkout, which
  # every async test's write queues on too, and behind them one test's sixty seconds ran out.
  use ExUnit.Case, async: false

  alias Menard.Format.Worker
  alias Menard.Test.Host
  alias Menard.Verbs

  @moduletag :tmp_dir
  # each test's project boots its own host VM on its first write (8s with the CPUs oversubscribed
  # fourfold), then its writes queue on it: under a gate's load that took a test past ExUnit's sixty
  @moduletag timeout: 180_000

  @lib """
  defmodule Shape.A do
    @moduledoc "A."

    @limit 5

    def go(x), do: help(x) + @limit

    def two(1), do: 1
    def two(n), do: n

    def out(x), do: x

    def apart(x), do: x

    defp help(x), do: x
  end
  """

  @test """
  defmodule Shape.ATest do
    use ExUnit.Case

    test "one" do
      assert 1
    end

    test "goes" do
      assert 2
    end
  end
  """

  setup %{tmp_dir: dir} do
    on_exit(fn -> Worker.stop(Path.expand(dir)) end)
    Host.mix_project(dir, :shape)
    File.mkdir_p!(Path.join(dir, "lib/shape"))
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "lib/shape/a.ex"), @lib)
    File.write!(Path.join(dir, "test/a_test.exs"), @test)

    File.write!(
      Path.join(dir, "lib/two.ex"),
      "defmodule Shape.Two do\nend\n\ndefmodule Shape.Three do\nend\n"
    )

    :ok
  end

  defp writes(dir) do
    a = Path.join(dir, "lib/shape/a.ex")
    t = Path.join(dir, "test/a_test.exs")
    at = &Path.join(dir, &1)

    [
      {Verbs.Edit, %{edits: [%{file: a, old: "@limit 5", new: "@limit 6"}]}},
      {Verbs.Write, %{file: at.("lib/new.ex"), code: "defmodule Shape.New do\nend\n"}},
      {Verbs.Write, %{file: at.("lib/new.ex"), code: "defmodule Shape.New do\nend\n"}},
      {Verbs.Rename, %{old: "out", new: "outer", files: [a]}},
      {Verbs.Clause, %{verb: "replace", file: a, name_arity: "two/1", head: "n", code: "n + 0"}},
      {Verbs.Clause, %{verb: "rewrite", file: a, name_arity: "two/1", head: "1", code: "def two(1), do: 2"}},
      {Verbs.Clause,
       %{verb: "insert_after", file: a, name_arity: "two/1", head: "1", code: "def two(2), do: 2"}},
      {Verbs.Clause,
       %{verb: "insert_before", file: a, name_arity: "two/1", head: "1", code: "def two(0), do: 0"}},
      {Verbs.Clause, %{verb: "insert_at", file: a, code: "def more, do: 1"}},
      {Verbs.Clause, %{verb: "delete", file: a, name_arity: "two/1", head: "0"}},
      {Verbs.Clause, %{verb: "delete", file: a, name_arity: "more/0"}},
      {Verbs.Clause, %{verb: "visibility", file: a, name_arity: "outer/1", visibility: "private"}},
      {Verbs.Clause, %{verb: "spec", file: a, name_arity: "go/1", code: "go(integer()) :: integer()"}},
      {Verbs.Stmt,
       %{
         verb: "replace",
         file: a,
         name_arity: "go/1",
         head: "x",
         match: "help(x)",
         code: "help(x) + 0 + @limit"
       }},
      {Verbs.Attr, %{verb: "set", file: a, name: "limit", value: "7"}},
      {Verbs.Directive, %{verb: "add", file: a, kind: "alias", target: "Shape.New"}},
      {Verbs.Module, %{verb: "add", file: a, code: "defmodule Shape.B do\nend\n"}},
      {Verbs.Module,
       %{verb: "replace", file: a, module: "Shape.B", code: "defmodule Shape.B do\n  def b, do: 1\nend\n"}},
      {Verbs.Module, %{verb: "layout", file: a}},
      {Verbs.Module, %{verb: "split", file: at.("lib/two.ex")}},
      {Verbs.Block, %{verb: "add", file: t, name: "test", label: "new", code: "assert 3"}},
      {Verbs.Block, %{verb: "replace", file: t, name: "test", label: "new", code: "assert 4"}},
      {Verbs.Block, %{verb: "relabel", file: t, name: "test", label: "new", new_label: "newer"}},
      {Verbs.Block, %{verb: "delete", file: t, name: "test", label: "newer"}}
    ]
  end

  defp moves(dir) do
    a = Path.join(dir, "lib/shape/a.ex")
    at = &Path.join(dir, &1)

    [
      {Verbs.Clause, %{verb: "move", file: a, name_arity: "apart/1", to: at.("lib/shape/c.ex")}},
      {Verbs.Clause, %{verb: "move", file: a, name_arity: "out/1", to: at.("lib/shape/d.ex"), dry_run: true}},
      {Verbs.Block,
       %{
         verb: "move",
         file: at.("test/a_test.exs"),
         label: ["goes"],
         to: at.("test/b_test.exs"),
         as: "Shape.BTest"
       }}
    ]
  end

  defp run!({verbs, params}, dir) do
    assert {:ok, reply} = verbs.run(Map.put(params, :root, dir)), "#{inspect(verbs)} #{inspect(params)}"
    reply
  end

  defp written!(reply, what, versioned \\ true) do
    assert is_binary(reply.did), "#{what}: no did"
    assert [_ | _] = reply.changed, "#{what}: nothing in changed"

    for key <- [:file, :version, :stages, :to, :from],
        do: refute(is_map_key(reply, key), "#{what}: #{key} at the top")

    for entry <- reply.changed do
      assert is_binary(entry.file), "#{what}: an entry with no file"
      assert is_list(entry.stages), "#{what}: #{entry.file} has no stages"
      if versioned, do: assert("sha256:" <> _ = entry.version, "#{what}: #{entry.file} has no version")
    end
  end

  defp moved!(move, what) do
    for key <- [:carried, :published, :left], do: assert(is_list(move[key]), "#{what}: no #{key}")
    assert is_map_key(move, :cycle), "#{what}: no cycle"
  end

  test "every write answers did and changed, each file with its version and stages", %{tmp_dir: dir} do
    for {verbs, params} = write <- writes(dir) do
      written!(run!(write, dir), "#{inspect(verbs)} #{params[:verb]}")
    end
  end

  test "every move answers as a write does, and carried, published, left and cycle", %{tmp_dir: dir} do
    for {verbs, params} = move <- moves(dir) do
      what = "#{inspect(verbs)} #{params.verb}"
      reply = run!(move, dir)
      written!(reply, what, params[:dry_run] != true)
      moved!(reply, what)
    end
  end

  test "a split answers as a write does, and each of its moves as a move", %{tmp_dir: dir} do
    a = Path.join(dir, "lib/shape/a.ex")

    plan = [
      %{to: Path.join(dir, "lib/shape/e.ex"), functions: ["go/1"]},
      %{to: Path.join(dir, "lib/shape/f.ex"), functions: ["out/1"]}
    ]

    reply = run!({Verbs.Clause, %{verb: "split", file: a, plan: plan}}, dir)
    written!(reply, "split")
    assert Enum.map(reply.changed, &Path.basename(&1.file)) == ["e.ex", "f.ex", "a.ex"]
    assert Enum.map(reply.modules, &Path.basename(&1.to)) == ["e.ex", "f.ex"]
    for move <- reply.modules, do: moved!(move, "split to #{move.to}")
  end

  test "a write that changed nothing still names the file, with the version to pass back", %{tmp_dir: dir} do
    file = Path.join(dir, "lib/shape/a.ex")
    reply = run!({Verbs.Write, %{file: file, code: @lib}}, dir)

    assert %{unchanged: true, changed: [%{file: ^file, stages: [], version: version}]} = reply
    assert version == Menard.remember(@lib)
  end
end
