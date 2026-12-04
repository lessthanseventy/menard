defmodule Menard.RunLastTest do
  use ExUnit.Case, async: true

  alias Menard.Run.Last
  alias Menard.Verbs.Run

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    {_, 0} = System.cmd("git", ["init", "-q", dir])

    {_, 0} =
      System.cmd("git", [
        "-C",
        dir,
        "-c",
        "user.name=t",
        "-c",
        "user.email=t@t",
        "commit",
        "-q",
        "--allow-empty",
        "-m",
        "i"
      ])

    File.write!(Path.join(dir, "a.txt"), "a")
    :ok
  end

  defp last(dir, args \\ []) do
    {:ok, out} = Run.run(%{verb: "last", dir: dir, args: args})
    out
  end

  test "the reply of a finished run is answered again while the tree is unchanged", %{tmp_dir: dir} do
    Last.start(dir, "test", ["a_test.exs"])
    Last.finish(dir, "test", ["a_test.exs"], %{ok: true, v: 1, tests: 3})

    assert %{"ok" => true, "tests" => 3, "of" => "test a_test.exs"} = last(dir)
  end

  test "a changed tree makes it stale, naming the command", %{tmp_dir: dir} do
    Last.start(dir, "test", [])
    Last.finish(dir, "test", [], %{ok: true, v: 1})
    File.write!(Path.join(dir, "a.txt"), "b")

    assert %{ok: false, was_ok: true, failures: [%{message: "stale: " <> _}]} = last(dir)
  end

  test "a run of Menard.Run.result is what last answers", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, ".mise/tasks"))
    task = Path.join(dir, ".mise/tasks/e2e")
    File.write!(task, "#!/bin/sh\necho 'ok    one'\n")
    File.chmod!(task, 0o755)
    System.cmd("git", ["-C", dir, "add", "-A"])
    System.cmd("git", ["-C", dir, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "e2e"])

    assert Menard.Run.result(dir, "e2e", [], last: true)[:ok]
    assert %{"ok" => true, "of" => "e2e"} = last(dir)

    # a run a hook makes on its own leaves the record alone
    assert Menard.Run.result(dir, "e2e", ["--only", "x"], [])[:ok]
    assert %{"of" => "e2e"} = last(dir)
  end

  test "a run that raises is closed with its error, not left running", %{tmp_dir: dir} do
    assert_raise RuntimeError, fn -> Last.guard(dir, "test", [], fn -> raise "boom" end) end

    assert %{"ok" => false, "failures" => [%{"message" => "** (RuntimeError) boom" <> _}]} = last(dir)
  end

  test "a reply is of the tree the run started on, even when it was edited meanwhile", %{tmp_dir: dir} do
    Last.start(dir, "test", [])
    File.write!(Path.join(dir, "a.txt"), "edited during the run")
    Last.finish(dir, "test", [], %{ok: true, v: 1})

    assert %{ok: false, failures: [%{message: "stale: " <> _}]} = last(dir)
  end

  test "--wait on a run that goes on answers running when its time is up", %{tmp_dir: dir} do
    Last.start(dir, "check", [])
    {:ok, out} = Run.run(%{verb: "last", dir: dir, args: [], wait: true, timeout: 1})
    assert %{running: true} = out
  end

  test "a run still going says so", %{tmp_dir: dir} do
    Last.start(dir, "check", [])
    assert %{running: true, of: "check"} = last(dir)
  end

  test "the shell takes last: the stored reply is its one JSON line", %{tmp_dir: dir} do
    Last.start(dir, "test", ["a_test.exs"])
    Last.finish(dir, "test", ["a_test.exs"], %{ok: true, v: 1, tests: 3})

    out =
      ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Menard.Run.run(["--in", dir, "last"]) end)

    assert %{"ok" => true, "tests" => 3, "of" => "test a_test.exs"} = out |> String.trim() |> JSON.decode!()
  end

  test "the shell exits 1 on a stored red reply, as on any red run", %{tmp_dir: dir} do
    Last.start(dir, "test", [])
    Last.finish(dir, "test", [], %{ok: false, v: 1, failures: []})

    ExUnit.CaptureIO.capture_io(fn ->
      assert catch_exit(Mix.Tasks.Menard.Run.run(["--in", dir, "last"])) == {:shutdown, 1}
    end)
  end

  test "nothing run says so", %{tmp_dir: dir} do
    assert %{ok: false, failures: [%{message: "no run has been recorded" <> _}]} = last(dir)
  end
end
