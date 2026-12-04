defmodule Menard.RunAgainTest do
  use ExUnit.Case, async: true

  alias Menard.Run.Again
  alias Menard.Verbs.Run

  @ex %{kind: "test", name: "test a", at: "test/a_test.exs:5", message: "boom"}
  @ex_b %{kind: "test", name: "test b", at: "test/b_test.exs:9", message: "boom"}
  @e2e %{kind: "e2e", name: "login (2)", screen: "x"}

  @moduletag :tmp_dir

  defp red(dir, verb, args, failures),
    do: Again.remember(dir, verb, args, %{ok: failures == [], failures: failures, tests: 3})

  defp again(dir, args, reply \\ %{ok: true, failures: [], tests: 1}) do
    me = self()

    runner = fn _dir, verb, args ->
      send(me, {:ran, verb, args})
      reply
    end

    {:ok, out} = Run.run(%{verb: "again", dir: dir, args: args, run: runner})
    out
  end

  test "reruns exactly the failing ExUnit test and the failing e2e section", %{tmp_dir: dir} do
    red(dir, "test", [], [@ex])
    red(dir, "e2e", [], [@e2e])

    out = again(dir, [])

    assert_received {:ran, "test", ["test/a_test.exs:5"]}
    assert_received {:ran, "e2e", ["--only", "^(login\\ \\(2\\))$"]}
    refute_received {:ran, _, _}
    assert out.ok
  end

  test "--wider runs the failing tests' whole files", %{tmp_dir: dir} do
    red(dir, "test", [], [@ex, @ex_b])

    again(dir, ["--wider"])

    assert_received {:ran, "test", ["test/a_test.exs", "test/b_test.exs"]}
  end

  test "a failing zig test is rerun by its name", %{tmp_dir: dir} do
    red(dir, "test", [], [%{kind: "test", name: "parses x", message: "no"}])

    again(dir, [])

    assert_received {:ran, "test", ["--test-filter", "parses x"]}
  end

  test "nothing failed: says so and runs nothing", %{tmp_dir: dir} do
    out = again(dir, [])

    assert %{ok: true, ran: []} = out
    assert out.said =~ "nothing failed"
    refute_received {:ran, _, _}
  end

  test "a red rerun keeps its failure", %{tmp_dir: dir} do
    red(dir, "test", [], [@ex])

    out = again(dir, [], %{ok: false, failures: [@ex], tests: 1})

    refute out.ok
    assert Again.plan(dir, false) == [{"test", ["test/a_test.exs:5"]}]
  end

  @tag skip: System.find_executable("mise") == nil && "needs mise on PATH"
  test "--wider runs the failing files and the failing e2e section, plus smoke where the repo has it",
       %{tmp_dir: dir} do
    task = Path.join(dir, ".mise/tasks/smoke")
    File.mkdir_p!(Path.dirname(task))
    File.write!(task, "#!/bin/sh\ntrue\n")
    File.chmod!(task, 0o755)
    red(dir, "test", [], [@ex])
    red(dir, "e2e", [], [@e2e])

    again(dir, ["--wider"])

    assert_received {:ran, "test", ["test/a_test.exs"]}
    assert_received {:ran, "e2e", ["--only", _]}
    assert_received {:ran, "smoke", []}
    refute_received {:ran, _, _}
  end

  test "a rerun that passes forgets its failure in the run that ran it, queued or not", %{tmp_dir: dir} do
    red(dir, "e2e", [], [@e2e])
    [{"e2e", args}] = Again.plan(dir, false)

    Again.remember(dir, "e2e", args, %{ok: true, failures: [], tests: 1})
    assert Again.plan(dir, false) == []

    red(dir, "test", [], [@ex])
    Again.remember(dir, "test", ["test/a_test.exs:5"], %{ok: true, failures: [], tests: 1})
    assert Again.plan(dir, false) == []

    red(dir, "test", [], [%{kind: "test", name: "parses x", at: "src/x.zig:12", message: "no"}])
    Again.remember(dir, "test", ["--test-filter", "parses x"], %{ok: true, failures: [], tests: 1})
    assert Again.plan(dir, false) == []

    red(dir, "e2e", [], [%{kind: "e2e", name: "a|b", screen: "x"}, @e2e])
    [{"e2e", args}] = Again.plan(dir, false)
    Again.remember(dir, "e2e", args, %{ok: true, failures: [], tests: 1})
    assert Again.plan(dir, false) == []
  end

  test "a run of one test's line leaves the file's other failures", %{tmp_dir: dir} do
    other = %{kind: "test", name: "test c", at: "test/a_test.exs:20", message: "boom"}
    red(dir, "test", [], [@ex, other])

    Again.remember(dir, "test", ["test/a_test.exs:5"], %{ok: true, failures: [], tests: 1})

    assert Again.plan(dir, false) == [{"test", ["test/a_test.exs:20"]}]
  end

  test "a check that stopped before its tests, or was queued, forgets nothing", %{tmp_dir: dir} do
    red(dir, "test", [], [@ex])

    red(dir, "check", [], [%{kind: "compile", message: "no", at: "lib/a.ex:1"}])
    Again.remember(dir, "check", [], %{queued: true, ok: false})
    red(dir, "check", [], [%{kind: "timeout", message: "slow"}])

    assert Again.plan(dir, false) == [{"test", ["test/a_test.exs:5"]}]
  end

  test "a check stopped by warnings, with no test count, forgets nothing", %{tmp_dir: dir} do
    red(dir, "test", [], [@ex])

    Again.remember(dir, "check", [], %{
      ok: false,
      failures: [%{kind: "warning", message: "unused", at: "lib/a.ex:1"}]
    })

    assert Again.plan(dir, false) == [{"test", ["test/a_test.exs:5"]}]
  end

  test "a crashed zig test is remembered by name", %{tmp_dir: dir} do
    red(dir, "test", [], [%{kind: "crash", name: "dies", message: "signal 11"}])

    assert Again.plan(dir, false) == [{"test", ["--test-filter", "dies"]}]
  end

  test "a refused rerun is the refusal, not a crash", %{tmp_dir: dir} do
    red(dir, "e2e", [], [@e2e])

    assert {:error, message} = Run.run(%{verb: "again", dir: dir, args: [], committed: true})
    assert message =~ "--committed"
  end

  test "a run of one file leaves another file's failure; a whole green run clears it", %{tmp_dir: dir} do
    red(dir, "test", [], [@ex, @ex_b])
    red(dir, "test", ["test/a_test.exs"], [])
    assert Again.plan(dir, false) == [{"test", ["test/b_test.exs:9"]}]

    red(dir, "test", [], [])
    assert Again.plan(dir, false) == []
  end
end
