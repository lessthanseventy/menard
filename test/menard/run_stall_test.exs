defmodule Menard.RunStallTest do
  # MENARD_HANDOFF_AFTER is the whole VM's: alone
  use ExUnit.Case, async: false

  alias Anubis.Server.Frame
  alias Menard.MCP.Reply
  alias Menard.Run.Progress
  alias Menard.Run.Queue
  alias Menard.Verbs

  describe "a run's stall" do
    test "is named by the unit it was in, once it has been quiet for the limit" do
      pid = Progress.start(stall_s: 0)

      assert :halt = Progress.lines(pid, ["ok    first step"], "")
      assert %{unit: "first step", tests: 0, quiet_s: quiet} = Progress.stalled(pid)
      assert quiet >= 0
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

    test "of a verb with no units is named by the verb and the last line it printed" do
      pid = Progress.start(stall_s: 0, quiet_verb: "build")

      assert :halt = Progress.lines(pid, ["compiling", "  ", "linking"], "")
      assert %{verb: "build", heard: "linking"} = Progress.stalled(pid)
    end

    test "of a verb with no units is not one that is still printing" do
      pid = Progress.start(stall_s: 50, quiet_verb: "credo")
      # quiet for 100 s, then a line
      Agent.update(pid, &%{&1 | moved: &1.moved - 100})

      assert :ok = Progress.lines(pid, ["checking 12 source files"], "")
      assert nil == Progress.stalled(pid)
    end

    test "counts a test as a sign of life: quiet for the limit halts the run, dots in the same call do not" do
      quiet = fn ->
        pid = Progress.start(stall_s: 50, always_test: true)
        # the run has been quiet for 100 s
        Agent.update(pid, &%{&1 | moved: &1.moved - 100})
        pid
      end

      assert :halt = Progress.lines(quiet.(), [], "")
      assert :ok = Progress.lines(quiet.(), ["..."], "...\n")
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

    test "through the MCP tool is answered queued, and finishes with its result delivered", %{dir: dir} do
      gate = Path.join(dir, "gate")
      task = Path.join(dir, ".mise/tasks/e2e")
      File.mkdir_p!(Path.dirname(task))
      File.write!(task, "#!/bin/sh\nwhile [ ! -e #{gate} ]; do sleep 0.1; done\necho 'ok  only step'\n")
      File.chmod!(task, 0o755)

      # the tool's root is the caller's directory (`Menard.caller_dir/0`)
      Process.put(:menard_cwd, dir)

      {:reply, response, _frame} =
        Reply.call(Verbs.Run, %{verb: "e2e", args: [], dir: "."}, Frame.new(), 600_000)

      assert %{"queued" => true, "result" => result, "log" => _} =
               response.content |> hd() |> Map.fetch!("text") |> JSON.decode!()

      File.write!(gate, "")
      assert %{"ok" => true} = result |> read_when_written() |> JSON.decode!()
    end

    test "keeps the caller's session, which says whose pane a run is", %{dir: dir} do
      Process.put(:menard_session, %{"TMUX_PANE" => "%42"})

      assert {:ok, %{pane: "%42"}} =
               Queue.within(dir, fn -> {:ok, %{pane: Menard.session_env("TMUX_PANE")}} end)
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
