defmodule Menard.RunStallTest do
  # MENARD_HANDOFF_AFTER is the whole VM's: alone
  use ExUnit.Case, async: false

  alias Menard.Run.Progress
  alias Menard.Run.Queue

  describe "a run's stall" do
    test "is named by the unit it was in, once it has been quiet for the limit" do
      pid = Progress.start(stall_s: 0)

      assert :halt = Progress.lines(pid, ["ok    first step"], "")
      assert %{unit: "first step", tests: 0, quiet_s: 0} = Progress.stalled(pid)
    end

    test "is not a run that has not been quiet that long" do
      pid = Progress.start(stall_s: 3600)

      assert :ok = Progress.lines(pid, ["ok    first step"], "")
      assert nil == Progress.stalled(pid)
    end

    test "does not run while the run waits for a job slot" do
      pid = Progress.start(stall_s: 0, phases: true)

      assert :ok = Progress.lines(pid, ["job-slot: all 4 slots busy, waiting"], "")
      assert nil == Progress.stalled(pid)
      assert :halt = Progress.lines(pid, ["job-slot: got slot 2 after 700s"], "")
    end

    test "counts a test as a sign of life" do
      pid = Progress.start(stall_s: 3600, always_test: true)

      assert :ok = Progress.lines(pid, ["..."], "...\n")
      assert nil == Progress.stalled(pid)
    end
  end

  describe "a run that outlasts the caller's wait" do
    # outside any git checkout: inside this repo's own worktree the run would be a ticket's, at babylon
    setup do
      dir = Path.join(System.tmp_dir!(), "menard-stall-#{System.pid()}-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      System.put_env("MENARD_HANDOFF_AFTER", "300")

      on_exit(fn ->
        System.delete_env("MENARD_HANDOFF_AFTER")
        File.rm_rf!(dir)
      end)

      %{dir: dir}
    end

    test "is answered queued with where to read it, and ends with its result written", %{dir: dir} do
      gate = Path.join(dir, "gate")

      slow = fn ->
        Process.put(:menard_run_log, "/the/log")
        wait_for(gate)
        {:ok, %{ok: true, v: 1}}
      end

      assert {:ok, %{queued: true, run: run, log: _, result: result, notify: notify}} =
               Queue.within(dir, slow)

      assert is_integer(run)
      assert notify =~ result
      refute File.exists?(result)

      File.write!(gate, "")
      assert %{"ok" => true} = result |> read_when_written() |> JSON.decode!()
    end

    test "that is quicker than that is answered as it ends", %{dir: dir} do
      assert {:ok, %{ok: true}} = Queue.within(dir, fn -> {:ok, %{ok: true}} end)
    end
  end

  # flake-ok: a poll on a file the test writes, no clock decides the outcome
  defp wait_for(file), do: File.exists?(file) || (Process.sleep(20) && wait_for(file))

  defp read_when_written(file) do
    Enum.find_value(1..300, fn _ ->
      case File.read(file) do
        {:ok, text} when text != "" -> text
        # flake-ok: a poll bounded at 30 s, on a file another process writes
        _ -> Process.sleep(100) && nil
      end
    end) || flunk("#{file} never written")
  end
end
