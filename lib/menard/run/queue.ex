defmodule Menard.Run.Queue do
  @moduledoc """
  A long run (`check`, `e2e`) inside a babylon ticket's worktree does not hold its caller: it is
  registered with babylon (`babylon run-queue N`), answered at once as `queued`, and runs on as a
  detached child of the same verb with `--wait`, under its own lock and a deadline. Its one-line
  result goes beside its log and to babylon, which types it into the session's pane.
  """

  alias Menard.Run

  # verb => {babylon's kind, the child's deadline in seconds}
  @long %{"check" => {"test", 900}, "e2e" => {"e2e", 1800}, "flaky" => {"test", 1800}}
  # the child's own deadline kills what the run started; this outer one only catches a stuck child
  @backstop 60
  # what every process of a queued run carries in its environment, for `cancel` to find it by
  @dir_key "MENARD_QUEUED_DIR"
  @what_key "MENARD_QUEUED_WHAT"
  @result_key "MENARD_QUEUED_RESULT"
  # how long a launcher waits on a run before handing it over, in ms
  @early 100_000

  # runs as `sh -c SCRIPT sh LOG RESULT TICKET RUN CMD…`; the shell's own stdio goes to the log
  # first, so the caller's pipe is not held open
  @script ~S"""
  log=$1 result=$2 ticket=$3 run=$4; shift 4
  exec </dev/null >"$log" 2>&1
  "$@"; code=$?
  grep '^{' "$log" | grep -v '^{"progress":true' | tail -n 1 >"$result"
  if [ ! -s "$result" ]; then
    printf '{"ok":false,"v":1,"failures":[{"kind":"error","message":"the run ended with exit %s and gave no result; its output is %s"}]}\n' "$code" "$log" >"$result"
  fi
  babylon run-queue done "$ticket" "$run" "$(cat "$result")"
  """

  @doc "The verbs that are long enough to queue."
  @spec long?(String.t()) :: boolean()
  def long?(verb, args \\ []), do: is_map_key(@long, kind_of(verb, args))

  @doc """
  The queued runs of `dir`'s checkout that are still running, each `%{run, ticket, pane, what,
  result}`, lowest run first: every process of a run carries its babylon run number, its checkout
  and what it runs in its environment, so nothing is kept beside it.
  """
  @spec running(String.t()) :: [map()]
  def running(dir) do
    ticket = worktree_ticket(dir)

    # one record a run: a process in a pane of a tmux server the run started has its own TMUX_PANE
    recs =
      for {_pid, env} <- Menard.env_procs(["#{@dir_key}=#{Path.expand(dir)}"]),
          run = env["BABYLON_RUN"],
          do: %{
            run: String.to_integer(run),
            ticket: ticket,
            pane: env["TMUX_PANE"],
            what: env["#{@what_key}"],
            result: env["#{@result_key}"]
          }

    recs |> Enum.uniq_by(& &1.run) |> Enum.sort_by(& &1.run)
  end

  @doc """
  The runs of `dir` that are running and are `run` (a run number; `nil` for all of them), killed
  with everything they started: each ended at babylon with a `cancelled` result, which it types
  into the session's pane, and in its result file. The runs, as `running/1` has them.
  """
  @spec cancel(String.t(), pos_integer() | nil) :: [map()]
  def cancel(dir, run \\ nil) do
    for rec <- running(dir), run in [nil, rec.run] do
      kill_run(dir, rec.run)

      json =
        JSON.encode!(%{
          ok: false,
          cancelled: true,
          v: 1,
          failures: [%{kind: "cancelled", message: "run ##{rec.run} was cancelled"}]
        })

      if rec.result, do: File.write!(rec.result, json <> "\n")
      close(%{ticket: rec.ticket, run: Integer.to_string(rec.run), pane: rec.pane}, json)
      rec
    end
  end

  @doc """
  The running runs of `dir` that run `what` (a verb and its args as babylon was told them), killed
  with what they started: babylon cancels the older of two runs of one command when the newer is
  registered, but only marks it, and its processes would run on. Not ended at babylon: it has.
  """
  @spec replace(String.t(), String.t()) :: [map()]
  def replace(dir, what) do
    for rec <- running(dir), rec.what == what do
      kill_run(dir, rec.run)
      rec
    end
  end

  @doc """
  The babylon ticket whose worktree `dir` is: a linked git worktree on a `tN-…` branch, with
  babylon on PATH and the session's tmux pane known. `nil` anywhere else.
  """
  @spec ticket(String.t()) :: pos_integer() | nil
  def ticket(dir), do: if(pane() != nil, do: worktree_ticket(dir))

  @doc """
  The babylon ticket whose worktree `dir` is, as `ticket/1` has it, for a caller that does not
  know the session's pane (the door's server serves every session of a profile).
  """
  @spec worktree_ticket(String.t()) :: pos_integer() | nil
  def worktree_ticket(dir) do
    with true <- System.find_executable("babylon") != nil,
         {out, 0} <-
           System.cmd(
             "git",
             ["-C", dir, "rev-parse", "--git-dir", "--git-common-dir", "--abbrev-ref", "HEAD"],
             stderr_to_stdout: true
           ),
         [git, common, branch] <- String.split(out, "\n", trim: true),
         true <- Path.expand(git, dir) != Path.expand(common, dir),
         [_, n] <- Regex.run(~r/^t(\d+)-/, branch) do
      String.to_integer(n)
    else
      _ -> nil
    end
  end

  @doc """
  `verb` registered with babylon for `ticket` and started detached in `dir`: `{:ok, reply}` with
  `queued`, `run`, `log` and `notify`, or `{:ok, %{ok: true, queued: false, green: line}}` when
  babylon answers that this run is already green at the head (nothing runs); `seconds:` replaces
  the verb's deadline. `:sync` when it could not be queued (babylon refused, no
  `setsid`, no `bin/menard` to run the child): the caller runs it as it always did.
  """
  @spec start(String.t(), String.t(), [String.t()], pos_integer(), keyword()) :: {:ok, map()} | :sync
  def start(dir, verb, args, ticket, opts \\ []) do
    {kind, long} = Map.fetch!(@long, kind_of(verb, args))
    seconds = opts[:seconds] || long
    env = [{"TMUX_PANE", pane()}]
    what = Enum.join([verb | args], " ")

    # the child is `bin/menard`: where menard is a project's dependency it has none, and runs here
    with true <- File.regular?(Menard.bin()),
         setsid when setsid != nil <- System.find_executable("setsid"),
         {out, 0} <-
           System.cmd(
             "babylon",
             [
               "run-queue",
               Integer.to_string(ticket),
               "--kind",
               kind,
               "--what",
               what
             ],
             env: env,
             stderr_to_stdout: true
           ),
         {:queued, run} <- answer(out) do
      replaced = replace(dir, what)
      log = Run.log_path(dir, ["queued", verb | args])
      result = log <> ".result.json"

      child =
        [
          Menard.bin(),
          "run",
          "--in",
          dir,
          "--wait",
          "--run-id",
          run,
          "--deadline",
          Integer.to_string(seconds * 1000),
          verb | args
        ]

      guard =
        case System.find_executable("timeout") do
          nil -> []
          timeout -> [timeout, "-k", "10", Integer.to_string(seconds + @backstop)]
        end

      case System.cmd(
             setsid,
             ["-f", "sh", "-c", @script, "sh", log, result, Integer.to_string(ticket), run] ++ guard ++ child,
             env: [
               {"BABYLON_RUN", run},
               {@dir_key, Path.expand(dir)},
               {@what_key, what},
               {@result_key, result} | env
             ],
             stderr_to_stdout: true
           ) do
        {_, 0} ->
          reply = %{
            queued: true,
            run: String.to_integer(run),
            log: log,
            result: result,
            notify: "babylon will type the result into this pane; end your turn"
          }

          {:ok, replaced_said(reply, replaced)}

        {out, code} ->
          # the run is registered: close it, or it stays open for babylon
          failure =
            JSON.encode!(%{
              ok: false,
              v: 1,
              failures: [
                %{
                  kind: "error",
                  message:
                    Enum.join(["setsid exited #{code} and started nothing", String.trim(out)] -- [""], ": ")
                }
              ]
            })

          System.cmd("babylon", ["run-queue", "done", Integer.to_string(ticket), run, failure],
            env: env,
            stderr_to_stdout: true
          )

          :sync
      end
    else
      {:green, line} -> {:ok, %{ok: true, queued: false, green: line}}
      _ -> :sync
    end
  end

  @doc """
  The timer of a run the launcher may hand over (`MENARD_HANDOFF` names the directory it waits in,
  see `bin/menard`): a process that, when the run is still going after `MENARD_HANDOFF_AFTER` ms
  (default #{@early}), registers it with babylon and tells the launcher by writing `handoff` there,
  so the caller is answered `queued` while the run goes on. `nil` where there is nothing to hand
  over to: no launcher waiting, or not a ticket's worktree.
  """
  @spec timer(String.t()) :: pid() | nil
  def timer(dir) do
    with hdir when is_binary(hdir) <- System.get_env("MENARD_HANDOFF"),
         ticket when ticket != nil <- ticket(dir) do
      after_ms = String.to_integer(System.get_env("MENARD_HANDOFF_AFTER") || Integer.to_string(@early))
      spawn_link(fn -> wait_out(hdir, %{ticket: ticket, pane: pane()}, after_ms) end)
    else
      _ -> nil
    end
  end

  @doc """
  The run is over, with `reply`: stops `timer`, and where it handed the run over, closes the run
  with `reply` at babylon, which types it into the session's pane.
  """
  @spec settle(pid() | nil, map()) :: :ok
  def settle(nil, _reply), do: :ok

  def settle(timer, reply) do
    send(timer, {:stop, self()})

    receive do
      {:timer, nil} ->
        :ok

      {:timer, handed} ->
        close(handed, JSON.encode!(reply))
    end
  end

  @doc """
  The run of the verb in `dir` registered with babylon where the caller's session cannot say whose
  it is (a door's request carries no environment): the ticket is the worktree's, the pane the one
  that holds it. `:none` outside a ticket's worktree, or when babylon refuses.
  """
  @spec hand_over(String.t()) :: {:ok, %{ticket: pos_integer(), run: String.t(), pane: String.t()}} | :none
  def hand_over(dir) do
    with ticket when ticket != nil <- worktree_ticket(dir),
         {out, 0} <- System.cmd("babylon", ["show", Integer.to_string(ticket)], stderr_to_stdout: true),
         {:ok, %{"claimed_by" => "%" <> _ = pane}} <- JSON.decode(out),
         {:ok, run} <- register(ticket, "test", pane) do
      {:ok, %{ticket: ticket, run: run, pane: pane}}
    else
      _ -> :none
    end
  end

  @doc "A handed-over run closed at babylon with its result `json`, which types it into the pane."
  @spec close(%{ticket: pos_integer(), run: String.t(), pane: String.t()} | nil, String.t()) :: :ok
  def close(nil, _json), do: :ok

  def close(%{ticket: ticket, run: run, pane: pane}, json) do
    System.cmd("babylon", ["run-queue", "done", Integer.to_string(ticket), run, json],
      env: [{"TMUX_PANE", pane}],
      stderr_to_stdout: true
    )

    :ok
  end

  @doc "How long a verb in a ticket's worktree runs before it is answered `queued`, in ms: the launcher's and the door's."
  @spec early() :: pos_integer()
  def early, do: @early

  @doc false
  @spec script() :: String.t()
  def script, do: @script

  defp wait_out(hdir, %{ticket: ticket, pane: pane}, after_ms) do
    receive do
      {:stop, from} -> send(from, {:timer, nil})
    after
      after_ms ->
        handed =
          case register(ticket, "test", pane) do
            {:ok, run} ->
              reply = %{
                queued: true,
                run: String.to_integer(run),
                result: Path.join(hdir, "out"),
                notify: "babylon will type the result into this pane; end your turn"
              }

              File.write!(Path.join(hdir, "handoff.tmp"), JSON.encode!(reply) <> "\n")
              File.rename!(Path.join(hdir, "handoff.tmp"), Path.join(hdir, "handoff"))
              %{ticket: ticket, run: run, pane: pane}

            :error ->
              nil
          end

        receive do
          {:stop, from} -> send(from, {:timer, handed})
        end
    end
  end

  defp register(ticket, kind, pane) do
    with {out, 0} <-
           System.cmd("babylon", ["run-queue", Integer.to_string(ticket), "--kind", kind],
             env: [{"TMUX_PANE", pane}],
             stderr_to_stdout: true
           ),
         [_, run] <- Regex.run(~r/^run #(\d+)/, out) do
      {:ok, run}
    else
      _ -> :error
    end
  end

  # a `test --flaky` repeats files many times: a long run like `check`
  defp kind_of("test", args), do: if("--flaky" in args, do: "flaky", else: "test")
  defp kind_of(verb, _args), do: verb

  # a process the run forks between one scan and its kill escapes it: scan again until none is left
  defp kill_run(dir, run, passes \\ 5) do
    killed = Menard.kill_env(["BABYLON_RUN=#{run}", "#{@dir_key}=#{Path.expand(dir)}"])
    if killed > 0 and passes > 1, do: kill_run(dir, run, passes - 1)
  end

  defp replaced_said(reply, []), do: reply

  defp replaced_said(reply, runs) do
    said = Enum.map_join(runs, ", ", &"run ##{&1.run}")
    Map.put(reply, :said, "cancelled #{said}, started on older code")
  end

  defp pane, do: Menard.session_env("TMUX_PANE")

  # babylon answers `already green on SHA` for a run it will not repeat, else `run #N …`
  defp answer(out) do
    case {Regex.run(~r/^already green on .*$/m, out), Regex.run(~r/^run #(\d+)/, out)} do
      {[line], _} -> {:green, line}
      {nil, [_, run]} -> {:queued, run}
      _ -> :error
    end
  end
end
