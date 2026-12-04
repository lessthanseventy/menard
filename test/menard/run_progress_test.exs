defmodule Menard.RunProgressTest do
  # MENARD_NOTICE and PATH are the whole VM's: alone
  use ExUnit.Case, async: false

  alias Menard.Run
  alias Menard.Run.Progress

  setup do
    dir =
      Path.join(System.tmp_dir!(), "menard-progress-#{System.pid()}-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(dir, ".mise/tasks"))
    notice = Path.join(dir, "notice")
    File.write!(notice, "")
    System.put_env("MENARD_NOTICE", notice)

    on_exit(fn ->
      System.delete_env("MENARD_NOTICE")
      File.rm_rf!(dir)
    end)

    %{dir: dir, notice: notice}
  end

  @three ~S"""
  echo "ok    first step"
  echo "FAIL  second step"
  echo "      | its screen"
  echo "ok    third step"
  exit 1
  """

  defp e2e_task(dir, body) do
    path = Path.join(dir, ".mise/tasks/e2e")
    File.write!(path, "#!/bin/sh\n#{body}\n")
    File.chmod!(path, 0o755)
  end

  defp lines(notice) do
    notice |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
  end

  test "an e2e run writes a progress line per step as it finishes; the failure's screen is in the result", %{
    dir: dir,
    notice: notice
  } do
    e2e_task(dir, @three)
    assert %{ok: false, failures: [%{screen: "its screen"}]} = Run.result(dir, "e2e", [])

    assert [
             %{"progress" => true, "unit" => "first step", "result" => "ok", "done" => 1},
             %{"unit" => "second step", "result" => "failed", "done" => 2},
             %{"unit" => "third step", "result" => "ok", "done" => 3, "elapsed_s" => _}
           ] = lines(notice)
  end

  test "check's mix tasks are units: one finished at the top is a line, one never finished is the failure", %{
    notice: notice
  } do
    pid = Progress.start(run_id: 9_000_092)

    Progress.lines(pid, [
      "-> Running mix format --check-formatted",
      "<- Ran mix format --check-formatted in 40ms",
      "-> Running mix compile --warnings-as-errors",
      "-> Running mix deps.loadpaths (inside App)",
      "<- Ran mix deps.loadpaths in 2ms (inside App)",
      "-> Running mix test"
    ])

    assert %{running_unit: "compile --warnings-as-errors", last: "format --check-formatted", done: 1} =
             Progress.status(9_000_092)

    Progress.finish(pid, false)

    assert [
             %{"unit" => "format --check-formatted", "result" => "ok", "done" => 1},
             %{
               "unit" => "compile --warnings-as-errors",
               "result" => "failed",
               "failure" => %{"kind" => "step"}
             }
           ] = lines(notice)
  end

  test "run status with no id lists this checkout's runs, newest first; an unknown id says so and lists them",
       %{dir: dir} do
    mine = [9_000_095, 9_000_096]
    other = 9_000_097

    for {id, at, where} <- [{9_000_095, 100, dir}, {9_000_096, 200, dir}, {other, 300, "/elsewhere"}] do
      File.write!(
        Progress.status_file(id),
        JSON.encode!(%{
          dir: where,
          what: "e2e",
          log: "/log/#{id}",
          done: 0,
          failed: [],
          started_at: at,
          last_at: at,
          ended: true,
          pid: "1"
        })
      )
    end

    on_exit(fn -> for id <- [other | mine], do: File.rm(Progress.status_file(id)) end)

    assert [%{run: 9_000_096, what: "e2e", log: "/log/9000096", state: "done"}, %{run: 9_000_095}] =
             Progress.list(dir)

    assert {:ok, %{ok: true, runs: [%{run: 9_000_096}, %{run: 9_000_095}]}} =
             Menard.Verbs.Run.run(%{verb: "status", args: [], dir: dir})

    assert {:ok, %{ok: false, failures: [%{message: "no run kplvhzj4u"}], runs: [%{run: 9_000_096}, _]}} =
             Menard.Verbs.Run.run(%{verb: "status", args: ["kplvhzj4u"], dir: dir})

    pid = Progress.start(run_id: 9_000_098, dir: dir, what: "check", log: "/log/x")
    on_exit(fn -> File.rm(Progress.status_file(9_000_098)) end)
    assert %{run: 9_000_098, what: "check", log: "/log/x", state: "running"} = hd(Progress.list(dir))
    Progress.finish(pid, true)
  end

  test "a run whose process is gone is not running, whatever its file says", %{notice: _notice} do
    File.write!(
      Progress.status_file(9_000_093),
      JSON.encode!(%{
        done: 1,
        failed: [],
        last: "a",
        started_at: 1,
        last_at: 1,
        ended: false,
        pid: "999999999"
      })
    )

    assert %{state: "dead", last: "a", quiet_s: _} = Progress.status(9_000_093)
  end

  test "a test stage says how many tests it has run, counted from ExUnit's dots", %{notice: notice} do
    pid = Progress.start(run_id: 9_000_094, tick: 0)
    Progress.lines(pid, ["-> Running mix test"])
    Progress.lines(pid, [], "....")
    report = "\n\n  1) test something (SomeTest)\n     boom\n"
    Progress.lines(pid, ["", "  1) test something (SomeTest)", "     boom"], report)
    Progress.lines(pid, [], "..?\n")
    Progress.lines(pid, [], "text then dots that are not tests...")

    assert %{state: "running", running_unit: "test", running_for_s: _, tests: 8, tests_failed: 1} =
             Progress.status(9_000_094)

    assert Enum.any?(lines(notice), &match?(%{"result" => "running", "tests" => 5, "failed" => 1}, &1))
    Progress.finish(pid, true)
    assert %{state: "done"} = Progress.status(9_000_094)
  end

  test "a failed test is named, with its place, in a progress line as its report prints", %{notice: notice} do
    pid = Progress.start(run_id: 9_000_096, tick: 1000)
    Progress.lines(pid, ["-> Running mix test"])
    Progress.lines(pid, ["", "  1) test something (SomeTest)"], "\n\n  1) test something (SomeTest)\n")
    refute Enum.any?(lines(notice), &Map.has_key?(&1, "failures"))

    Progress.lines(
      pid,
      ["     test/some_test.exs:12", "     boom"],
      "     test/some_test.exs:12\n     boom\n"
    )

    assert [%{"failed" => 1, "failures" => [failure]}] =
             Enum.filter(lines(notice), &Map.has_key?(&1, "failures"))

    assert failure == %{"kind" => "test", "name" => "something (SomeTest)", "at" => "test/some_test.exs:12"}
    Progress.finish(pid, false)
  end

  test "a compile says its slot wait, its phase and its first error as they print", %{notice: notice} do
    pid = Progress.start(run_id: 9_000_095, phases: true)
    Progress.lines(pid, ["job-slot: all 4 slots busy, waiting"])
    assert %{state: "running", phase: "waiting for a slot", phase_for_s: _} = Progress.status(9_000_095)

    Progress.lines(pid, ["job-slot: got slot 2 after 7s", "==> dep_a", "Compiling 3 files (.ex)"])
    assert %{phase: "compiling 3 files", waited_s: 7} = Progress.status(9_000_095)

    Progress.lines(pid, ["warning: unused variable x", "  lib/a.ex:3", "error: second one"])
    Progress.finish(pid, false)

    sent = lines(notice)
    assert [%{"phase" => "waiting for a slot"}, %{"phase" => "running", "waited_s" => 7} | _] = sent
    assert Enum.any?(sent, &match?(%{"phase" => "compiling dep_a"}, &1))
    assert [first] = Enum.filter(sent, &Map.has_key?(&1, "error"))
    assert first["error"] == "warning: unused variable x"
    assert %{state: "done"} = Progress.status(9_000_095)
  end

  test "a compile's first error is a line that says `error:` or `warning:`, indented or not", %{
    notice: notice
  } do
    cases = [
      # prose that merely starts with the word is not one: a bare word, a module path, a dash
      ["error", "error.foo", "warning - not a diagnostic", "errors: 3"],
      ["  warning: indented, as Elixir prints it"],
      ["error: a mix compile error"],
      ["** (CompileError) boom"],
      ["src/main.zig:3:5: error: expected ';'"]
    ]

    for {text, id} <- Enum.with_index(cases, 96) do
      pid = Progress.start(run_id: id, phases: true)
      Progress.lines(pid, text)
      Progress.finish(pid, false)
    end

    assert for(%{"error" => error} <- lines(notice), do: error) == [
             "  warning: indented, as Elixir prints it",
             "error: a mix compile error",
             "** (CompileError) boom",
             "src/main.zig:3:5: error: expected ';'"
           ]
  end

  test "a check writes a line per alias stage in order, the failing stage last", %{dir: dir, notice: notice} do
    File.write!(Path.join(dir, "mix.exs"), """
    defmodule Staged.MixProject do
      use Mix.Project

      def project,
        do: [app: :staged, version: "0.1.0", aliases: [precommit: ["cmd echo one", "cmd echo two", "cmd sh -c 'exit 1'"]]]
    end
    """)

    assert %{ok: false} = Run.result(dir, "check", [])

    staged = for %{"unit" => "cmd " <> _ = unit} = line <- lines(notice), do: {unit, line["result"]}
    assert staged == [{"cmd echo one", "ok"}, {"cmd echo two", "ok"}, {"cmd sh -c exit 1", "failed"}]
  end

  test "a run with no output of steps writes no progress", %{dir: dir, notice: notice} do
    e2e_task(dir, "echo nothing to see")
    assert %{ok: true} = Run.result(dir, "e2e", [])
    assert lines(notice) == []
  end

  describe "the first failure of a queued run" do
    setup %{dir: dir} do
      bin = Path.join(dir, "bin")
      File.mkdir_p!(bin)
      calls = Path.join(dir, "babylon-calls")
      File.write!(Path.join(bin, "babylon"), "#!/bin/sh\necho \"$@\" >>#{calls}\n")
      File.chmod!(Path.join(bin, "babylon"), 0o755)
      path = System.get_env("PATH")
      System.put_env("PATH", "#{bin}:#{path}")
      on_exit(fn -> System.put_env("PATH", path) end)
      %{calls: calls}
    end

    test "is told to babylon once, at the second step, and passes never", %{dir: dir, calls: calls} do
      e2e_task(dir, @three)
      Run.result(dir, "e2e", [], run_id: 9_000_077, ticket: 5)

      assert [call] = calls |> File.read!() |> String.split("\n", trim: true)
      assert call =~ ~r/^run-queue failed 5 9000077 \{.*second step/
    end

    test "names the run's log on the failure it tells", %{dir: dir, calls: calls} do
      e2e_task(dir, @three)
      %{log: log} = Run.result(dir, "e2e", [], run_id: 9_000_079, ticket: 5)

      assert [call] = calls |> File.read!() |> String.split("\n", trim: true)
      assert call =~ ~s("log":#{Jason.encode!(log)})
    end

    test "a run with no failure tells babylon nothing", %{dir: dir, calls: calls} do
      e2e_task(dir, "echo 'ok    only step'")
      Run.result(dir, "e2e", [], run_id: 9_000_078, ticket: 5)
      refute File.exists?(calls)
    end
  end

  test "--fail-fast ends the run at the failure, its process group gone", %{dir: dir, notice: notice} do
    marker = Path.join(dir, "reached-third")

    e2e_task(dir, """
    echo "ok    first step"
    echo "FAIL  second step"
    sleep 30
    touch #{marker}
    echo "ok    third step"
    """)

    started = System.monotonic_time(:second)
    assert %{ok: false, failures: [%{name: "second step"}]} = Run.result(dir, "e2e", ["--fail-fast"])
    assert System.monotonic_time(:second) - started < 20
    refute File.exists?(marker)
    assert [%{"unit" => "first step"}, %{"unit" => "second step"}] = lines(notice)
  end

  test "status names what a run in flight has done and how long it has been quiet", %{dir: dir} do
    e2e_task(dir, ~S"""
    echo "ok    first step"
    sleep 4
    echo "ok    second step"
    """)

    task = Task.async(fn -> Run.result(dir, "e2e", [], run_id: 9_000_091) end)

    status =
      Enum.find_value(1..40, fn _ ->
        Process.sleep(250)

        case Progress.status(9_000_091) do
          %{done: 1} = s -> s
          _ -> nil
        end
      end)

    assert %{state: "running", last: "first step", failed: [], quiet_s: quiet, elapsed_s: _} = status
    assert is_integer(quiet)
    assert %{ok: true} = Task.await(task, 30_000)
    assert %{state: "done", done: 2} = Progress.status(9_000_091)
    assert Progress.status(4242) == nil
  end
end
