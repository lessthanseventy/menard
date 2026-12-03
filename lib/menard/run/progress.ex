defmodule Menard.Run.Progress do
  @moduledoc """
  A long run's report while it runs: one JSON line per unit as it finishes (an e2e step, a mix
  task of `check`'s alias), said on the run's notice channel (the log of a queued run, the stderr
  of a `--wait` one), kept in a file `status/1` reads by the run's id, and, for the first failure of
  a queued run, told to babylon. Passes are never told to babylon: they would wake a session to say
  nothing.
  """

  @trace ~r/^(->|<-) (?:Running|Ran) mix (\S.*?)(?: \(inside [\w.]+\)| in \d+ms)?$/

  @doc """
  Starts the report of a run. `run_id:` names its status file, `ticket:` is whom babylon tells of
  the first failure, `fail_fast:` has `lines/2` answer `:halt` at it.
  """
  @spec start(keyword()) :: pid()
  def start(opts) do
    now = System.monotonic_time(:second)

    {:ok, pid} =
      Agent.start(fn ->
        %{
          id: opts[:run_id],
          ticket: opts[:ticket],
          fail_fast: opts[:fail_fast] == true,
          started: now,
          started_at: System.os_time(:second),
          done: 0,
          failed: [],
          last: nil,
          last_at: System.os_time(:second),
          pending: nil,
          open: [],
          told: false,
          telling: nil,
          ended: false,
          pid: System.pid()
        }
        |> save()
      end)

    pid
  end

  @doc "The file run `id`'s progress is kept in, for `status/1`."
  @spec status_file(pos_integer()) :: String.t()
  def status_file(id), do: Path.join(System.tmp_dir!(), "menard-run-#{id}.progress.json")

  @doc "What `Menard.host_cmd/3` is given as `watch:` for `run`: nothing where the run does not report."
  @spec watcher(map()) :: ([String.t()] -> :ok | :halt) | nil
  def watcher(%{progress: pid}) when is_pid(pid), do: &lines(pid, &1)
  def watcher(_run), do: nil

  @doc "The complete output lines the run has printed since the last call (none: it was quiet): `:halt` once a failure should end a `--fail-fast` run."
  @spec lines(pid(), [String.t()]) :: :ok | :halt
  def lines(pid, lines) do
    Agent.get_and_update(pid, fn state ->
      # an idle poll ends a failure's screen: the next line may be a long way off
      state = if lines == [], do: close(state), else: Enum.reduce(lines, state, &line(&2, unprefixed(&1)))
      {if(state.fail_fast and state.failed != [], do: :halt, else: :ok), save(state)}
    end)
  end

  @doc "Ends the report: a failure still pending is said, a mix task started and never finished is the failed one when the run was not `ok`."
  @spec finish(pid(), boolean()) :: :ok
  def finish(pid, ok?) do
    telling =
      Agent.get_and_update(pid, fn state ->
        state = state |> close() |> unfinished(ok?)
        {state.telling, save(%{state | ended: true})}
      end)

    Agent.stop(pid)
    await(telling)
  end

  @doc """
  What run `id` has done so far, from its status file: `done`, the `failed` units, `last` finished,
  `elapsed_s`, `quiet_s` since it last finished one, and whether it is still `running`. `nil` for a
  run that reported nothing.
  """
  @spec status(pos_integer()) :: map() | nil
  def status(id) do
    with {:ok, text} <- File.read(status_file(id)),
         {:ok, saved} <- JSON.decode(text) do
      now = System.os_time(:second)

      %{
        run: id,
        running: not saved["ended"] and alive?(saved["pid"]),
        running_unit: saved["running_unit"],
        done: saved["done"],
        failed: saved["failed"],
        last: saved["last"],
        elapsed_s: now - saved["started_at"],
        quiet_s: now - saved["last_at"]
      }
    else
      _ -> nil
    end
  end

  # a run killed outside `finish/2` leaves its file saying it is running
  # (with no `kill` to ask, the file's word stands)
  defp alive?(pid) do
    case System.find_executable("kill") do
      nil -> true
      kill -> match?({_, 0}, System.cmd(kill, ["-0", to_string(pid)], stderr_to_stdout: true))
    end
  end

  defp line(state, text) do
    cond do
      match = Regex.run(~r/^ok {2,}(\S.*)$/, text) -> state |> close() |> unit(List.last(match), "ok", nil)
      match = Regex.run(~r/^FAIL {2,}(\S.*)$/, text) -> %{close(state) | pending: {List.last(match), []}}
      screen = screen(state.pending, text) -> %{state | pending: screen}
      true -> state |> close() |> trace(text)
    end
  end

  defp screen({name, rows}, "      | " <> row), do: {name, [row | rows]}
  defp screen(_pending, _text), do: nil

  defp close(%{pending: nil} = state), do: state

  defp close(%{pending: {name, rows}} = state) do
    failure = %{kind: "e2e", name: name, screen: rows |> Enum.reverse() |> Enum.join("\n")}
    unit(%{state | pending: nil}, name, "failed", failure)
  end

  defp trace(state, text) do
    case Regex.run(@trace, text) do
      [_, "->", task] -> %{state | open: [task | state.open]}
      [_, "<-", task] -> finished(state, task)
      nil -> state
    end
  end

  defp finished(%{open: [_task]} = state, task), do: unit(%{state | open: []}, task, "ok", nil)
  defp finished(%{open: [_ | rest]} = state, _task), do: %{state | open: rest}
  defp finished(state, _task), do: state

  # an alias step mix started and never finished is the one that failed
  defp unfinished(%{open: open} = state, false) when open != [] do
    unit(%{state | open: []}, List.last(open), "failed", %{
      kind: "step",
      message: "mix #{List.last(open)} failed"
    })
  end

  defp unfinished(state, _ok), do: state

  defp unit(state, name, result, failure) do
    done = state.done + 1
    failed = if result == "failed", do: state.failed ++ [name], else: state.failed
    elapsed = System.monotonic_time(:second) - state.started

    line =
      %{progress: true, unit: name, result: result, done: done, elapsed_s: elapsed}
      |> then(&if failure, do: Map.put(&1, :failure, failure), else: &1)
      |> Menard.encode()

    said(line)
    state = %{state | done: done, failed: failed, last: name, last_at: System.os_time(:second)}
    if result == "failed" and not state.told, do: told(state, line), else: state
  end

  # the run's own notice channel: the launcher's stderr as it was given. A run with none (the MCP
  # server's, a test's) keeps its progress in the status file alone, not on the VM's stderr.
  defp said(line) do
    with path when is_binary(path) <- System.get_env("MENARD_NOTICE"),
         do: File.write(path, line <> "\n", [:append])

    :ok
  end

  # babylon may not have the call yet: its answer is not the run's
  defp told(%{id: id, ticket: ticket} = state, line) when id != nil and ticket != nil do
    telling =
      if babylon = System.find_executable("babylon") do
        call = ["run-queue", "failed", to_string(ticket), to_string(id), line]

        {exe, argv} =
          if t = System.find_executable("timeout"), do: {t, ["10", babylon | call]}, else: {babylon, call}

        spawn(fn -> System.cmd(exe, argv, stderr_to_stdout: true) end)
      end

    %{state | told: true, telling: telling}
  end

  defp told(state, _line), do: %{state | told: true}

  defp save(%{id: nil} = state), do: state

  defp save(%{id: id} = state) do
    saved =
      state
      |> Map.take([:done, :failed, :last, :started_at, :last_at, :ended, :pid])
      |> Map.put(:running_unit, List.last(state.open))

    File.write(status_file(id), JSON.encode!(saved))
    state
  end

  defp unprefixed(line), do: Regex.replace(~r/^\[[\w:.-]+\] /, line, "")

  # the call to babylon is its own process, so its answer never holds the run; the run waits for it
  # at the end, a little, so that the call is made before the run's own result is
  defp await(nil), do: :ok

  defp await(telling) do
    ref = Process.monitor(telling)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      15_000 -> :ok
    end
  end
end
