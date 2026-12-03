defmodule Menard.RunSlotTest do
  use ExUnit.Case, async: true

  alias Menard.MCP.Reply
  alias Menard.Run.Slot
  alias Menard.Test.Host
  alias Menard.Verbs

  @moduletag :tmp_dir
  @moduletag timeout: 150_000

  setup %{tmp_dir: dir} do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    # this test's runs only: a fake job-slot first on their PATH, and the pool not switched off
    Process.put(:menard_slot_env, [{"MENARD_NO_SLOT", nil}, {"PATH", bin <> ":" <> System.get_env("PATH")}])

    %{bin: bin}
  end

  defp fake_slot(bin, body) do
    file = Path.join(bin, "job-slot")
    File.write!(file, "#!/bin/sh\n" <> body)
    File.chmod!(file, 0o755)
  end

  test "a run that waited for a slot says how long, and the pool lines are not in its output",
       %{tmp_dir: dir, bin: bin} do
    fake_slot(bin, """
    echo "job-slot: all 3 slots busy, waiting" >&2
    echo "job-slot: got slot 1 after 7s" >&2
    echo ran-in-slot >>"#{dir}/slot.log"
    exec "$@"
    """)

    project = Path.join(dir, "p")
    File.mkdir_p!(project)
    Host.mix_project(project, :slotted)
    File.mkdir_p!(Path.join(project, "test"))
    File.write!(Path.join(project, "test/test_helper.exs"), "ExUnit.start()\n")

    reply = Menard.Run.result(project, "test", [])

    assert reply.ok, inspect(reply)
    assert reply.waited_s == 7
    assert File.read!(Path.join(dir, "slot.log")) =~ "ran-in-slot"
    refute inspect(reply) =~ "job-slot:"
  end

  test "credo and e2e start behind job-slot too", %{tmp_dir: dir, bin: bin} do
    fake_slot(bin, """
    echo "$*" >>"#{dir}/slot.log"
    exec "$@"
    """)

    project = Path.join(dir, "p")
    File.mkdir_p!(Path.join(project, "deps/credo"))
    Host.mix_project(project, :slotted_heavy)
    task = Path.join(project, ".mise/tasks/e2e")
    File.mkdir_p!(Path.dirname(task))
    File.write!(task, "#!/bin/sh\necho e2e-ran\n")
    File.chmod!(task, 0o755)

    Menard.Run.result(project, "credo", [])
    Menard.Run.result(project, "e2e", [])

    # the commands as the pool was handed them: the tmp_dir (in `mise exec -C DIR`) is named after
    # this test and holds both "credo" and "e2e", so a bare word would match either run's line
    log = File.read!(Path.join(dir, "slot.log"))
    assert log =~ "mix credo --format json"
    # `mise` is its full path here: `.../mise run e2e`
    assert log =~ "mise run e2e"
  end

  test "with no job-slot on PATH the run goes as before, with no waited_s", %{tmp_dir: dir} do
    project = Path.join(dir, "p")
    File.mkdir_p!(project)
    Host.mix_project(project, :unslotted)

    path =
      System.get_env("PATH")
      |> String.split(":")
      |> Enum.reject(&File.exists?(Path.join(&1, "job-slot")))
      |> Enum.join(":")

    Process.put(:menard_slot_env, [{"MENARD_NO_SLOT", nil}, {"PATH", path}])

    reply = Menard.Run.result(project, "compile", [])
    assert reply.ok
    refute Map.has_key?(reply, :waited_s)
  end

  test "a focused run (compile, test of files, credo --changed) never enters the pool", %{
    tmp_dir: dir,
    bin: bin
  } do
    fake_slot(bin, """
    echo "job-slot: all 3 slots busy, waiting" >&2
    exec sleep 30
    """)

    project = Path.join(dir, "p")
    File.mkdir_p!(project)
    Host.mix_project(project, :focused)

    reply = Menard.Run.result(project, "compile", [], timeout: 60_000)

    assert reply.ok, inspect(reply)
    refute Map.has_key?(reply, :queued)
    refute Map.has_key?(reply, :waited_s)
  end

  test "wrap/2 takes the pool's switch and PATH from the env it is given before the VM's", %{bin: bin} do
    fake_slot(bin, "exec \"$@\"\n")
    slot = Path.join(bin, "job-slot")

    assert Slot.wrap(["x"], [{"MENARD_NO_SLOT", nil}, {"PATH", bin}]) == [slot, "x"]
    assert Slot.wrap(["x"], [{"MENARD_NO_SLOT", "1"}, {"PATH", bin}]) == ["x"]
    assert Slot.wrap(["x"], [{"MENARD_NO_SLOT", nil}, {"PATH", "/nonexistent"}]) == ["x"]
  end

  test "what a run names tells a small check from a big run" do
    assert Menard.Run.focused?("test", ["test/a_test.exs"])
    assert Menard.Run.focused?("test", ["test/a_test.exs:12", "--seed", "0"])
    assert Menard.Run.focused?("test", ["src/app_test.zig"])
    assert Menard.Run.focused?("compile", [])
    assert Menard.Run.focused?("credo", ["--changed"])

    refute Menard.Run.focused?("test", [])
    refute Menard.Run.focused?("test", ["--test-filter", "name"])
    refute Menard.Run.focused?("check", [])
    refute Menard.Run.focused?("e2e", ["--only", "x"])
    refute Menard.Run.focused?("credo", [])
  end

  test "a small check over its budget says where its time went" do
    assert %{slow: slow} = Menard.Run.slow_said(%{ok: true, waited: 30}, 75)
    assert slow =~ "75s"
    assert slow =~ "30s waiting for another run's lock"
    assert slow =~ "45s compiling and running"
    assert Menard.Run.slow_said(%{ok: true}, 59) == %{ok: true}
  end

  test "a run killed by its deadline while queued says it was queued", %{tmp_dir: dir, bin: bin} do
    fake_slot(bin, """
    echo "job-slot: all 3 slots busy, waiting" >&2
    exec sleep 30
    """)

    project = Path.join(dir, "p")
    File.mkdir_p!(project)
    Host.mix_project(project, :queued)

    reply = Menard.Run.result(project, "check", [], timeout: 2_000)

    refute reply.ok
    assert reply.queued
    refute Map.has_key?(reply, :waited_s)
  end

  test "a test run killed by its deadline while queued says it never started", %{tmp_dir: dir, bin: bin} do
    fake_slot(bin, """
    echo "job-slot: all 3 slots busy, waiting" >&2
    exec sleep 30
    """)

    project = Path.join(dir, "p")
    File.mkdir_p!(project)
    Host.mix_project(project, :queued_test)

    reply = Menard.Run.result(project, "test", [], timeout: 2_000)

    assert reply.queued
    assert [%{kind: "timeout", message: message}] = reply.failures
    assert message =~ "never started"
    assert message =~ "waiting for a job slot"
    refute message =~ "did not finish"
  end

  test "every writing verb's then-run is bound by the call's deadline, not by the verb's own" do
    # clause's own deadline is 90s; its `then` lifts the call to the run's 600s
    assert Reply.run_bound(90_000, Verbs.Clause, %{then: "check"}) == 580_000
    assert Reply.run_bound(600_000, Verbs.Edit, %{then: "compile"}) == 580_000
  end

  test "an edit in two projects, both stuck in the queue, shares one deadline across their runs", %{
    bin: bin
  } do
    # outside this repo's worktree, where a `check` would be handed to babylon's queue instead
    dir = Path.join(System.tmp_dir!(), "menard-slot-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    # each run's deadline is `timeout`'s argument, its parent's: given, not timed
    given = Path.join(dir, "given")

    fake_slot(bin, """
    ps -o args= -p $PPID >>"#{given}"
    echo "job-slot: all 3 slots busy, waiting" >&2
    exec sleep 60
    """)

    for name <- ~w(a b) do
      project = Path.join(dir, name)
      File.mkdir_p!(Path.join(project, "lib"))
      Host.mix_project(project, String.to_atom(name))
      File.write!(Path.join(project, "lib/e.ex"), "defmodule E#{name} do\n  def a, do: 1\nend\n")
    end

    Process.put(:menard_cwd, dir)

    params = %{
      root: dir,
      edits: for(name <- ~w(a b), do: %{file: "#{name}/lib/e.ex", old: "a, do: 1", new: "a, do: 2"}),
      then: "check",
      timeout: 20_000
    }

    assert {:ok, reply} = Verbs.call(Verbs.Edit, params)

    # the second run is given what the first left of the 4s, not 4s of its own
    assert [first, second] =
             for(
               [_, secs] <- Regex.scan(~r/--kill-after=\d+ (\d+) /, File.read!(given)),
               do: String.to_integer(secs)
             )

    assert first <= 20 and second < first
    assert [%{queued: true}, %{queued: true}] = reply.run
    assert File.read!(Path.join(dir, "b/lib/e.ex")) =~ "a, do: 2"
  end

  # the pool itself, on machines that have it
  test "a run behind a held slot waits and says so", %{tmp_dir: dir} do
    if System.find_executable("job-slot") do
      pool = Path.join(dir, "pool")
      # a suite run behind a slot (`run check` itself) inherits JOB_SLOT, and the pool skips its wait
      # the test is of the slot wait, not of the box's load: a loaded gate must not hold it past its timeout
      pool_env = [
        {"JOB_SLOT_DIR", pool},
        {"JOB_SLOTS", "1"},
        {"JOB_SLOT", nil},
        {"JOB_SLOT_LOAD_TARGET", "100000"}
      ]

      Process.put(:menard_slot_env, Process.get(:menard_slot_env) ++ pool_env)

      # held until the test releases it, so no step depends on how fast the box is
      release = Path.join(dir, "release")

      holder =
        Task.async(fn ->
          System.cmd("job-slot", ["sh", "-c", "while [ ! -e #{release} ]; do sleep 0.1; done"], env: pool_env)
        end)

      pool_says = fn word ->
        deadline = System.monotonic_time(:millisecond) + 120_000

        Stream.repeatedly(fn ->
          # flake-ok: a bounded poll of the pool's own state
          Process.sleep(100)
          {out, 0} = System.cmd("job-slot", ["--status"], env: pool_env)
          out
        end)
        |> Enum.find(&(String.contains?(&1, word) or System.monotonic_time(:millisecond) > deadline))
        |> String.contains?(word)
      end

      assert pool_says.("busy=1")

      project = Path.join(dir, "p")
      File.mkdir_p!(project)
      Host.mix_project(project, :pooled)
      File.mkdir_p!(Path.join(project, "test"))
      File.write!(Path.join(project, "test/test_helper.exs"), "ExUnit.start()\n")

      releaser =
        Task.async(fn ->
          # flake-ok: the holder stays held a second past the wait's start, so waited_s reads at least 1
          pool_says.("waiting=1") && Process.sleep(1_200)
          File.write!(release, "")
        end)

      reply = Menard.Run.result(project, "test", [])
      Task.await(releaser, 10_000)
      Task.await(holder, 10_000)

      assert reply.ok
      assert reply.waited_s >= 1
    end
  end
end
