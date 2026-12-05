defmodule Menard.RunQueueTest do
  # PATH and TMUX_PANE are the VM's, and each queued run boots a menard VM: not async
  use ExUnit.Case, async: false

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
    if [ -f #{dir}/green ]; then echo "already green on abc1234"; exit 0; fi
    if [ "$2" != done ] && [ "$1 $2" != "run-queue done" ]; then
      n=$(cat #{dir}/n 2>/dev/null || echo 4); n=$((n+1)); echo $n >#{dir}/n
      echo "run #$n running: e2e, at most 1800s"
    fi
    """)

    File.chmod!(fake, 0o755)

    {path, pane} = {System.get_env("PATH"), System.get_env("TMUX_PANE")}
    System.put_env("PATH", bin <> ":" <> path)
    System.put_env("TMUX_PANE", "%99")

    on_exit(fn ->
      System.put_env("PATH", path)
      if pane, do: System.put_env("TMUX_PANE", pane), else: System.delete_env("TMUX_PANE")
    end)

    repo = Path.join(dir, "repo")
    wt = Path.join(dir, "wt")
    File.mkdir_p!(repo)
    git(repo, ["init", "-q", "-b", "main"])
    git(repo, ["commit", "-q", "--allow-empty", "-m", "first"])
    git(repo, ["worktree", "add", "-q", "-b", "t77-queued", wt])
    File.mkdir_p!(Path.join(wt, ".mise/tasks"))

    %{wt: wt, repo: repo, calls: calls}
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
      System.cmd("sh", [
        "-c",
        Queue.script(),
        "sh",
        log,
        result,
        "77",
        "5",
        "sh",
        "-c",
        "echo '#{progress}'; exit 1"
      ])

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
       %{wt: wt, calls: calls} do
    e2e_task(wt, "echo stepped")

    {us, {:ok, reply}} = :timer.tc(fn -> Verbs.Run.run(%{verb: "e2e", args: [], dir: wt}) end)

    assert us < 1_000_000
    assert %{queued: true, run: 5, log: log, result: result, notify: notify} = reply
    assert notify =~ "babylon"
    assert log == String.replace_suffix(result, ".result.json", "")
    assert %{"ok" => true} = result |> await() |> String.trim() |> Jason.decode!()

    assert await(calls) =~ "run-queue 77 --kind e2e"
    Process.sleep(500)
    assert File.read!(calls) =~ ~r/run-queue done 77 5 \{.*"ok":true/
  end

  test "the run is registered with what it runs, and the queued child carries its run id",
       %{wt: wt, calls: calls, tmp_dir: dir} do
    seen = Path.join(dir, "seen")
    e2e_task(wt, "echo \"$BABYLON_RUN\" >#{seen}; echo stepped")

    assert {:ok, %{queued: true}} = Verbs.Run.run(%{verb: "e2e", args: ["--only", "x"], dir: wt})
    assert String.trim(await(seen)) == "5"
    assert await(calls) =~ "run-queue 77 --kind e2e --what e2e --only x"
  end

  test "an already green answer from babylon is the reply, and the verb does not run in the caller",
       %{wt: wt, tmp_dir: dir} do
    File.write!(Path.join(dir, "green"), "")
    e2e_task(wt, "exit 1")

    assert {:ok, %{ok: true, queued: false, green: "already green on abc1234"}} =
             Verbs.Run.run(%{verb: "e2e", args: [], dir: wt})
  end

  test "a setsid that fails closes the registered run as failed and runs the verb in the caller",
       %{wt: wt, calls: calls, tmp_dir: dir} do
    File.write!(Path.join([dir, "bin", "setsid"]), "#!/bin/sh\nexit 1\n")
    File.chmod!(Path.join([dir, "bin", "setsid"]), 0o755)
    e2e_task(wt, "echo stepped")

    assert {:ok, reply} = Verbs.Run.run(%{verb: "e2e", args: [], dir: wt})
    refute Map.has_key?(reply, :queued)
    assert File.read!(calls) =~ ~r/run-queue done 77 5 \{.*"ok":false.*setsid exited 1/
  end

  test "--wait, and a run outside a ticket worktree, answer when done", %{wt: wt, repo: repo, calls: calls} do
    e2e_task(wt, "echo stepped")
    assert {:ok, %{ok: true} = reply} = Verbs.Run.run(%{verb: "e2e", args: [], dir: wt, wait: true})
    refute Map.has_key?(reply, :queued)

    File.mkdir_p!(Path.join(repo, ".mise/tasks"))
    File.cp!(Path.join(wt, ".mise/tasks/e2e"), Path.join(repo, ".mise/tasks/e2e"))
    assert {:ok, %{ok: true} = outside} = Verbs.Run.run(%{verb: "e2e", args: [], dir: repo})
    refute Map.has_key?(outside, :queued)
    refute File.exists?(calls)
  end

  describe "a run the launcher waits on" do
    setup %{tmp_dir: dir} do
      hdir = Path.join(dir, "handoff")
      File.mkdir_p!(hdir)
      System.put_env("MENARD_HANDOFF", hdir)
      System.put_env("MENARD_HANDOFF_AFTER", "400")

      on_exit(fn ->
        System.delete_env("MENARD_HANDOFF")
        System.delete_env("MENARD_HANDOFF_AFTER")
      end)

      %{hdir: hdir}
    end

    test "one still running after the wait is registered, handed over, and its result typed by babylon",
         %{wt: wt, calls: calls, hdir: hdir, tmp_dir: dir} do
      gate = Path.join(dir, "build.gate")
      build_task(wt, gated_build(gate))
      release_when(Path.join(hdir, "handoff"), gate)

      assert {:ok, %{ok: true}} = Verbs.Run.run(%{verb: "build", args: [], dir: wt})

      assert %{"queued" => true, "run" => 5, "result" => result} =
               hdir |> Path.join("handoff") |> File.read!() |> JSON.decode!()

      assert result == Path.join(hdir, "out")
      assert File.read!(calls) =~ ~r/run-queue 77 --kind test\nrun-queue done 77 5 \{.*"ok":true/
    end

    test "one that ends within the wait is neither registered nor handed over",
         %{wt: wt, calls: calls, hdir: hdir} do
      build_task(wt, "echo built")
      # past the module's 180 s timeout: no clock margin decides the outcome
      System.put_env("MENARD_HANDOFF_AFTER", "600000")

      assert {:ok, %{ok: true}} = Verbs.Run.run(%{verb: "build", args: [], dir: wt})
      refute File.exists?(Path.join(hdir, "handoff"))
      refute File.exists?(calls)
    end
  end

  test "the launcher answers queued once the run is handed over, and babylon is given its result",
       %{wt: wt, calls: calls, tmp_dir: dir} do
    gate = Path.join(dir, "build.gate")
    build_task(wt, gated_build(gate))
    System.put_env("MENARD_HANDOFF_AFTER", "500")
    on_exit(fn -> System.delete_env("MENARD_HANDOFF_AFTER") end)

    # the build ends only when the gate is written, after this answer: it cannot have been waited for
    {out, status} =
      System.cmd(Path.expand("bin/menard"), ["--frozen", "run", "build"],
        cd: wt,
        # a suite run by a launcher inherits its MENARD_HANDOFF, which skips this launcher's hand-over
        env: [{"MIX_ENV", "dev"}, {"MENARD_CWD", wt}, {"MENARD_HANDOFF", nil}, {"CLAUDECODE", "1"}],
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
    System.put_env("MENARD_HANDOFF_AFTER", "500")
    on_exit(fn -> System.delete_env("MENARD_HANDOFF_AFTER") end)

    {out, status} =
      System.cmd(Path.expand("bin/menard"), ["--frozen", "run", "build"],
        cd: repo,
        env: [{"MIX_ENV", "dev"}, {"MENARD_CWD", repo}, {"MENARD_HANDOFF", nil}, {"CLAUDECODE", "1"}],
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
      "show "*) touch #{showing}; sleep 1; echo '{"claimed_by":"%42"}' ;;
      "run-queue done") ;;
      run-queue*) echo "run #9 running" ;;
    esac
    """)

    File.chmod!(Path.join(bin, "babylon"), 0o755)
    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    System.put_env("MENARD_HANDOFF_AFTER", "200")

    on_exit(fn ->
      System.put_env("PATH", path)
      System.delete_env("MENARD_HANDOFF_AFTER")
    end)

    release_when(showing, gate)

    fun = fn ->
      # flake-ok: a poll bounded at 30 s, on a file the test writes
      Enum.find_value(1..600, fn _ -> File.exists?(gate) || (Process.sleep(50) && nil) end)
      {:ok, %{ok: true, v: 1, marker: "real"}}
    end

    assert {:ok, %{queued: true, result: result}} = Queue.within(wt, fun)
    assert %{"marker" => "real"} = result |> await() |> String.trim() |> JSON.decode!()
    assert await_match(calls, ~r/run-queue done 77 9 \{.*"marker":"real"/)
    refute File.read!(calls) =~ "noproc"
  end

  test "a script, with no agent session, is never handed a queued answer: it waits for the run",
       %{repo: repo} do
    File.mkdir_p!(Path.join(repo, ".mise/tasks"))
    build_task(repo, "sleep 1.5; echo built")
    System.put_env("MENARD_HANDOFF_AFTER", "300")
    on_exit(fn -> System.delete_env("MENARD_HANDOFF_AFTER") end)

    {out, status} =
      System.cmd(Path.expand("bin/menard"), ["--frozen", "run", "build"],
        cd: repo,
        env: [
          {"MIX_ENV", "dev"},
          {"MENARD_CWD", repo},
          {"MENARD_HANDOFF", nil},
          {"CLAUDECODE", nil},
          {"CLAUDE_CODE_SESSION_ID", nil}
        ],
        stderr_to_stdout: true
      )

    assert status == 0, out
    assert %{"ok" => true} = out |> String.trim() |> JSON.decode!()
  end

  test "a run that ends before the handover is answered as it always was", %{wt: wt, calls: calls} do
    build_task(wt, "echo built")
    # past the module's 180 s timeout: no clock margin decides the outcome
    System.put_env("MENARD_HANDOFF_AFTER", "600000")
    on_exit(fn -> System.delete_env("MENARD_HANDOFF_AFTER") end)

    {out, status} =
      System.cmd(Path.expand("bin/menard"), ["--frozen", "run", "build"],
        cd: wt,
        # a suite run by a launcher inherits its MENARD_HANDOFF, which skips this launcher's hand-over
        env: [{"MIX_ENV", "dev"}, {"MENARD_CWD", wt}, {"MENARD_HANDOFF", nil}, {"CLAUDECODE", "1"}],
        stderr_to_stdout: true
      )

    assert status == 0, out
    assert %{"ok" => true} = out |> String.trim() |> JSON.decode!()
    refute File.exists?(calls)
  end

  test "a short verb is not queued", %{wt: wt, calls: calls} do
    assert {:ok, reply} = Verbs.Run.run(%{verb: "format", args: [], dir: wt})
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
    assert {:ok, %{queued: true, run: 5, result: result}} = Verbs.Run.run(%{verb: "e2e", args: [], dir: wt})
    pid = sleeper(dir, "all")

    assert {:ok, %{ok: true, cancelled: [%{run: 5, what: "e2e"}]}} =
             Verbs.Run.run(%{verb: "cancel", args: [], dir: wt})

    assert gone?(pid)
    assert %{"ok" => false, "cancelled" => true} = result |> File.read!() |> JSON.decode!()
    assert File.read!(calls) =~ ~r/run-queue done 77 5 \{.*"cancelled":true/
    assert {:ok, %{ok: false}} = Verbs.Run.run(%{verb: "cancel", args: [], dir: wt})
  end

  test "run cancel RUN cancels that run only", %{wt: wt, tmp_dir: dir} do
    sleeping_task(wt, dir)
    {:ok, %{run: 5}} = Verbs.Run.run(%{verb: "e2e", args: ["--only", "a"], dir: wt})
    {:ok, %{run: 6}} = Verbs.Run.run(%{verb: "e2e", args: ["--only", "b"], dir: wt})
    {a, b} = {sleeper(dir, "a"), sleeper(dir, "b")}

    assert {:ok, %{ok: true, cancelled: [%{run: 6}]}} = Verbs.Run.run(%{verb: "cancel", args: ["6"], dir: wt})
    assert gone?(b)
    assert alive?(a)
    assert {:ok, %{ok: true}} = Verbs.Run.run(%{verb: "cancel", args: [], dir: wt})
    assert gone?(a)
  end

  test "a newer run of the same verb and target cancels the older one and says so",
       %{wt: wt, tmp_dir: dir} do
    sleeping_task(wt, dir)
    {:ok, %{run: 5}} = Verbs.Run.run(%{verb: "e2e", args: ["--only", "x"], dir: wt})
    old = sleeper(dir, "x")
    File.rm!(Path.join(dir, "pid-x"))

    assert {:ok, %{queued: true, run: 6, said: said}} =
             Verbs.Run.run(%{verb: "e2e", args: ["--only", "x"], dir: wt})

    assert said == "cancelled run #5, started on older code"
    assert gone?(old)
    assert alive?(sleeper(dir, "x"))
    assert {:ok, %{ok: true}} = Verbs.Run.run(%{verb: "cancel", args: [], dir: wt})
  end

  test "a run with a different target is not touched by a newer one", %{wt: wt, tmp_dir: dir} do
    sleeping_task(wt, dir)
    {:ok, %{run: 5}} = Verbs.Run.run(%{verb: "e2e", args: ["--only", "x"], dir: wt})
    {:ok, reply} = Verbs.Run.run(%{verb: "e2e", args: ["--only", "y"], dir: wt})

    refute Map.has_key?(reply, :said)
    assert alive?(sleeper(dir, "x"))
    assert {:ok, %{ok: true, cancelled: [_, _]}} = Verbs.Run.run(%{verb: "cancel", args: [], dir: wt})
  end

  test "a whole-suite test run is refused in a ticket's worktree", %{wt: wt} do
    File.write!(Path.join(wt, "mix.exs"), "defmodule X.MixProject do\nend\n")
    File.mkdir_p!(Path.join(wt, "test/sub"))
    for name <- ~w(a b c), do: File.write!(Path.join(wt, "test/#{name}_test.exs"), "")
    File.write!(Path.join(wt, "test/sub/d_test.exs"), "")

    for args <- [[], ["test"], ["test/a_test.exs", "test/b_test.exs", "test/c_test.exs"]] do
      assert {:error, message} = Verbs.Run.run(%{verb: "test", args: args, dir: wt})
      assert message =~ "the gate runs the whole suite; name the files you changed"
    end
  end

  test "a mistyped test file is named, not taken for the whole suite", %{wt: wt} do
    File.write!(Path.join(wt, "mix.exs"), "defmodule X.MixProject do\nend\n")
    File.mkdir_p!(Path.join(wt, "test"))
    File.write!(Path.join(wt, "test/a_test.exs"), "")

    assert {:error, "no such test file: test/typo_test.exs"} =
             Verbs.Run.run(%{verb: "test", args: ["test/typo_test.exs"], dir: wt})
  end

  test "a run that goes silent is stopped as stalled, with the processes it started", %{wt: wt, tmp_dir: dir} do
    pidfile = Path.join(dir, "sleeper.pid")
    e2e_task(wt, "echo 'ok  first step'\nsleep 300 &\necho $! >#{pidfile}\nwait")

    assert {:ok, %{queued: true, result: result}} = Queue.start(wt, "e2e", [], 77, stall_s: 4)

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
