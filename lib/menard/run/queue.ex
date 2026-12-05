defmodule Menard.Run.Queue do
  @moduledoc """
  A long run (`check`, `e2e`) inside a babylon ticket's worktree does not hold its caller: it is
  registered with babylon (`babylon run-queue N`), answered at once as `queued`, and runs on as a
  detached child of the same verb with `--wait`, under its own lock, once babylon's heavy pool admits
  it (`babylon run-queue wait`; admitted, it skips job-slot). It has no wall-clock limit: it
  is stopped only when it stalls (`Menard.Run.Progress`). Its one-line
  result goes beside its log and to babylon, which types it into the session's pane.
  """

  require Logger

  alias Menard.Hook.Pulse
  alias Menard.Hook.Session
  alias Menard.Run

  # verb => babylon's kind
  @long %{"check" => "test", "e2e" => "e2e", "flaky" => "test"}
  # what every process of a queued run carries in its environment, for `cancel` to find it by
  @dir_key "MENARD_QUEUED_DIR"
  @what_key "MENARD_QUEUED_WHAT"
  @result_key "MENARD_QUEUED_RESULT"
  # how long a launcher waits on a run before handing it over, in ms
  @early 100_000

  # runs as `sh -c SCRIPT sh LOG RESULT TICKET RUN FEED CMD…`; the shell's own stdio goes to the log
  # first, so the caller's pipe is not held open. It waits for babylon's pool before the child starts
  # (exit 0 admitted: the child skips job-slot, babylon's unit counts it; 1 cancelled: nothing runs;
  # 2 babylon unreachable: go on). It ends the run's feed line, so a child that dies
  # without an answer does not leave the run open there. Its `run-queue done` is given again every
  # MENARD_DONE_POLL s (2), up to 60 tries, while babylon answers "no server", as `done/6` does.
  @script ~S"""
  log=$1 result=$2 ticket=$3 run=$4 feed=$5; shift 5
  exec </dev/null >"$log" 2>&1
  babylon run-queue wait "$ticket" "$run"; admitted=$?
  if [ "$admitted" -eq 1 ]; then
    printf '{"ok":false,"cancelled":true,"v":1,"failures":[{"kind":"cancelled","message":"run #%s was cancelled while it waited for babylon'"'"'s pool"}]}\n' "$run" >"$result"
  else
    if [ "$admitted" -eq 0 ]; then MENARD_NO_SLOT=1; export MENARD_NO_SLOT; fi
    "$@"; code=$?
    grep '^{' "$log" | grep -v '^{"progress":true' | tail -n 1 >"$result"
  fi
  if [ ! -s "$result" ]; then
    printf '{"ok":false,"v":1,"failures":[{"kind":"error","message":"the run ended with exit %s and gave no result; its output is %s"}]}\n' "$code" "$log" >"$result"
  fi
  if [ -n "$feed" ]; then
    if grep -q '"ok":true' "$result"; then verdict=green; else verdict=red; fi
    now=$(date +%s)
    printf '{"v":1,"at":%s,"kind":"run","id":%s,"ended_at":%s,"result":"%s"}\n' "$now" "$run" "$now" "$verdict" >>"$feed"
  fi
  tries=0
  until out=$(babylon run-queue done "$ticket" "$run" "$(cat "$result")" 2>&1); do
    case $out in *"no server"*) ;; *) break ;; esac
    tries=$((tries + 1)); [ "$tries" -ge 60 ] && break
    sleep "${MENARD_DONE_POLL:-2}"
  done
  printf '%s\n' "$out"
  """

  @doc "The verbs that are long enough to queue."
  @spec long?(String.t()) :: boolean()
  def long?(verb, args \\ []), do: is_map_key(@long, kind_of(verb, args))

  @doc """
  The queued runs of `dir`'s checkout that are still running, each `%{run, ticket, pane, what,
  result}`, lowest run first: every process of a run carries its babylon run number, its checkout
  and what it runs in its environment, so nothing is kept beside it.
  """
  @spec running(String.t(), keyword()) :: [map()]
  def running(dir, opts \\ []) do
    ticket = worktree_ticket(dir, opts)

    # one record a run: a process in a pane of a tmux server the run started has its own TMUX_PANE
    recs =
      for {_pid, env} <- Menard.env_procs(["#{@dir_key}=#{Path.expand(dir)}"]),
          run = env["BABYLON_RUN"],
          do: %{
            run: String.to_integer(run),
            ticket: ticket,
            pane: env["TMUX_PANE"],
            session: env["CLAUDE_CODE_SESSION_ID"],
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
  @spec cancel(String.t(), pos_integer() | nil, keyword()) :: [map()]
  def cancel(dir, run \\ nil, opts \\ []) do
    for rec <- running(dir, opts), run in [nil, rec.run] do
      kill_run(dir, rec.run)

      json =
        JSON.encode!(%{
          ok: false,
          cancelled: true,
          v: 1,
          failures: [%{kind: "cancelled", message: "run ##{rec.run} was cancelled"}]
        })

      if rec.result, do: File.write!(rec.result, json <> "\n")

      close(
        %{ticket: rec.ticket, run: Integer.to_string(rec.run), pane: rec.pane, session: rec.session},
        json,
        opts
      )

      rec
    end
  end

  @doc """
  The running runs of `dir` that run `what` (a verb and its args as babylon was told them), killed
  with what they started: babylon cancels the older of two runs of one command when the newer is
  registered, but only marks it, and its processes would run on. Not ended at babylon: it has.
  """
  @spec replace(String.t(), String.t(), keyword()) :: [map()]
  def replace(dir, what, opts \\ []) do
    for rec <- running(dir, opts), rec.what == what do
      kill_run(dir, rec.run)
      Pulse.ended(rec.session, rec.run, JSON.encode!(%{cancelled: true}), opts[:pulse_dir])
      rec
    end
  end

  @doc """
  The babylon ticket whose worktree `dir` is: a linked git worktree on a `tN-…` branch, with
  babylon on PATH and the session's tmux pane known. `nil` anywhere else.
  """
  @spec ticket(String.t(), keyword()) :: pos_integer() | nil
  def ticket(dir, opts \\ []), do: if(pane(opts) != nil, do: worktree_ticket(dir, opts))

  @doc """
  The babylon ticket whose worktree `dir` is, as `ticket/1` has it, for a caller that does not
  know the session's pane (the door's server serves every session of a profile).
  """
  @spec worktree_ticket(String.t(), keyword()) :: pos_integer() | nil
  def worktree_ticket(dir, opts \\ []) do
    with true <- exe("babylon", opts) != nil,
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
  babylon answers that this run is already green at the head (nothing runs); `stall_s:` replaces
  the seconds of silence that stop it. `opts` also carry the environment the queue reads, as `timer/2`
  has them: `path:` for what finds `babylon` and `setsid` and is the child's `PATH`, `pane:` for the
  session's `TMUX_PANE`. `:sync` when it could not be queued (babylon refused, no
  `setsid`, no `bin/menard` to run the child): the caller runs it as it always did.
  """
  @spec start(String.t(), String.t(), [String.t()], pos_integer(), keyword()) :: {:ok, map()} | :sync
  def start(dir, verb, args, ticket, opts \\ []) do
    kind = Map.fetch!(@long, kind_of(verb, args))
    session = current_session(Process.get(:menard_session, %{}))
    env = child_env(opts) ++ if(session, do: [{"CLAUDE_CODE_SESSION_ID", session}], else: [])
    what = Enum.join([verb | args], " ")

    # the child is `bin/menard`: where menard is a project's dependency it has none, and runs here
    with true <- File.regular?(Menard.bin()),
         setsid when setsid != nil <- exe("setsid", opts),
         {out, 0} <-
           babylon(["run-queue", Integer.to_string(ticket), "--kind", kind, "--what", what], opts),
         {:queued, run} <- answer(out) do
      replaced = replace(dir, what, opts)
      Pulse.started(session, run, what, opts[:pulse_dir])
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
          run
        ] ++ if(opts[:stall_s], do: ["--stall", Integer.to_string(opts[:stall_s])], else: []) ++ [verb | args]

      case System.cmd(
             setsid,
             ["-f", "sh", "-c", @script, "sh", log, result, Integer.to_string(ticket), run] ++
               [Pulse.feed(session, opts[:pulse_dir])] ++ child,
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

          done(ticket, run, failure, opts)
          Pulse.ended(session, run, failure, opts[:pulse_dir])

          :sync
      end
    else
      {:green, line} -> {:ok, %{ok: true, queued: false, green: line}}
      _ -> :sync
    end
  end

  @doc """
  The timer of a run the launcher may hand over (`MENARD_HANDOFF` names the directory it waits in,
  see `bin/menard`): a process that, when the run is still going after `early/0` ms, registers it
  with babylon (in a ticket's worktree; elsewhere it is numbered here) and tells the launcher by
  writing `handoff` there, so the caller is answered `queued` while the run goes on. `nil` where no
  launcher waits.

  `opts` give what the queue otherwise reads from the VM's environment, each, even `nil`, in its
  place: `handoff:` (`MENARD_HANDOFF`), `handoff_after:` (`MENARD_HANDOFF_AFTER`, in ms), `pane:`
  (`TMUX_PANE`) and `path:` (`PATH`, where `babylon` and `setsid` are found and the one the child
  gets). `what:` is the run's command (its verb and args), which babylon tells two runs apart by.
  """
  @spec timer(String.t(), keyword()) :: pid() | nil
  def timer(dir, opts \\ []) do
    case opt(opts, :handoff, "MENARD_HANDOFF") do
      nil ->
        nil

      hdir ->
        verb = self()

        spawn_link(fn ->
          wait_out(hdir, %{ticket: ticket(dir, opts), pane: pane(opts)}, early(opts), verb, opts)
        end)
    end
  end

  @doc """
  The run is over, with `reply`: stops `timer`, and where it handed the run over, closes the run
  with `reply` at babylon, which types it into the session's pane.
  """
  @spec settle(pid() | nil, map(), keyword()) :: :ok
  def settle(timer, reply, opts \\ [])
  def settle(nil, _reply, _opts), do: :ok

  def settle(timer, reply, opts) do
    send(timer, {:stop, self()})

    receive do
      {:timer, nil} ->
        :ok

      {:timer, handed} ->
        close(handed, JSON.encode!(reply), opts)
    end
  end

  @doc """
  The run of the verb in `dir` registered with babylon where the caller's session cannot say whose
  it is (a door's request carries no environment): the ticket is the worktree's, the pane the one
  that holds it. `result` is the file its answer lands in. Outside a ticket's worktree, or when
  babylon refuses, `local` has it numbered here (no ticket, no pane); without it, `:none`. `opts`
  are `timer/2`'s, `what:` too.
  """
  @spec hand_over(String.t(), boolean(), keyword()) :: {:ok, map()} | :none
  def hand_over(dir, local \\ false, opts \\ []) do
    with ticket when ticket != nil <- worktree_ticket(dir, opts),
         {:show, {out, 0}} <- {:show, babylon(["show", Integer.to_string(ticket)], opts, [])},
         {:claim, {:ok, %{"claimed_by" => "%" <> _ = pane}}} <- {:claim, JSON.decode(out)},
         {:register, {:ok, run}} <- {:register, register(ticket, "test", pane, opts)} do
      {:ok, handed(dir, %{ticket: ticket, run: run, pane: pane})}
    else
      nil when local -> {:ok, handed(dir, %{ticket: nil, run: local_run(), pane: nil})}
      {step, _} when local -> {:ok, handed(dir, local_miss(step, nil))}
      _ -> :none
    end
  end

  @doc """
  The answer to a caller whose run `pid` was handed over: `queued`, the run's number, the `log` it
  writes and the `result` file its answer lands in, and what to do now.
  """
  @spec handed_reply(map(), pid()) :: map()
  def handed_reply(handed, pid) do
    log =
      with {:dictionary, dict} <- Process.info(pid, :dictionary), do: dict[:menard_run_log]

    %{
      queued: true,
      run: String.to_integer(handed.run),
      log: log,
      result: handed.result,
      notify: notify(handed)
    }
    |> Map.reject(fn {_k, v} -> v == nil end)
  end

  @doc """
  `fun`'s answer, `{:ok, map}` or `{:error, why}`, run here in a process of its own: when it is still
  going after `early/0` ms the caller is answered `queued` (`handed_reply/2`) and the run goes on,
  its answer written to `result` (and, in a ticket's worktree, typed into the session's pane).
  """
  @spec within(String.t(), (-> {:ok, map()} | {:error, String.t()}), keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def within(dir, fun, opts \\ []) do
    # the run is its caller's, in a VM every session shares: it keeps the caller's session and directory
    {cwd, session} = {Process.get(:menard_cwd), Process.get(:menard_session)}
    what = Process.get(:menard_run_what)

    work = fn ->
      if cwd, do: Process.put(:menard_cwd, cwd)
      if session, do: Process.put(:menard_session, session)
      if what, do: Process.put(:menard_run_what, what)
      exit({:ran, Menard.Calls.run(fun)})
    end

    # the closer owns the run from its start, so a run that ends while it is being handed over
    # still has its own answer, to give the caller or to close with
    caller = self()
    ref = make_ref()
    closer = spawn(fn -> closer(work, caller, ref, opts) end)

    receive do
      {^ref, :done, reply} -> reply
    after
      early(opts) ->
        send(closer, {:early, caller, ref})

        receive do
          {^ref, :done, reply} ->
            reply

          {^ref, :running, pid} ->
            handed = handing_over(dir, if(what, do: [what: what] ++ opts, else: opts))
            send(closer, {:handed, Map.put(handed, :session, announce(handed.run, pid, opts, what))})
            {:ok, handed_reply(handed, pid)}
        end
    end
  end

  @doc "A handed-over run closed with its result `json`: written to its `result` file, and, in a ticket's worktree, closed at babylon, which types it into the pane."
  @spec close(map() | nil, String.t(), keyword()) :: :ok
  def close(handed, json, opts \\ [])
  def close(nil, _json, _opts), do: :ok

  def close(%{ticket: ticket, run: run, pane: pane} = handed, json, opts) do
    if file = handed[:result], do: File.write(file, json <> "\n")

    if ticket, do: done(ticket, run, json, opts, pane)

    Pulse.ended(handed[:session], run, json, opts[:pulse_dir])
  end

  @doc "How long a verb in a ticket's worktree runs before it is answered `queued`, in ms: the launcher's and the door's."
  @spec early(keyword()) :: pos_integer()
  def early(opts \\ []) do
    case opt(opts, :handoff_after, "MENARD_HANDOFF_AFTER") do
      nil -> @early
      ms -> to_integer(ms)
    end
  end

  @doc false
  @spec script() :: String.t()
  def script, do: @script

  defp wait_out(hdir, %{ticket: ticket, pane: pane}, after_ms, verb, opts) do
    receive do
      {:stop, from} -> send(from, {:timer, nil})
    after
      after_ms ->
        handed =
          case register(ticket, "test", pane, opts) do
            {:ok, run} ->
              handed = %{ticket: ticket, run: run, pane: pane, result: Path.join(hdir, "out")}

              reply = handed_reply(handed, verb)

              File.write!(Path.join(hdir, "handoff.tmp"), JSON.encode!(reply) <> "\n")
              File.rename!(Path.join(hdir, "handoff.tmp"), Path.join(hdir, "handoff"))
              %{ticket: ticket, run: run, pane: pane, session: announce(run, verb, opts)}

            :error ->
              nil
          end

        receive do
          {:stop, from} -> send(from, {:timer, handed})
        end
    end
  end

  defp register(nil, _kind, _pane, _opts), do: {:ok, local_run()}

  # one slow or failed babylon call must not cost the session its wake-up: tried twice
  # without `what` babylon takes two open runs of a kind as one command and cancels the older
  defp register(ticket, kind, pane, opts, tries \\ 2) do
    what = if w = opts[:what], do: ["--what", w], else: []

    with {out, 0} <-
           babylon(["run-queue", Integer.to_string(ticket), "--kind", kind] ++ what, opts, pane: pane),
         [_, run] <- Regex.run(~r/^run #(\d+)/, out) do
      {:ok, run}
    else
      _ when tries > 1 -> register(ticket, kind, pane, opts, tries - 1)
      _ -> :error
    end
  end

  # a result given while babylon restarts is lost and its run stays open: given again until it is
  # back (a restart takes seconds), but not when babylon refuses it
  defp done(ticket, run, json, opts, pane \\ nil, tries \\ 60) do
    case babylon(["run-queue", "done", Integer.to_string(ticket), run, json], opts, pane: pane) do
      {out, code} when code != 0 and tries > 1 ->
        if out =~ "no server" do
          Process.sleep(Keyword.get(opts, :done_poll, 2_000))
          done(ticket, run, json, opts, pane, tries - 1)
        end

      _ ->
        :ok
    end
  end

  # a run numbered here inside a ticket's worktree: what missed, said in the reply and the log
  defp local_miss(step, detail) do
    why =
      case step do
        :show -> "`babylon show` failed"
        :claim -> "the ticket is not held by a tmux pane"
        :register -> "`babylon run-queue` did not register the run, twice"
        :raised -> "calling babylon raised: #{detail}"
      end

    Logger.warning("menard: a run handed over in a ticket's worktree is not registered: #{why}")
    %{ticket: nil, run: local_run(), pane: nil, missed: why}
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

  defp pane(opts),
    do: if(Keyword.has_key?(opts, :pane), do: opts[:pane], else: Menard.session_env("TMUX_PANE"))

  # an option given, even as nil, is the answer; one left out is the VM's environment's
  defp opt(opts, key, env) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> value
      :error -> System.get_env(env)
    end
  end

  defp to_integer(ms) when is_integer(ms), do: ms
  defp to_integer(ms), do: String.to_integer(ms)

  defp exe(name, opts) do
    case opt(opts, :path, "PATH") do
      nil ->
        nil

      path ->
        with charlist when is_list(charlist) <-
               :os.find_executable(String.to_charlist(name), String.to_charlist(path)),
             do: List.to_string(charlist)
    end
  end

  # what a child of the queue gets in its environment where the VM's would be wrong
  defp child_env(opts, pane \\ nil) do
    pane = if pane, do: pane, else: pane(opts)
    [{"TMUX_PANE", pane}] ++ if(Keyword.has_key?(opts, :path), do: [{"PATH", opts[:path]}], else: [])
  end

  defp babylon(args, opts, env_opts \\ []) do
    System.cmd(exe("babylon", opts) || "babylon", args,
      env: child_env(opts, env_opts[:pane]),
      stderr_to_stdout: true
    )
  end

  # babylon answers `already green on SHA` for a run it will not repeat, else `run #N …`
  defp answer(out) do
    case {Regex.run(~r/^already green on .*$/m, out), Regex.run(~r/^run #(\d+)/, out)} do
      {[line], _} -> {:green, line}
      {nil, [_, run]} -> {:queued, run}
      _ -> :error
    end
  end

  defp handed(dir, handed),
    do: Map.put(handed, :result, Run.log_path(dir, ["handed", handed.run]) <> ".result.json")

  defp failed(why), do: JSON.encode!(%{ok: false, v: 1, failures: [%{kind: "error", message: why}]})

  defp local_run, do: Integer.to_string(System.os_time(:millisecond))

  defp notify(%{ticket: nil, result: result} = handed) do
    missed = if why = handed[:missed], do: "not registered with babylon (#{why}): ", else: ""

    missed <>
      "nothing will tell you when it ends: wait with `menard run last --wait` (call it again if it " <>
      "answers running), or read #{result}, the run's answer; the log has what it said so far"
  end

  defp notify(_handed), do: "babylon will type the result into this pane; end your turn"

  # runs the work; tells the caller its answer if it ends first, else closes the handed-over run with it
  defp closer(work, caller, ref, opts) do
    {pid, mon} = spawn_monitor(work)

    receive do
      {:DOWN, ^mon, :process, ^pid, reason} ->
        send(caller, {ref, :done, reply_of(reason)})

      {:early, ^caller, ^ref} ->
        send(caller, {ref, :running, pid})
        await_handed(pid, mon, opts)
    end
  end

  defp await_handed(pid, mon, opts, ended \\ nil, handed \\ nil)

  defp await_handed(_pid, _mon, opts, {_, _} = ended, %{} = handed),
    do: close(handed, ended_json(ended), opts)

  defp await_handed(pid, mon, opts, ended, handed) do
    receive do
      {:DOWN, ^mon, :process, ^pid, reason} -> await_handed(pid, mon, opts, reply_of(reason), handed)
      {:handed, h} -> await_handed(pid, mon, opts, ended, h)
    end
  end

  # a babylon that cannot be called leaves the run numbered here: the closer is always told
  defp handing_over(dir, opts) do
    {:ok, handed} = hand_over(dir, true, opts)
    handed
  rescue
    e -> handed(dir, local_miss(:raised, Exception.message(e)))
  end

  # the work process `pid` is the session's: its dictionary has the session's env and what it runs;
  # a caller that knows what it runs (`within`) says so, so the target never waits on the work's start
  defp announce(run, pid, opts, what \\ nil) do
    dict = with {:dictionary, dict} <- Process.info(pid, :dictionary), do: dict

    session = current_session(dict[:menard_session] || %{})

    Pulse.started(session, run, what || dict[:menard_run_what], opts[:pulse_dir])
    session
  end

  defp current_session(env),
    do: Session.current(env) || System.get_env("CLAUDE_CODE_SESSION_ID")

  defp reply_of({:ran, reply}), do: reply
  defp reply_of(reason), do: {:error, "the run died: #{inspect(reason)}"}

  defp ended_json({:ok, reply}), do: Menard.encode(reply)
  defp ended_json({:error, why}), do: failed(why)
end
