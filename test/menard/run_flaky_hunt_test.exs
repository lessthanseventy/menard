defmodule Menard.RunFlakyHuntTest do
  # `run test --flaky`: files repeated by seed, order and load. Real mix runs in a tmp project, apart
  # from the other run tests (each is several runs of a host's mix).
  use ExUnit.Case, async: true

  alias Menard.Run
  alias Menard.Run.Flaky
  alias Menard.Run.Slot
  alias Menard.Test.Host

  @moduletag timeout: 300_000
  @moduletag :tmp_dir

  defp project(dir) do
    Host.mix_project(dir, :hunt)
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()\n")
  end

  test "a test that fails one run in three is named with its rate and a seed that reproduces it", %{
    tmp_dir: dir
  } do
    project(dir)

    File.write!(Path.join(dir, "test/third_test.exs"), """
    defmodule ThirdTest do
      use ExUnit.Case

      test "steady", do: assert(true)

      test "one in three" do
        assert rem(ExUnit.configuration()[:seed], 3) != 0
      end
    end
    """)

    # six runs, seeds 1, 7920, 15839, 23758, 31677, 39596: the 2nd and 5th are multiples of three
    reply = Run.lean(Run.result(dir, "test", ["--flaky", "--runs", "6", "test/third_test.exs"]))

    assert %{ok: false, runs: 6, results: results, failures: [failure]} = reply
    assert %{name: "one in three", kind: "flaky", message: message} = failure
    assert message =~ "passed 4 of 6 runs"

    assert %{steady: 1} = reply

    assert [
             %{
               name: "one in three",
               runs: 6,
               passes: 4,
               miss: %{seed: seed, order: "with neighbours", load: false}
             }
           ] = results

    assert seed == 7920

    # the seed it names fails the test again, run on its own
    assert %{ok: false} =
             Run.lean(Run.result(dir, "test", ["--seed", Integer.to_string(seed), "test/third_test.exs"]))
  end

  test "a steady test passes every run, the loaded one too", %{tmp_dir: dir} do
    project(dir)

    File.write!(
      Path.join(dir, "test/steady_test.exs"),
      "defmodule SteadyTest do\n  use ExUnit.Case\n  test \"a\", do: :ok\nend\n"
    )

    File.write!(
      Path.join(dir, "test/other_test.exs"),
      "defmodule OtherTest do\n  use ExUnit.Case\n  test \"b\", do: :ok\nend\n"
    )

    assert %{ok: true, runs: 5, steady: 1, results: []} =
             Run.lean(Run.result(dir, "test", ["--flaky", "--runs", "5", "test/steady_test.exs"]))
  end

  # the run whose seed is `killed_seed` ends the mix as the deadline's `timeout` does (exit 124),
  # so the runs before it are what the hunt has to keep
  defp killed_at(dir, killed_seed) do
    project(dir)

    File.write!(Path.join(dir, "test/killed_test.exs"), """
    defmodule KilledTest do
      use ExUnit.Case
      test "a", do: if(ExUnit.configuration()[:seed] == #{killed_seed}, do: System.halt(124))
    end
    """)

    Run.lean(Run.result(dir, "test", ["--flaky", "--runs", "6", "test/killed_test.exs"], timeout: 300_000))
  end

  test "a hunt the deadline stops keeps the runs it finished and says it was stopped", %{tmp_dir: dir} do
    reply = killed_at(dir, Flaky.seed(2))

    assert %{ok: false, runs: 2, steady: 1, results: [], failures: [], stopped: stopped} = reply
    assert stopped == "stopped at the deadline after 2 of 6 runs, none failed"
  end

  # a test fails and another is still running when the kill lands: the formatter's snapshot lists
  # the failure first and the running test after it. The fixture kills itself once the snapshot
  # holds both, so nothing here rests on how long a snapshot takes
  test "a hunt the deadline stops after a test failed does not count that round", %{tmp_dir: dir} do
    project(dir)

    File.write!(Path.join(dir, "test/killed_test.exs"), """
    defmodule FailsTest do
      use ExUnit.Case, async: true
      test "fails", do: flunk("boom")
    end

    defmodule KilledTest do
      use ExUnit.Case, async: true

      defp snapshot_holds_both? do
        with {:ok, bin} <- File.read(System.get_env("MENARD_EXUNIT_OUT")),
             %{failures: [_ | _], running: [_ | _]} <- :erlang.binary_to_term(bin),
             do: true,
             else: (_ -> false)
      end

      defp wait_for_snapshot(0), do: :ok
      defp wait_for_snapshot(n), do: if(snapshot_holds_both?(), do: :ok, else: (receive do after 50 -> wait_for_snapshot(n - 1) end))

      test "a" do
        if ExUnit.configuration()[:seed] == #{Flaky.seed(1)} do
          wait_for_snapshot(400)
          System.halt(124)
        end
      end
    end
    """)

    reply =
      Run.lean(Run.result(dir, "test", ["--flaky", "--runs", "6", "test/killed_test.exs"], timeout: 300_000))

    assert %{ok: false, stopped: "stopped at the deadline after 1 of 6 runs, 1 test missed", results: [fails]} =
             reply

    assert %{name: "fails", runs: 1} = fails
  end

  test "a round is not started when the longest so far no longer fits before the deadline" do
    refute Flaky.no_time_for_another?(nil, 300, 1_000)
    refute Flaky.no_time_for_another?(2_000, 0, 1_999)
    refute Flaky.no_time_for_another?(2_000, 300, 1_700)
    assert Flaky.no_time_for_another?(2_000, 300, 1_701)
    assert Flaky.no_time_for_another?(2_000, 300, 2_500)
  end

  test "a hunt the deadline stops in its first run says none finished", %{tmp_dir: dir} do
    assert %{ok: false, steady: 0, stopped: "stopped at the deadline after 0 of 6 runs, none failed"} =
             killed_at(dir, Flaky.seed(0))
  end

  test "a file of a language it cannot repeat is refused by name", %{tmp_dir: dir} do
    project(dir)
    File.write!(Path.join(dir, "run.sh"), "")

    assert %{ok: false, failures: [%{message: message}]} =
             Run.lean(Run.result(dir, "test", ["--flaky", "run.sh"]))

    assert message =~ "run.sh"
    assert message =~ "shell"
  end

  test "a .zsh file repeats the e2e task: a step that fails one run in two is named with its run's load", %{
    tmp_dir: dir
  } do
    File.mkdir_p!(Path.join(dir, ".mise/tasks"))
    task = Path.join(dir, ".mise/tasks/e2e")

    File.write!(task, """
    #!/bin/sh
    echo x >> "#{dir}/count"
    if [ "$(wc -l < "#{dir}/count")" -eq 2 ]; then echo "FAIL  second run"; echo "      | screen"; exit 1; fi
    """)

    File.chmod!(task, 0o755)

    assert %{ok: false, runs: 3, note: note, results: [result], failures: [failure]} =
             reply = Run.lean(Run.result(dir, "test", ["--flaky", "--runs", "3", "e2e.zsh"]))

    assert note =~ "no seed"
    refute Map.has_key?(reply, :steady)
    assert %{name: "second run", runs: 3, passes: 2, miss: %{seed: nil, load: false}} = result
    assert %{kind: "flaky", message: "passed 2 of 3 runs; first miss: unloaded: screen"} = failure
  end

  test "an e2e step is counted missed only in the runs that printed its failure", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, ".mise/tasks"))
    task = Path.join(dir, ".mise/tasks/e2e")

    File.write!(task, """
    #!/bin/sh
    echo x >> "#{dir}/count"
    case "$(wc -l < "#{dir}/count")" in
      2) echo "FAIL  step a"; exit 1 ;;
      4) echo "FAIL  step b"; exit 1 ;;
    esac
    """)

    File.chmod!(task, 0o755)

    assert %{ok: false, results: [a, b]} =
             Run.lean(Run.result(dir, "test", ["--flaky", "--runs", "4", "e2e.zsh"]))

    assert %{name: "step a", runs: 4, passes: 3} = a
    assert %{name: "step b", runs: 4, passes: 3} = b
  end

  test "the e2e task is repeated alone, not beside test files", %{tmp_dir: dir} do
    project(dir)

    assert %{ok: false, failures: [%{message: message}]} =
             Run.lean(Run.result(dir, "test", ["--flaky", "e2e.zsh", "test/a_test.exs"]))

    assert message =~ "e2e task alone"
  end

  test "a flag only the e2e task takes is refused beside test files, not dropped", %{tmp_dir: dir} do
    project(dir)

    assert %{ok: false, failures: [%{message: message}]} =
             Run.lean(Run.result(dir, "test", ["--flaky", "--only", "x", "test/a_test.exs"]))

    assert message =~ "e2e"
  end

  test "a command under load has its busy loops beside it, and they are gone when it ends" do
    # $PPID is the shell that wraps the command: its children are the two loops (pgrep leaves itself out)
    [exe | args] = Slot.loaded(["sh", "-c", "pgrep -P $PPID"], 2)
    {out, 0} = System.cmd(exe, args)
    pids = String.split(out)
    assert length(pids) == 2

    Enum.reduce_while(1..50, pids, fn _, _ ->
      alive = Enum.filter(pids, &File.exists?("/proc/#{&1}"))
      if alive == [], do: {:halt, []}, else: Process.sleep(100) && {:cont, alive}
    end)
    |> then(&assert(&1 == [], "busy loops left running"))

    assert Slot.loaded(["true"], 0) == ["true"]
  end

  test "the suite holds the busy loops to MENARD_LOAD_CAP, whatever a run asks for" do
    assert System.get_env("MENARD_LOAD_CAP") == "1"
    assert Slot.load_count(7) == 1
    assert Slot.load_count(1) == 1
  end

  test "--runs takes a number of one or more", %{tmp_dir: dir} do
    project(dir)

    for bad <- ["x", "0"] do
      assert %{ok: false, failures: [%{message: "--runs takes" <> _}]} =
               Run.lean(Run.result(dir, "test", ["--flaky", "--runs", bad, "test/a_test.exs"]))
    end
  end

  test "--changed repeats the test files this branch changed against main", %{tmp_dir: dir} do
    project(dir)

    git = fn args ->
      {_, 0} = System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t" | args], cd: dir)
    end

    git.(["init", "-q", "-b", "main"])

    File.write!(
      Path.join(dir, "test/old_test.exs"),
      "defmodule OldTest do\n  use ExUnit.Case\n  test \"old\", do: :ok\nend\n"
    )

    git.(["add", "-A"])
    git.(["commit", "-qm", "base"])
    git.(["checkout", "-qb", "branch"])

    File.write!(
      Path.join(dir, "test/new_test.exs"),
      "defmodule NewTest do\n  use ExUnit.Case\n  test \"new\", do: :ok\nend\n"
    )

    git.(["add", "-A"])
    git.(["commit", "-qm", "new"])

    assert %{ok: true, runs: 2, steady: 1, results: []} =
             Run.lean(Run.result(dir, "test", ["--flaky", "--changed", "--runs", "2"]))

    git.(["checkout", "-q", "main"])

    assert %{ok: false, failures: [%{message: "--changed: no test file changed" <> _}]} =
             Run.lean(Run.result(dir, "test", ["--flaky", "--changed"]))
  end

  test "a hunt names no files: refused, not green", %{tmp_dir: dir} do
    project(dir)
    assert %{ok: false, failures: [%{message: message}]} = Run.lean(Run.result(dir, "test", ["--flaky"]))
    assert message =~ "--flaky takes the test files"
  end

  test "seeds differ run to run and repeat across hunts" do
    seeds = Enum.map(0..5, &Flaky.seed/1)
    assert length(Enum.uniq(seeds)) == 6
    assert seeds == Enum.map(0..5, &Flaky.seed/1)
  end
end
