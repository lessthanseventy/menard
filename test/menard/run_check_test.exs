defmodule Menard.RunCheckTest do
  # `run check`: the precommit alias or its three steps, one at a time per project. Apart from the
  # other run tests: each is a whole gate of a host's mix, and they run beside each other here.
  use ExUnit.Case, async: true

  alias Menard.Run
  alias Menard.Run.Lock
  alias Menard.Test.Host

  # real mix runs in a tmp project, stretched by the box's load (see Menard.RunTest)
  @moduletag timeout: 150_000
  @moduletag :tmp_dir

  test "check refuses a flag it would not pass on, and names the verb that takes it", %{tmp_dir: dir} do
    Host.mix_project(dir, :flagged)
    # its own repository: tmp_dir is inside this checkout, and a ticket's worktree queues `check` at babylon
    {_, 0} = System.cmd("git", ["-C", dir, "init", "-q"])

    assert {:error, message} = Menard.Verbs.Run.run(%{verb: "check", dir: dir, args: ["--slowest", "30"]})
    assert message =~ "--slowest 30"
    assert message =~ "run test"
  end

  test "check outside a mix project passes its flags on to the project's own check", %{tmp_dir: dir} do
    {_, 0} = System.cmd("git", ["-C", dir, "init", "-q"])
    stub = fn _dir, verb, args -> %{ok: true, v: 1, failures: [], said: Enum.join([verb | args], " ")} end

    assert {:ok, %{said: "check --slowest 30"}} =
             Menard.Verbs.Run.run(%{
               verb: "check",
               dir: dir,
               args: ["--slowest", "30"],
               run: stub,
               wait: true
             })
  end

  test "check with no precommit alias runs format, warnings-as-errors and tests itself", %{tmp_dir: dir} do
    # `run check` is format + warnings-as-errors + tests; a host with no precommit alias still gets them
    Host.mix_project(dir, :plain)

    File.write!(
      Path.join(dir, ".formatter.exs"),
      "[inputs: [\"{mix,.formatter}.exs\", \"{lib,test}/**/*.{ex,exs}\"]]\n"
    )

    File.mkdir_p!(Path.join(dir, "lib"))
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "lib/plain.ex"), "defmodule Plain do\n  def go, do: 1\nend\n")
    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(
      Path.join(dir, "test/plain_test.exs"),
      "defmodule PlainTest do\n  use ExUnit.Case\n  test \"go\", do: assert(Plain.go() == 1)\nend\n"
    )

    result = Menard.Run.result(dir, "check", [])
    assert result.ok, result.tail
    assert result.ran =~ "no precommit alias"
    assert result.tail =~ "Result: 1 passed"

    # its test step's failures are the formatter's, as `run test`'s are: from the prose, a `left:`
    # past one line is not cut to its first line
    File.write!(
      Path.join(dir, "test/plain_test.exs"),
      "defmodule PlainTest do\n  use ExUnit.Case\n  test \"go\", do: assert(Enum.to_list(1..60) == [])\nend\n"
    )

    assert %{ok: false, failures: [failure]} = Menard.Run.result(dir, "check", [])
    assert failure.left =~ "22,\n 23, 24"
  end

  test "check names the precommit step that failed when nothing in its output parses", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "mix.exs"), """
    defmodule Stepped.MixProject do
      use Mix.Project

      def project,
        do: [
          app: :stepped,
          version: "0.1.0",
          aliases: [precommit: ["compile", ~s(cmd sh -c "echo linting ${MIX_DEBUG:-quiet}; echo 'x.sh:3: bad thing'; exit 1"), "test"]]
        ]
    end
    """)

    result = Menard.Run.result(dir, "check", [])
    refute result.ok

    assert [%{kind: "step", at: "mix.exs", step: "cmd sh -c" <> _, message: message}] = result.failures
    assert message =~ "x.sh:3: bad thing"
    # the task trace that names the step stays in precommit's VM: a host's tests running mix read it
    assert message =~ "linting quiet"
    refute message =~ "Mix.Tasks.Cmd.run"
  end

  test "check lists the e2e task's failures by name, whatever task prefix mise puts on the line", %{
    tmp_dir: dir
  } do
    File.write!(Path.join(dir, "mix.exs"), """
    defmodule Prefixed.MixProject do
      use Mix.Project

      def project,
        do: [
          app: :prefixed,
          version: "0.1.0",
          aliases: [precommit: ["cmd sh -c \\"echo '[e2e] FAIL  plan board'; echo '[e2e]       | row one'; echo '[e2e]       | row two'; echo '[e2e] ERROR task failed'; exit 1\\""]]
        ]
    end
    """)

    result = Menard.Run.result(dir, "check", [])
    refute result.ok
    assert [%{kind: "e2e", name: "plan board", screen: "row one\nrow two"}] = result.failures
  end

  test "check answers with its failures in the one shape: a file not formatted, a failing test", %{
    tmp_dir: dir
  } do
    Host.mix_project(dir, :plain)

    File.write!(Path.join(dir, ".formatter.exs"), "[inputs: [\"{lib,test}/**/*.{ex,exs}\"]]\n")
    File.mkdir_p!(Path.join(dir, "lib"))
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "lib/plain.ex"), "defmodule Plain do\n  def   go, do: 1\nend\n")
    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(
      Path.join(dir, "test/plain_test.exs"),
      "defmodule PlainTest do\n  use ExUnit.Case\n\n  test \"go\" do\n    assert Plain.go() == 2\n  end\nend\n"
    )

    # the file a formatter fixes is formatted first, and named; the failing test is the answer
    result = Menard.Run.result(dir, "check", [])
    assert result.formatted == ["lib/plain.ex"]
    refute result.ok

    assert [%{kind: "test", at: "test/plain_test.exs:4", message: "Assertion with == failed", source: source}] =
             result.failures

    assert source =~ "assert Plain.go() == 2"
  end

  test "run check says how many tests were skipped, as run test does", %{tmp_dir: dir} do
    # check reads ExUnit's prose, not menard's formatter: `2 tests, 0 failures, 1 skipped` came back
    # as `tests: 2` and no word of the skip
    File.write!(Path.join(dir, "mix.exs"), """
    defmodule CheckSkips.MixProject do
      use Mix.Project
      def project, do: [app: :check_skips, version: "0.1.0", aliases: [precommit: ["test"]]]
      def cli, do: [preferred_envs: [precommit: :test]]
    end
    """)

    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(Path.join(dir, "test/check_skips_test.exs"), """
    defmodule CheckSkipsTest do
      use ExUnit.Case

      test "runs", do: :ok

      @tag skip: "no toolchain"
      test "skips", do: :ok
    end
    """)

    reply = dir |> Menard.Run.result("check", []) |> Run.lean()
    # the one alias step's wall time and ExUnit's own Finished line ride along in the reply
    assert [%{step: "test", s: s}] = reply.stages
    assert is_float(s)
    assert reply.suite =~ ~r/^Finished in /

    assert Map.drop(reply, [:waited_s, :log, :stages, :suite]) ==
             %{
               ok: true,
               failures: [],
               v: 1,
               tests: 1,
               failed: 0,
               skipped: 1
             }
  end

  @tag :tmp_dir
  test "check formats the project first, and names what it formatted", %{tmp_dir: dir} do
    # Formatting is mechanical: check formats the project first, and names what it did
    File.write!(Path.join(dir, "mix.exs"), """
    defmodule Before.MixProject do
      use Mix.Project
      def project, do: [app: :before, version: "0.1.0", aliases: [precommit: ["format --check-formatted"]]]
    end
    """)

    File.write!(Path.join(dir, ".formatter.exs"), ~s([inputs: ["lib/**/*.ex"]]\n))
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "lib/old.ex"), "defmodule Old do\n  def a,   do: 1\nend\n")

    assert %{ok: true, formatted: ["lib/old.ex"]} = Run.lean(Run.result(dir, "check", []))
    assert File.read!(Path.join(dir, "lib/old.ex")) == "defmodule Old do\n  def a, do: 1\nend\n"
  end

  @tag :tmp_dir
  test "one check at a time in a project: the next waits, and says how long", %{tmp_dir: dir} do
    # two sessions' gates in one checkout race in its _build and tmp/: a check waits for the one
    # already running, and says so; a lock its holder left behind dead is no wait
    lock = Path.join(dir, "_build/.menard-check.lock")
    File.mkdir_p!(Path.dirname(lock))
    run = %{dir: dir, deadline: nil}
    check = fn -> %{ok: true} end

    holder = Port.open({:spawn, "sleep 3"}, [])
    {:os_pid, pid} = Port.info(holder, :os_pid)
    File.write!(lock, to_string(pid))
    assert %{waited: waited} = Lock.one_at_a_time(run, check)
    assert waited >= 2
    refute File.exists?(lock)

    File.write!(lock, "999999999")
    refute Map.has_key?(Lock.one_at_a_time(run, check), :waited)

    # this VM's own, its check gone (killed at a deadline, its `after` never run): no wait
    File.write!(lock, System.pid())
    refute Map.has_key?(Lock.one_at_a_time(run, check), :waited)
    # a dead holder's lock is moved aside to be taken (a rename only one waiter wins), then gone
    assert Path.wildcard(lock <> ".*") == []
  end

  @tag :tmp_dir
  test "a run still held past this one's deadline is said, nothing run and the lock left", %{tmp_dir: dir} do
    lock = Path.join(dir, "_build/.menard-check.lock")
    File.mkdir_p!(Path.dirname(lock))

    holder = Port.open({:spawn, "sleep 30"}, [])
    {:os_pid, pid} = Port.info(holder, :os_pid)
    File.write!(lock, to_string(pid))

    past = System.monotonic_time(:millisecond) - 1
    ran = fn -> flunk("ran beside a held lock") end

    assert %{ok: false, failures: [%{message: message}]} =
             Lock.one_at_a_time(%{dir: dir, deadline: past}, ran)

    assert message =~ "another run"
    assert File.read!(lock) == to_string(pid)
    Port.close(holder)
  end

  @tag :tmp_dir
  test "a run killed while it holds the lock leaves none behind for another VM to wait on", %{tmp_dir: dir} do
    # the MCP server kills a call at its deadline and lives on: its OS pid in the lock is alive, so a
    # CLI run, in a VM of its own, waited on it for good
    lock = Path.join(dir, "_build/.menard-check.lock")
    test = self()

    holder =
      spawn(fn ->
        Lock.one_at_a_time(%{dir: dir, deadline: nil}, fn ->
          send(test, :holding)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :holding, 5_000
    assert File.exists?(lock)
    Process.exit(holder, :kill)

    assert gone?(lock, 50)
  end

  @tag :tmp_dir
  test "a run killed while its command runs takes the command's process group with it", %{tmp_dir: dir} do
    # the lock is freed for the next run, which must not race the killed run's mix in _build
    lock = Path.join(dir, "_build/.menard-check.lock")
    pidfile = Path.join(dir, "child.pid")
    test = self()

    holder =
      spawn(fn ->
        Lock.one_at_a_time(%{dir: dir, deadline: nil}, fn ->
          send(test, :holding)
          Menard.host_cmd(dir, ["sh", "-c", "echo $$ > child.pid; sleep 60"])
        end)
      end)

    assert_receive :holding, 5_000
    pid = await_pid(pidfile, 250)
    assert alive?(pid)
    Process.exit(holder, :kill)

    assert gone?(lock, 100)
    assert dead?(pid, 100)
  end

  @tag :tmp_dir
  test "a host command of another process in the project survives the run being killed", %{tmp_dir: dir} do
    test = self()

    holder =
      spawn(fn ->
        Lock.one_at_a_time(%{dir: dir, deadline: nil}, fn ->
          send(test, :holding)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :holding, 5_000

    spawn(fn -> Menard.host_cmd(dir, ["sh", "-c", "echo $$ > other.pid; sleep 60"]) end)
    pid = await_pid(Path.join(dir, "other.pid"), 250)
    Process.exit(holder, :kill)

    assert gone?(Path.join(dir, "_build/.menard-check.lock"), 100)
    Process.sleep(300)
    assert alive?(pid)
    System.cmd("kill", ["-KILL", pid])
  end

  defp dead?(_pid, 0), do: false
  defp dead?(pid, tries), do: not alive?(pid) or (Process.sleep(20) == :ok and dead?(pid, tries - 1))

  defp await_pid(file, 0), do: flunk("no pid in #{file}")

  defp await_pid(file, tries) do
    case File.read(file) do
      {:ok, text} when text != "" -> String.trim(text)
      _ -> Process.sleep(20) && await_pid(file, tries - 1)
    end
  end

  defp alive?(pid), do: match?({_, 0}, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))

  defp gone?(_file, 0), do: false
  defp gone?(file, tries), do: not File.exists?(file) or (Process.sleep(20) == :ok and gone?(file, tries - 1))

  @tag :tmp_dir
  test "a run that waits on another says so, naming the holder", %{tmp_dir: dir} do
    lock = Path.join(dir, "_build/.menard-check.lock")
    File.mkdir_p!(Path.dirname(lock))
    holder = Port.open({:spawn, "sleep 30"}, [])
    {:os_pid, pid} = Port.info(holder, :os_pid)
    File.write!(lock, to_string(pid))

    soon = System.monotonic_time(:millisecond) + 1_500

    said =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert %{ok: false, exit: 124} =
                 Lock.one_at_a_time(%{dir: dir, deadline: soon}, fn -> flunk("ran") end)
      end)

    assert said =~ "waiting for another run in this project (pid #{pid})"
    Port.close(holder)
  end

  @tag :tmp_dir
  test "a test run waits for a run already in the project, as a check does", %{tmp_dir: dir} do
    # ExUnit gives a test the same tmp/ directory in every run of a checkout, and clears it as the
    # test starts: a second run beside the first deleted the files its tests were reading
    Host.mix_project(dir, :locked_test)
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(
      Path.join(dir, "test/a_test.exs"),
      "defmodule ATest do\n  use ExUnit.Case\n  test \"a\", do: :ok\nend\n"
    )

    lock = Path.join(dir, "_build/.menard-check.lock")
    File.mkdir_p!(Path.dirname(lock))

    release = Path.join(dir, "release")
    holder = Port.open({:spawn, "sh -c 'while [ ! -e #{release} ]; do sleep 0.05; done'"}, [])
    {:os_pid, pid} = Port.info(holder, :os_pid)
    File.write!(lock, to_string(pid))

    run = Task.async(fn -> Run.result(dir, "test", []) end)
    assert polling?(run.pid, 500), "the run never waited on the lock"
    File.write!(release, "")

    assert %{ok: true, waited: waited} = Task.await(run, 60_000)
    assert waited >= 1
  end

  # asleep between two polls of the lock: it has met the holder and is waiting on it
  defp polling?(_pid, 0), do: false

  defp polling?(pid, tries) do
    match?({:current_function, {Process, :sleep, 1}}, Process.info(pid, :current_function)) or
      (Process.sleep(20) == :ok and polling?(pid, tries - 1))
  end
end
