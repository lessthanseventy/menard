defmodule Menard.RunQueueTest do
  use ExUnit.Case, async: true

  alias Menard.Run.Queue
  alias Menard.Verbs

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  setup %{tmp_dir: dir} do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    calls = Path.join(dir, "babylon.calls")
    fake = Path.join(bin, "babylon")

    File.write!(fake, """
    #!/bin/sh
    echo "$@" >>#{calls}
    if [ "$1 $2" = "run-queue wait" ]; then
      echo "pool: 1 ahead" >&2
      sleep $(cat #{dir}/wait_s 2>/dev/null || echo 0)
      exit $(cat #{dir}/wait_exit 2>/dev/null || echo 0)
    fi
    if [ -f #{dir}/green ]; then echo "already green on abc1234"; exit 0; fi
    if [ "$2" != done ] && [ "$1 $2" != "run-queue done" ]; then
      n=$(cat #{dir}/n 2>/dev/null || echo 4); n=$((n+1)); echo $n >#{dir}/n
      echo "run #$n running: e2e, at most 1800s"
    fi
    """)

    File.chmod!(fake, 0o755)

    queue(path: bin <> ":" <> System.get_env("PATH"), pane: "%99", handoff: nil)

    repo = Path.join(dir, "repo")
    wt = Path.join(dir, "wt")
    File.mkdir_p!(repo)
    git(repo, ["init", "-q", "-b", "main"])
    git(repo, ["commit", "-q", "--allow-empty", "-m", "first"])
    git(repo, ["worktree", "add", "-q", "-b", "t77-queued", wt])
    File.mkdir_p!(Path.join(wt, ".mise/tasks"))

    %{wt: wt, repo: repo, calls: calls}
  end

  @ran ~S(echo "no_slot=$MENARD_NO_SLOT" >>"$SEEN"; echo '{"ok":true,"v":1}')

  # what Queue reads from the env, which is the VM's and shared by every async test: this test's own,
  # given to the verb as options and to a launcher it starts as its env
  defp queue(extra \\ []) do
    opts = Keyword.merge(Process.get(:queue_opts, []), extra)
    Process.put(:queue_opts, opts)
    opts
  end

  defp run(params), do: Verbs.Run.run(Map.merge(Map.new(queue()), params))

  defp launcher_env(cwd, handoff_after, extra \\ []) do
    q = queue()

    [
      {"MIX_ENV", "dev"},
      {"MENARD_CWD", cwd},
      # a suite run by a launcher inherits its MENARD_HANDOFF, which skips this launcher's hand-over
      {"MENARD_HANDOFF", nil},
      {"MENARD_HANDOFF_AFTER", Integer.to_string(handoff_after)},
      {"CLAUDECODE", "1"},
      {"PATH", q[:path]},
      {"TMUX_PANE", q[:pane]}
      | extra
    ]
  end

  defp git(dir, args) do
    {_, 0} =
      System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t" | args], cd: dir, stderr_to_stdout: true)
  end

  defp e2e_task(wt, body) do
    path = Path.join(wt, ".mise/tasks/e2e")
    File.write!(path, "#!/bin/sh\n#{body}\n")
    File.chmod!(path, 0o755)
  end

  test "a child that dies after progress lines, with no result of its own, is not given a progress line as its result",
       %{tmp_dir: dir, calls: calls} do
    log = Path.join(dir, "child.log")
    result = log <> ".result.json"
    # the line as the run writes it, so the filter is tested against the real key order
    progress =
      Menard.encode(%{progress: true, unit: "first step", result: "ok", done: 1, elapsed_s: 1})

    assert String.starts_with?(progress, ~S({"progress":true))

    {_, 0} =
      System.cmd(
        "sh",
        [
          "-c",
          Queue.script(),
          "sh",
          log,
          result,
          "77",
          "5",
          "",
          "sh",
          "-c",
          "echo '#{progress}'; exit 1"
        ],
        env: [{"PATH", queue()[:path]}]
      )

    assert %{"ok" => false, "failures" => [%{"message" => message}]} =
             result |> File.read!() |> JSON.decode!()

    assert message =~ "gave no result"
    assert File.read!(calls) =~ "gave no result"
  end

  defp build_task(wt, body) do
    path = Path.join(wt, ".mise/tasks/build")
    File.write!(path, "#!/bin/sh\n#{body}\n")
    File.chmod!(path, 0o755)
  end

  # a build that ends when the test writes `gate`, so no clock margin decides what the test sees
  defp gated_build(gate), do: "while [ ! -e #{gate} ]; do sleep 0.1; done; echo built"

  defp release_when(file, gate) do
    Task.start_link(fn ->
      await(file)
      File.write!(gate, "")
    end)
  end

  defp await_match(file, regex) do
    Enum.find_value(1..300, fn _ ->
      # flake-ok: a poll bounded at 30 s, on a file another VM writes
      (File.exists?(file) and File.read!(file) =~ regex) || (Process.sleep(100) && nil)
    end) || flunk("#{file} never matched #{inspect(regex)}")
  end

  defp await(file) do
    Enum.find_value(1..1_200, fn _ ->
      case File.read(file) do
        {:ok, text} when text != "" -> text
        _ -> Process.sleep(100) && nil
      end
    end) || flunk("#{file} never appeared")
  end

  test "a long run in a ticket worktree answers queued at once, and its result is kept and handed to babylon",
       %{wt: wt, calls: calls, tmp_dir: dir} do
    gate = Path.join(dir, "e2e.gate")
    e2e_task(wt, "while [ ! -e #{gate} ]; do sleep 0.1; done; echo stepped")

    # the task ends only when the gate is written, after this reply: it cannot have been waited for
    assert {:ok, reply} = run(%{verb: "e2e", args: [], dir: wt})
    assert %{queued: true, run: 5, log: log, result: result, notify: notify} = reply
    assert notify =~ "babylon"
    assert log == String.replace_suffix(result, ".result.json", "")
    File.write!(gate, "")
    assert %{"ok" => true} = result |> await() |> String.trim() |> Jason.decode!()

    assert await(calls) =~ "run-queue 77 --kind e2e"
    await_match(calls, ~r/run-queue done 77 5 \{.*"ok":true/)
  end

  # the script as the queue starts it, with job-slot's switch unset (the suite's VM has it set)
  defp script(dir, command) do
    log = Path.join(dir, "script.log")
    result = Path.join(dir, "script.result")
    seen = Path.join(dir, "seen")
    File.rm(seen)

    {_, 0} =
      System.cmd("sh", ["-c", Queue.script(), "sh", log, result, "77", "5", "", "sh", "-c", command],
        env: [{"MENARD_NO_SLOT", nil}, {"PATH", queue()[:path]}, {"SEEN", seen}]
      )

    {File.read!(log), File.read!(result), File.read(seen)}
  end

  test "a queued run waits for the babylon pool, then runs once with job-slot off", %{
    tmp_dir: dir,
    calls: calls
  } do
    File.write!(Path.join(dir, "wait_s"), "1")

    assert {log, result, {:ok, "no_slot=1\n"}} = script(dir, @ran)
    assert log =~ "pool: 1 ahead"
    assert result =~ ~s("ok":true)
    assert File.read!(calls) =~ "run-queue wait 77 5\nrun-queue done 77 5"
  end

  test "a run cancelled while it waits never starts, and its result says cancelled", %{
    tmp_dir: dir,
    calls: calls
  } do
    File.write!(Path.join(dir, "wait_exit"), "1")

    assert {_log, result, {:error, :enoent}} = script(dir, @ran)
    assert %{"ok" => false, "cancelled" => true} = JSON.decode!(result)
    assert File.read!(calls) =~ ~r/run-queue done 77 5 \{.*"cancelled":true/
  end

  test "a babylon that cannot be reached for the wait does not stop the run", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "wait_exit"), "2")

    assert {_log, result, {:ok, "no_slot=\n"}} = script(dir, @ran)
    assert result =~ ~s("ok":true)
  end

  test "the run is registered with what it runs, and the queued child carries its run id",
       %{wt: wt, calls: calls, tmp_dir: dir} do
    seen = Path.join(dir, "seen")
    e2e_task(wt, "echo \"$BABYLON_RUN\" >#{seen}; echo stepped")

    assert {:ok, %{queued: true}} = run(%{verb: "e2e", args: ["--only", "x"], dir: wt})
    assert String.trim(await(seen)) == "5"
    assert await(calls) =~ "run-queue 77 --kind e2e --what e2e --only x"
  end

  test "an already green answer from babylon is the reply, and the verb does not run in the caller",
       %{wt: wt, tmp_dir: dir} do
    File.write!(Path.join(dir, "green"), "")
    e2e_task(wt, "exit 1")

    assert {:ok, %{ok: true, queued: false, green: "already green on abc1234"}} =
             run(%{verb: "e2e", args: [], dir: wt})
  end

  test "a setsid that fails closes the registered run as failed and runs the verb in the caller",
       %{wt: wt, calls: calls, tmp_dir: dir} do
    File.write!(Path.join([dir, "bin", "setsid"]), "#!/bin/sh\nexit 1\n")
    File.chmod!(Path.join([dir, "bin", "setsid"]), 0o755)
    e2e_task(wt, "echo stepped")

    assert {:ok, reply} = run(%{verb: "e2e", args: [], dir: wt})
    refute Map.has_key?(reply, :queued)
    assert File.read!(calls) =~ ~r/run-queue done 77 5 \{.*"ok":false.*setsid exited 1/
  end

  test "--wait, and a run outside a ticket worktree, answer when done", %{wt: wt, repo: repo, calls: calls} do
    e2e_task(wt, "echo stepped")
    assert {:ok, %{ok: true} = reply} = run(%{verb: "e2e", args: [], dir: wt, wait: true})
    refute Map.has_key?(reply, :queued)

    File.mkdir_p!(Path.join(repo, ".mise/tasks"))
    File.cp!(Path.join(wt, ".mise/tasks/e2e"), Path.join(repo, ".mise/tasks/e2e"))
    assert {:ok, %{ok: true} = outside} = run(%{verb: "e2e", args: [], dir: repo})
    refute Map.has_key?(outside, :queued)
    refute File.exists?(calls)
  end

  describe "a run the launcher waits on" do
    setup %{tmp_dir: dir} do
      hdir = Path.join(dir, "handoff")
      File.mkdir_p!(hdir)
      queue(handoff: hdir, handoff_after: 20)

      %{hdir: hdir}
    end

    test "one still running after the wait is registered, handed over, and its result typed by babylon",
         %{wt: wt, calls: calls, hdir: hdir, tmp_dir: dir} do
      gate = Path.join(dir, "build.gate")
      build_task(wt, gated_build(gate))
      release_when(Path.join(hdir, "handoff"), gate)

      assert {:ok, %{ok: true}} = run(%{verb: "build", args: [], dir: wt})

      assert %{"queued" => true, "run" => 5, "result" => result} =
               hdir |> Path.join("handoff") |> File.read!() |> JSON.decode!()

      assert result == Path.join(hdir, "out")
      # with its command, so babylon tells it from another run of this worktree
      assert File.read!(calls) =~ ~r/run-queue 77 --kind test --what build\nrun-queue done 77 5 \{.*"ok":true/
    end

    test "one that ends within the wait is neither registered nor handed over",
         %{wt: wt, calls: calls, hdir: hdir} do
      build_task(wt, "echo built")
      # past the module's 180 s timeout: no clock margin decides the outcome
      queue(handoff_after: 600_000)

      assert {:ok, %{ok: true}} = run(%{verb: "build", args: [], dir: wt})
      refute File.exists?(Path.join(hdir, "handoff"))
      refute File.exists?(calls)
    end
  end

  test "the launcher answers queued once the run is handed over, and babylon is given its result",
       %{wt: wt, calls: calls, tmp_dir: dir} do
    gate = Path.join(dir, "build.gate")
    build_task(wt, gated_build(gate))

    # the build ends only when the gate is written, after this answer: it cannot have been waited for
    {out, status} =
      System.cmd(Path.expand("bin/menard"), ["--frozen", "run", "build"],
        cd: wt,
        env: launcher_env(wt, 20),
        stderr_to_stdout: true
      )

    assert status == 0, out
    assert %{"queued" => true, "run" => 5, "result" => result} = out |> String.trim() |> JSON.decode!()
    File.write!(gate, "")
    assert await(calls) =~ "run-queue 77 --kind test"
    assert %{"ok" => true} = result |> await() |> String.trim() |> JSON.decode!()
    assert await_match(calls, ~r/run-queue done 77 5 \{.*"ok":true/)
  end

  test "the launcher answers queued outside a ticket worktree too, and the result lands in the file named",
       %{repo: repo, calls: calls, tmp_dir: dir} do
    gate = Path.join(dir, "build.gate")
    File.mkdir_p!(Path.join(repo, ".mise/tasks"))
    build_task(repo, gated_build(gate))

    {out, status} =
      System.cmd(Path.expand("bin/menard"), ["--frozen", "run", "build"],
        cd: repo,
        env: launcher_env(repo, 20),
        stderr_to_stdout: true
      )

    assert status == 0, out

    assert %{"queued" => true, "run" => _, "result" => result, "notify" => notify} =
             out |> String.trim() |> JSON.decode!()

    assert notify =~ result
    File.write!(gate, "")
    assert %{"ok" => true} = result |> await() |> String.trim() |> JSON.decode!()
    refute File.exists?(calls)
  end

  test "a run that ends while it is being handed over still gives its own answer to the result",
       %{wt: wt, tmp_dir: dir} do
    # babylon's `show` is slow, and the run ends inside it
    bin = Path.join(dir, "slowbin")
    File.mkdir_p!(bin)
    calls = Path.join(dir, "slow.calls")
    showing = Path.join(dir, "showing")
    gate = Path.join(dir, "end.gate")

    File.write!(Path.join(bin, "babylon"), """
    #!/bin/sh
    echo "$@" >>#{calls}
    case "$1 $2" in
      "show "*) echo shown >#{showing}; sleep 1; echo '{"claimed_by":"%42"}' ;;
      "run-queue done") ;;
      run-queue*) echo "run #9 running" ;;
    esac
    """)

    File.chmod!(Path.join(bin, "babylon"), 0o755)
    opts = queue(path: bin <> ":" <> System.get_env("PATH"), handoff_after: 20)

    release_when(showing, gate)

    fun = fn ->
      # flake-ok: a poll bounded at 30 s, on a file the test writes
      Enum.find_value(1..600, fn _ -> File.exists?(gate) || (Process.sleep(50) && nil) end)
      {:ok, %{ok: true, v: 1, marker: "real"}}
    end

    assert {:ok, %{queued: true, result: result}} = Queue.within(wt, fun, opts)
    assert %{"marker" => "real"} = result |> await() |> String.trim() |> JSON.decode!()
    assert await_match(calls, ~r/run-queue done 77 9 \{.*"marker":"real"/)
    refute File.read!(calls) =~ "noproc"
  end

  describe "a hand-over babylon cannot register" do
    setup %{tmp_dir: dir} do
      bin = Path.join(dir, "flakybin")
      File.mkdir_p!(bin)
      File.write!(Path.join(bin, "babylon"), flaky_babylon(dir))
      File.chmod!(Path.join(bin, "babylon"), 0o755)
      %{opts: queue(path: bin <> ":" <> System.get_env("PATH"), handoff_after: 20)}
    end

    test "says which step missed, that nothing will wake the session, and how to wait",
         %{wt: wt, opts: opts, tmp_dir: dir} do
      File.write!(Path.join(dir, "register_fails"), "99")
      gate = Path.join(dir, "run.gate")

      assert {:ok, %{queued: true, notify: notify, result: result}} =
               Queue.within(wt, gated_run(gate), opts)

      File.write!(gate, "")
      assert notify =~ "`babylon run-queue` did not register"
      assert notify =~ "nothing will tell you when it ends"
      assert notify =~ "menard run last --wait"
      assert %{"ok" => true} = result |> await() |> String.trim() |> JSON.decode!()
      assert File.read!(Path.join(dir, "register.tries")) |> String.split("\n", trim: true) |> length() == 2
    end

    test "one failed register is retried, so the wake-up is kept", %{wt: wt, opts: opts, tmp_dir: dir} do
      File.write!(Path.join(dir, "register_fails"), "1")
      gate = Path.join(dir, "run.gate")

      assert {:ok, %{queued: true, run: 9, notify: notify}} = Queue.within(wt, gated_run(gate), opts)
      File.write!(gate, "")

      assert notify =~ "babylon will type the result"
    end
  end

  describe "a result babylon is down for" do
    setup %{tmp_dir: dir} do
      bin = Path.join(dir, "flakybin")
      File.mkdir_p!(bin)
      File.write!(Path.join(bin, "babylon"), flaky_babylon(dir))
      File.chmod!(Path.join(bin, "babylon"), 0o755)
      %{opts: queue(path: bin <> ":" <> System.get_env("PATH"), done_poll: 10)}
    end

    defp done_tries(dir),
      do: dir |> Path.join("done.tries") |> File.read!() |> String.split("\n", trim: true) |> length()

    test "is given again until babylon is back from its restart", %{opts: opts, tmp_dir: dir} do
      File.write!(Path.join(dir, "done_fails"), "3")

      Queue.close(%{ticket: 77, run: "9", pane: "%42"}, ~s({"ok":true,"v":1}), opts)

      assert done_tries(dir) == 4
    end

    test "is not given again when babylon refuses it", %{opts: opts, tmp_dir: dir} do
      File.write!(Path.join(dir, "done_fails"), "3")
      File.write!(Path.join(dir, "done_says"), "babylon: run #9 is not open")

      Queue.close(%{ticket: 77, run: "9", pane: "%42"}, ~s({"ok":true,"v":1}), opts)

      assert done_tries(dir) == 1
    end

    test "from the script that holds a queued run is given again too", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "done_fails"), "1")
      log = Path.join(dir, "script.log")
      result = Path.join(dir, "script.result")

      {_, 0} =
        System.cmd("sh", ["-c", Queue.script(), "sh", log, result, "77", "9", "", "sh", "-c", @ran],
          env: [{"PATH", queue()[:path]}, {"SEEN", Path.join(dir, "seen")}, {"MENARD_DONE_POLL", "0.01"}]
        )

      assert done_tries(dir) == 2
    end
  end

  # a run that ends only when `gate` is written, after the caller has been answered
  defp gated_run(gate) do
    fn ->
      # flake-ok: a poll bounded at 30 s, on a file the test writes
      _ = Enum.find_value(1..600, fn _ -> File.exists?(gate) || (Process.sleep(50) && nil) end)
      {:ok, %{ok: true, v: 1}}
    end
  end

  # `show` names the pane; `run-queue` fails as many times as the file `register_fails` says
  defp flaky_babylon(dir) do
    """
    #!/bin/sh
    case "$1 $2" in
      "show "*) echo '{"claimed_by":"%42"}' ;;
      "run-queue done")
        echo x >>#{dir}/done.tries
        left=$(cat #{dir}/done_fails 2>/dev/null || echo 0)
        if [ "$left" -gt 0 ]; then
          echo $((left-1)) >#{dir}/done_fails
          echo "$(cat #{dir}/done_says 2>/dev/null || echo 'babylon: no server at http://127.0.0.1:1/mcp')" >&2
          exit 1
        fi ;;
      run-queue*)
        echo x >>#{dir}/register.tries
        left=$(cat #{dir}/register_fails)
        if [ "$left" -gt 0 ]; then echo $((left-1)) >#{dir}/register_fails; exit 1; fi
        echo "run #9 running" ;;
    esac
    """
  end

  test "a script, with no agent session, is never handed a queued answer: it waits for the run",
       %{repo: repo} do
    File.mkdir_p!(Path.join(repo, ".mise/tasks"))
    build_task(repo, "sleep 1.5; echo built")

    {out, status} =
      System.cmd(Path.expand("bin/menard"), ["--frozen", "run", "build"],
        cd: repo,
        env: launcher_env(repo, 20, [{"CLAUDECODE", nil}, {"CLAUDE_CODE_SESSION_ID", nil}]),
        stderr_to_stdout: true
      )

    assert status == 0, out
    assert %{"ok" => true} = out |> String.trim() |> JSON.decode!()
  end

  test "a run that ends before the handover is answered as it always was", %{wt: wt, calls: calls} do
    build_task(wt, "echo built")

    # past the module's 180 s timeout: no clock margin decides the outcome
    {out, status} =
      System.cmd(Path.expand("bin/menard"), ["--frozen", "run", "build"],
        cd: wt,
        env: launcher_env(wt, 600_000),
        stderr_to_stdout: true
      )

    assert status == 0, out
    assert %{"ok" => true} = out |> String.trim() |> JSON.decode!()
    refute File.exists?(calls)
  end

  describe "the session feed" do
    setup %{tmp_dir: dir} do
      feed = Path.join(dir, "sessions")
      File.mkdir_p!(feed)
      queue(pulse_dir: feed)
      Process.put(:menard_session, %{"CLAUDE_CODE_SESSION_ID" => "s1"})
      %{feed: Path.join(feed, "s1.menard")}
    end

    defp lines(feed), do: feed |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)

    test "a queued run writes its start, and a cancelled one ends cancelled",
         %{wt: wt, tmp_dir: dir, feed: feed} do
      sleeping_task(wt, dir)
      assert {:ok, %{queued: true, run: 5}} = run(%{verb: "e2e", args: [], dir: wt})
      sleeper(dir, "all")

      assert [%{"kind" => "run", "id" => 5, "target" => "e2e", "started_at" => t, "v" => 1}] = lines(feed)
      assert is_integer(t)

      assert {:ok, %{ok: true}} = run(%{verb: "cancel", args: [], dir: wt})

      assert [_, %{"kind" => "run", "id" => 5, "result" => "cancelled", "ended_at" => e}] = lines(feed)
      assert is_integer(e)
    end

    test "a setsid that fails ends the run it started as red", %{wt: wt, tmp_dir: dir, feed: feed} do
      File.write!(Path.join([dir, "bin", "setsid"]), "#!/bin/sh\nexit 1\n")
      File.chmod!(Path.join([dir, "bin", "setsid"]), 0o755)
      e2e_task(wt, "echo stepped")
      assert {:ok, _} = run(%{verb: "e2e", args: [], dir: wt})

      assert [%{"id" => 5, "target" => "e2e"}, %{"id" => 5, "result" => "red"}] = lines(feed)
    end

    test "a newer run of the same target ends the older one as cancelled",
         %{wt: wt, tmp_dir: dir, feed: feed} do
      sleeping_task(wt, dir)
      {:ok, %{run: 5}} = run(%{verb: "e2e", args: ["--only", "x"], dir: wt})
      sleeper(dir, "x")
      File.rm!(Path.join(dir, "pid-x"))
      {:ok, %{run: 6}} = run(%{verb: "e2e", args: ["--only", "x"], dir: wt})
      sleeper(dir, "x")

      assert [%{"id" => 5}, %{"id" => 5, "result" => "cancelled"}, %{"id" => 6, "target" => "e2e --only x"}] =
               lines(feed)

      assert {:ok, %{ok: true}} = run(%{verb: "cancel", args: [], dir: wt})
    end

    test "a handed-over run writes both lines", %{wt: wt, tmp_dir: dir, feed: feed} do
      bin = Path.join(dir, "handbin")
      File.mkdir_p!(bin)

      File.write!(Path.join(bin, "babylon"), """
      #!/bin/sh
      case "$1 $2" in
        "show "*) echo '{"claimed_by":"%42"}' ;;
        "run-queue done") ;;
        run-queue*) echo "run #9 running" ;;
      esac
      """)

      File.chmod!(Path.join(bin, "babylon"), 0o755)
      opts = queue(path: bin <> ":" <> System.get_env("PATH"), handoff_after: 20)
      gate = Path.join(dir, "run.gate")

      Process.put(:menard_run_what, "check")

      assert {:ok, %{queued: true, run: 9, result: result}} = Queue.within(wt, gated_run(gate), opts)
      assert [%{"id" => 9, "target" => "check", "started_at" => _}] = lines(feed)
      File.write!(gate, "")
      await(result)
      assert await_match(feed, ~r/"result":"green"/)
      assert [_, %{"id" => 9, "ended_at" => _, "result" => "green"}] = lines(feed)
    end

    test "the script that holds a queued run ends its line green, red, and red for a dead child",
         %{tmp_dir: dir, feed: feed} do
      env = [{"PATH", Path.join(dir, "bin") <> ":" <> System.get_env("PATH")}]

      for {cmd, n} <- [
            {"echo '{\"ok\":true,\"v\":1}'", 8},
            {"echo '{\"ok\":false,\"v\":1}'", 9},
            {"kill -9 $$", 10}
          ] do
        args = [
          "-c",
          Queue.script(),
          "sh",
          dir <> "/log#{n}",
          dir <> "/res#{n}",
          "77",
          "#{n}",
          feed,
          "sh",
          "-c",
          cmd
        ]

        assert {_, 0} = System.cmd("sh", args, env: env, stderr_to_stdout: true)
      end

      assert [
               %{"id" => 8, "result" => "green", "ended_at" => _},
               %{"id" => 9, "result" => "red"},
               %{"id" => 10, "result" => "red"}
             ] = lines(feed)
    end
  end

  test "a short verb is not queued", %{wt: wt, calls: calls} do
    assert {:ok, reply} = run(%{verb: "format", args: [], dir: wt})
    refute Map.has_key?(reply, :queued)
    refute File.exists?(calls)
  end

  # an e2e task that starts a sleeper and waits on it, noting the sleeper's pid by its --only
  defp sleeping_task(wt, dir),
    do: e2e_task(wt, "sleep 300 &\necho $! >#{dir}/pid-${E2E_ONLY:-all}\nwait")

  defp alive?(pid), do: match?({_, 0}, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))

  # flake-ok: a poll bounded at 10 s, on a process another VM kills
  defp gone?(pid), do: Enum.any?(1..100, fn _ -> not alive?(pid) or (Process.sleep(100) && false) end)

  defp sleeper(dir, name), do: dir |> Path.join("pid-" <> name) |> await() |> String.trim()

  test "run cancel ends a running long run with the processes it started, and babylon is given a cancelled result",
       %{wt: wt, tmp_dir: dir, calls: calls} do
    sleeping_task(wt, dir)
    assert {:ok, %{queued: true, run: 5, result: result}} = run(%{verb: "e2e", args: [], dir: wt})
    pid = sleeper(dir, "all")

    assert {:ok, %{ok: true, cancelled: [%{run: 5, what: "e2e"}]}} =
             run(%{verb: "cancel", args: [], dir: wt})

    assert gone?(pid)
    assert %{"ok" => false, "cancelled" => true} = result |> File.read!() |> JSON.decode!()
    assert File.read!(calls) =~ ~r/run-queue done 77 5 \{.*"cancelled":true/
    assert {:ok, %{ok: false}} = run(%{verb: "cancel", args: [], dir: wt})
  end

  test "run cancel RUN cancels that run only", %{wt: wt, tmp_dir: dir} do
    sleeping_task(wt, dir)
    {:ok, %{run: 5}} = run(%{verb: "e2e", args: ["--only", "a"], dir: wt})
    {:ok, %{run: 6}} = run(%{verb: "e2e", args: ["--only", "b"], dir: wt})
    {a, b} = {sleeper(dir, "a"), sleeper(dir, "b")}

    assert {:ok, %{ok: true, cancelled: [%{run: 6}]}} = run(%{verb: "cancel", args: ["6"], dir: wt})
    assert gone?(b)
    assert alive?(a)
    assert {:ok, %{ok: true}} = run(%{verb: "cancel", args: [], dir: wt})
    assert gone?(a)
  end

  test "a newer run of the same verb and target cancels the older one and says so",
       %{wt: wt, tmp_dir: dir} do
    sleeping_task(wt, dir)
    {:ok, %{run: 5}} = run(%{verb: "e2e", args: ["--only", "x"], dir: wt})
    old = sleeper(dir, "x")
    File.rm!(Path.join(dir, "pid-x"))

    assert {:ok, %{queued: true, run: 6, said: said}} =
             run(%{verb: "e2e", args: ["--only", "x"], dir: wt})

    assert said == "cancelled run #5, started on older code"
    assert gone?(old)
    assert alive?(sleeper(dir, "x"))
    assert {:ok, %{ok: true}} = run(%{verb: "cancel", args: [], dir: wt})
  end

  test "a run with a different target is not touched by a newer one", %{wt: wt, tmp_dir: dir} do
    sleeping_task(wt, dir)
    {:ok, %{run: 5}} = run(%{verb: "e2e", args: ["--only", "x"], dir: wt})
    {:ok, reply} = run(%{verb: "e2e", args: ["--only", "y"], dir: wt})

    refute Map.has_key?(reply, :said)
    assert alive?(sleeper(dir, "x"))
    assert {:ok, %{ok: true, cancelled: [_, _]}} = run(%{verb: "cancel", args: [], dir: wt})
  end

  test "a whole-suite test run is refused in a ticket's worktree", %{wt: wt} do
    File.write!(Path.join(wt, "mix.exs"), "defmodule X.MixProject do\nend\n")
    File.mkdir_p!(Path.join(wt, "test/sub"))
    for name <- ~w(a b c), do: File.write!(Path.join(wt, "test/#{name}_test.exs"), "")
    File.write!(Path.join(wt, "test/sub/d_test.exs"), "")

    for args <- [[], ["test"], ["test/a_test.exs", "test/b_test.exs", "test/c_test.exs"]] do
      assert {:error, message} = run(%{verb: "test", args: args, dir: wt})
      assert message =~ "the gate runs the whole suite; name the files you changed"
    end
  end

  test "a mistyped test file is named, not taken for the whole suite", %{wt: wt} do
    File.write!(Path.join(wt, "mix.exs"), "defmodule X.MixProject do\nend\n")
    File.mkdir_p!(Path.join(wt, "test"))
    File.write!(Path.join(wt, "test/a_test.exs"), "")

    assert {:error, "no such test file: test/typo_test.exs"} =
             run(%{verb: "test", args: ["test/typo_test.exs"], dir: wt})
  end

  test "a build that is stopped as stalled says so without advice about test files", %{wt: wt} do
    path = Path.join(wt, ".mise/tasks/build")
    File.write!(path, "#!/bin/sh\nsleep 300\n")
    File.chmod!(path, 0o755)

    # a limit of 0: stopped at the first look, whatever the load
    assert {:ok, %{ok: false, failures: failures}} =
             run(%{verb: "build", args: [], dir: wt, stall_s: 0, wait: true})

    assert %{message: message} = Enum.find(failures, &(&1.kind == "timeout"))
    assert message =~ "`build` printed no output for"
    refute message =~ "Run fewer files"
  end

  test "a run that goes silent is stopped as stalled, with the processes it started", %{wt: wt, tmp_dir: dir} do
    pidfile = Path.join(dir, "sleeper.pid")
    e2e_task(wt, "echo 'ok  first step'\nsleep 300 &\necho $! >#{pidfile}\nwait")

    assert {:ok, %{queued: true, result: result}} = Queue.start(wt, "e2e", [], 77, [stall_s: 4] ++ queue())

    assert %{"ok" => false, "failures" => failures} =
             result |> await() |> String.trim() |> JSON.decode!()

    assert %{"message" => message} = Enum.find(failures, &(&1["kind"] == "timeout"))
    assert message =~ "stalled: no unit finished and no test counted for"
    assert message =~ "first step"
    assert message =~ "Run fewer files; the gate runs the whole suite"

    pid = pidfile |> File.read!() |> String.trim()

    assert Enum.any?(1..50, fn _ ->
             match?({_, s} when s != 0, System.cmd("kill", ["-0", pid], stderr_to_stdout: true)) or
               (Process.sleep(100) && false)
           end)
  end
end
