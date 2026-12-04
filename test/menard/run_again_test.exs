defmodule Menard.RunAgainTest do
  use ExUnit.Case, async: true

  alias Menard.Run.Again
  alias Menard.Verbs.Run

  @ex %{kind: "test", name: "test a", at: "test/a_test.exs:5", message: "boom"}
  @ex_b %{kind: "test", name: "test b", at: "test/b_test.exs:9", message: "boom"}
  @e2e %{kind: "e2e", name: "login (2)", screen: "x"}

  @moduletag :tmp_dir

  defp red(dir, verb, args, failures), do: Again.remember(dir, verb, args, %{ok: false, failures: failures})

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

  test "a pass forgets its failure, a red keeps it", %{tmp_dir: dir} do
    red(dir, "test", [], [@ex])
    again(dir, [])
    assert Again.plan(dir, false) == []

    red(dir, "test", [], [@ex])
    out = again(dir, [], %{ok: false, failures: [@ex], tests: 1})
    refute out.ok
    assert Again.plan(dir, false) == [{"test", ["test/a_test.exs:5"]}]
  end

  test "a run of one file leaves another file's failure; a whole green run clears it", %{tmp_dir: dir} do
    red(dir, "test", [], [@ex, @ex_b])
    red(dir, "test", ["test/a_test.exs"], [])
    assert Again.plan(dir, false) == [{"test", ["test/b_test.exs:9"]}]

    red(dir, "test", [], [])
    assert Again.plan(dir, false) == []
  end
end
