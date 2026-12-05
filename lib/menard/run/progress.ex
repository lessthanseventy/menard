defmodule Menard.Run.Progress do
  @moduledoc """
  A long run's report while it runs: one JSON line per unit as it finishes (an e2e step, a mix
  task of `check`'s alias), said on the run's notice channel (the log of a queued run, the stderr
  of a `--wait` one), kept in a file `status/1` reads by the run's id, and, for the first failure of
  a queued run, told to babylon. Passes are never told to babylon: they would wake a session to say
  nothing.
  """

  @trace ~r/^(->|<-) (?:Running|Ran) mix (\S.*?)(?: \(inside [\w.]+\)| in \d+ms)?$/
  # a test stage says how many tests it has run this often, at most
  @tick 10

  alias Menard.Run.Output

  @doc """
  Starts the report of a run. `run_id:` names its status file, `ticket:` is whom babylon tells of
  the first failure, `log:` is the run's log, named on a failure's line, `fail_fast:` has `lines/3`
  answer `:halt` at it, `tick:` is the seconds between the test counts a test stage says (10),
  `phases:` has a compile say its slot wait, its phase and its first error or warning, `dir:` and
  `what:` are the checkout and the command, kept for `list/1`, `notice:` is the file its lines are
  said to (`MENARD_NOTICE` when not given; none, they are kept in the status file alone).
  """
  @spec start(keyword()) :: pid()
  def start(opts) do
    now = System.monotonic_time(:second)

    {:ok, pid} =
      Agent.start(fn ->
        %{
          id: opts[:run_id],
          dir: opts[:dir] && Path.expand(opts[:dir]),
          what: opts[:what],
          ticket: opts[:ticket],
          log: opts[:log],
          fail_fast: opts[:fail_fast] == true,
          started: now,
          moved: now,
          stall_s: opts[:stall_s],
          stalled: nil,
          quiet_verb: opts[:quiet_verb],
          heard: nil,
          slot_wait: false,
          always_test: opts[:always_test] == true,
          started_at: System.os_time(:second),
          done: 0,
          failed: [],
          last: nil,
          last_at: System.os_time(:second),
          open: [],
          running_since: nil,
          tests: 0,
          tests_failed: 0,
          test_failures: [],
          counted: 0,
          tick: opts[:tick] || @tick,
          ticked: now,
          line_start: true,
          phases: opts[:phases] == true,
          phase: nil,
          phase_since: nil,
          waited_s: nil,
          errored: false,
          told: false,
          telling: nil,
          ended: false,
          pid: System.pid(),
          notice: Keyword.get_lazy(opts, :notice, fn -> System.get_env("MENARD_NOTICE") end)
        }
        |> save()
      end)

    pid
  end

  @doc "The file run `id`'s progress is kept in, for `status/1`."
  @spec status_file(pos_integer()) :: String.t()
  def status_file(id), do: Path.join(System.tmp_dir!(), "menard-run-#{id}.progress.json")

  @doc "What `Menard.host_cmd/3` is given as `watch:` for `run`: nothing where the run does not report."
  @spec watcher(map()) :: ([String.t()], String.t() -> :ok | :halt) | nil
  def watcher(%{progress: pid}) when is_pid(pid), do: &lines(pid, &1, &2)
  def watcher(_run), do: nil

  @doc """
  The complete output lines the run has printed since the last call (none: it was quiet), and the
  raw text they came from, whose dots are the tests ExUnit has run: `:halt` once a failure should
  end a `--fail-fast` run.
  """
  @spec lines(pid(), [String.t()], String.t()) :: :ok | :halt
  def lines(pid, lines, raw \\ "") do
    Agent.get_and_update(pid, fn state ->
      state = Enum.reduce(lines, state, fn l, s -> s |> line(unprefixed(l)) |> slot(unprefixed(l)) end)
      state = state |> counted(raw) |> heard(lines, raw) |> ticked() |> stall()
      halt? = (state.fail_fast and state.failed != []) or state.stalled != nil
      {if(halt?, do: :halt, else: :ok), save(state)}
    end)
  end

  @doc """
  Why the run was halted as stalled, `nil` when it was not: no unit finished and no test was counted
  for `quiet_s` seconds (`stall_s:` of `start/1`). A run started with `quiet_verb:` (one with no units:
  build, credo, smoke, judge) is stalled when it printed nothing for that long, and the map has
  its `verb` and the last line it `heard`. `unit` is the open mix task or the last unit that
  finished, `tests` how many had run. Time spent waiting for a job slot is the machine's load, not a
  stall.
  """
  @spec stalled(pid()) ::
          %{
            required(:quiet_s) => non_neg_integer(),
            required(:unit) => String.t() | nil,
            required(:tests) => non_neg_integer(),
            optional(:verb) => String.t(),
            optional(:heard) => String.t() | nil
          }
          | nil
  def stalled(pid), do: Agent.get(pid, & &1.stalled)

  @doc "Ends the report: a mix task started and never finished is the failed one when the run was not `ok`."
  @spec finish(pid(), boolean()) :: :ok
  def finish(pid, ok?) do
    telling =
      Agent.get_and_update(pid, fn state ->
        state = unfinished(state, ok?)
        {state.telling, save(%{state | ended: true})}
      end)

    Agent.stop(pid)
    await(telling)
  end

  @doc """
  What run `id` has done so far, from its status file: `done`, the `failed` units, `last` finished,
  `elapsed_s`, `quiet_s` since it last finished one, the mix task `running_unit` and `running_for_s`
  (an e2e run has none: `last` is the step it is after), the `tests` and `tests_failed` its test
  stage has run so far (at least: only the dots ExUnit printed on their own are counted), and its
  `state`: `running`, `done`, or `dead` (its process is gone and it never said it ended). A compile
  has its `phase` and `phase_for_s` instead, and `waited_s` once it held a slot. `nil` for a run
  that reported nothing.
  """
  @spec status(pos_integer()) :: map() | nil
  def status(id) do
    with %{} = saved <- read(id), do: describe(id, saved)
  end

  @doc """
  The runs of checkout `dir` that left a status file, newest first, each as `status/1` gives it
  plus the `what` it ran and its `log`.
  """
  @spec list(String.t()) :: [map()]
  def list(dir) do
    dir = Path.expand(dir)

    runs =
      for file <- Path.wildcard(Path.join(System.tmp_dir!(), "menard-run-*.progress.json")),
          [id] = Regex.run(~r/menard-run-(\d+)\.progress\.json$/, file, capture: :all_but_first),
          id = String.to_integer(id),
          %{"dir" => ^dir} = saved <- [read(id)],
          do: {saved["started_at"], describe(id, saved)}

    runs |> Enum.sort_by(&elem(&1, 0), :desc) |> Enum.map(&elem(&1, 1))
  end

  defp read(id) do
    with {:ok, text} <- File.read(status_file(id)),
         {:ok, saved} <- JSON.decode(text) do
      saved
    else
      _ -> nil
    end
  end

  defp describe(id, saved) do
    now = System.os_time(:second)

    %{
      run: id,
      what: saved["what"],
      log: saved["log"],
      state: state(saved),
      running_unit: saved["running_unit"],
      running_for_s: if(saved["running_since"], do: now - saved["running_since"]),
      phase: saved["phase"],
      phase_for_s: if(saved["phase_since"], do: now - saved["phase_since"]),
      waited_s: saved["waited_s"],
      tests: saved["tests"],
      tests_failed: saved["tests_failed"],
      done: saved["done"],
      failed: saved["failed"],
      last: saved["last"],
      elapsed_s: now - saved["started_at"],
      quiet_s: now - saved["last_at"]
    }
  end

  defp state(%{"ended" => true}), do: "done"
  defp state(saved), do: if(alive?(saved["pid"]), do: "running", else: "dead")

  # a run killed outside `finish/2` leaves its file saying it is running
  # (with no `kill` to ask, the file's word stands)
  defp alive?(pid) do
    case System.find_executable("kill") do
      nil -> true
      kill -> match?({_, 0}, System.cmd(kill, ["-0", to_string(pid)], stderr_to_stdout: true))
    end
  end

  defp line(%{phases: true} = state, text) do
    cond do
      phase = compile_phase(text) ->
        phased(state, phase)

      not state.errored and text =~ ~r/^\s*(?:error|warning):|^\*\* \(|^\S+\.zig:\d+:\d+: error:/ ->
        errored(state, text)

      true ->
        state
    end
  end

  defp line(state, text) do
    cond do
      match = Regex.run(~r/^ok {2,}(\S.*)$/, text) -> unit(state, List.last(match), "ok", nil)
      # said as it is read: its screen is on the lines below, in the log and the run's result
      match = Regex.run(~r/^FAIL {2,}(\S.*)$/, text) -> unit(state, List.last(match), "failed", nil)
      test_stage?(state) and text =~ ~r/^\s+\d+\) (?:test|doctest) / -> failed_test(state, text)
      test_stage?(state) and match?(%{test_failures: [%{at: nil} | _]}, state) -> placed(state, text)
      true -> trace(state, text)
    end
  end

  # a wait for a job slot is admission, not the run: the stall clock starts when the slot is held
  defp slot(state, text) do
    cond do
      text =~ ~r/^job-slot: all \d+ slots busy, waiting/ -> %{state | slot_wait: true, moved: tick()}
      text =~ ~r/^job-slot: got slot/ -> %{state | slot_wait: false, moved: tick()}
      true -> state
    end
  end

  defp stall(%{stall_s: nil} = state), do: state
  defp stall(%{stalled: %{}} = state), do: state
  defp stall(%{slot_wait: true} = state), do: state

  defp stall(state) do
    quiet = tick() - state.moved

    if quiet >= state.stall_s,
      do: %{state | stalled: stalled_map(state, quiet)},
      else: state
  end

  defp stalled_map(%{quiet_verb: nil} = state, quiet),
    do: %{quiet_s: quiet, unit: List.last(state.open) || state.last, tests: state.tests}

  defp stalled_map(state, quiet),
    do: %{quiet_s: quiet, unit: nil, tests: state.tests, verb: state.quiet_verb, heard: state.heard}

  # a run with no units shows life by printing: any output, even half a line, is its movement
  defp heard(%{quiet_verb: nil} = state, _lines, _raw), do: state
  defp heard(state, [], ""), do: state

  defp heard(state, lines, _raw) do
    last = lines |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) |> List.last()
    %{state | moved: tick(), heard: last || state.heard}
  end

  defp tick, do: System.monotonic_time(:second)

  defp compile_phase(text) do
    cond do
      text =~ ~r/^job-slot: all \d+ slots busy, waiting/ ->
        {"waiting for a slot", nil}

      match = Regex.run(~r/^job-slot: got slot \d+ after (\d+)s/, text) ->
        {"running", String.to_integer(List.last(match))}

      match = Regex.run(~r/^==> (\S+)/, text) ->
        {"compiling #{List.last(match)}", nil}

      match = Regex.run(~r/^Compiling (\d+) files?\b/, text) ->
        {"compiling #{List.last(match)} files", nil}

      true ->
        nil
    end
  end

  defp phased(state, {phase, waited}) do
    said(
      state,
      %{
        progress: true,
        unit: "compile",
        phase: phase,
        elapsed_s: System.monotonic_time(:second) - state.started
      }
      |> then(&if waited, do: Map.put(&1, :waited_s, waited), else: &1)
      |> Menard.encode()
    )

    %{
      state
      | phase: phase,
        phase_since: System.os_time(:second),
        waited_s: waited || state.waited_s,
        moved: tick()
    }
  end

  defp errored(state, text) do
    said(
      state,
      %{
        progress: true,
        unit: "compile",
        error: text,
        elapsed_s: System.monotonic_time(:second) - state.started
      }
      |> Menard.encode()
    )

    %{state | errored: true}
  end

  defp trace(state, text) do
    case Regex.run(@trace, text) do
      [_, "->", task] -> opened(state, task)
      [_, "<-", task] -> finished(state, task)
      nil -> state
    end
  end

  defp opened(%{open: []} = state, task), do: %{state | open: [task], running_since: System.os_time(:second)}
  defp opened(state, task), do: %{state | open: [task | state.open]}

  # `<-` names the bare task (`cmd`), `->` the line it was started with (`cmd echo one`)
  defp finished(%{open: [opened]} = state, _task),
    do: unit(%{state | open: [], running_since: nil}, opened, "ok", nil)

  defp finished(%{open: [_ | rest]} = state, _task), do: %{state | open: rest}
  defp finished(state, _task), do: state

  # an alias step mix started and never finished is the one that failed
  defp unfinished(%{open: open} = state, false) when open != [] do
    unit(%{state | open: [], running_since: nil}, List.last(open), "failed", %{
      kind: "step",
      message: "mix #{List.last(open)} failed"
    })
  end

  defp unfinished(state, _ok), do: state

  defp test_stage?(%{always_test: true}), do: true
  defp test_stage?(%{open: []}), do: false
  defp test_stage?(%{open: open}), do: List.last(open) =~ ~r/^test\b/

  # while a test stage is open, ExUnit's dots (`.` passed, `*` skipped, `?` invalid) are the tests
  # run so far: each line's leading run of them, as the output gives it. A failed test prints no
  # character but its numbered report, counted from that report's header line (`line/2`).
  defp counted(state, raw) do
    if test_stage?(state) do
      raw
      |> String.graphemes()
      |> Enum.reduce(state, fn
        "\n", s -> %{s | line_start: true}
        c, %{line_start: true} = s when c in [".", "*", "?"] -> count(s, c)
        _c, s -> %{s | line_start: false}
      end)
    else
      state
    end
  end

  defp failed_test(state, text) do
    name = text |> String.replace(~r/^\s+\d+\) (?:test|doctest) /, "") |> String.trim()
    state = count(state, "F")
    %{state | test_failures: [%{kind: "test", name: name, at: nil} | state.test_failures]}
  end

  # ExUnit prints the failed test's file and line right under its header; any other line is read
  # as it would be without a failure waiting for its place (a `<- Ran mix test` still closes the stage)
  defp placed(%{test_failures: [failure | rest]} = state, text) do
    case Regex.run(~r/^\s+(\S+\.exs?:\d+)$/, text) do
      [_, at] ->
        state = %{state | test_failures: [%{failure | at: at} | rest]}
        tell_test(state)
        state

      nil ->
        trace(state, text)
    end
  end

  # a plain `test` counts for the stall clock alone: it has never said its count
  defp tell_test(%{always_test: true}), do: :ok
  defp tell_test(state), do: said(state, test_line(state))

  defp test_line(state) do
    Menard.encode(%{
      progress: true,
      unit: "test",
      result: "running",
      tests: state.tests,
      failed: state.tests_failed,
      failures: Enum.reverse(state.test_failures),
      elapsed_s: System.monotonic_time(:second) - state.started
    })
  end

  defp count(state, "F"),
    do: %{state | tests: state.tests + 1, tests_failed: state.tests_failed + 1, moved: tick()}

  defp count(state, _pass), do: %{state | tests: state.tests + 1, moved: tick()}

  # the count so far, a line every `@tick` seconds a test stage has run more
  defp ticked(%{tests: tests, counted: tests} = state), do: state

  defp ticked(state) do
    now = System.monotonic_time(:second)

    if now - state.ticked < state.tick do
      state
    else
      tell_test(state)

      %{state | ticked: now, counted: state.tests}
    end
  end

  defp unit(state, name, result, failure) do
    done = state.done + 1
    failed = if result == "failed", do: state.failed ++ [name], else: state.failed
    elapsed = System.monotonic_time(:second) - state.started

    line =
      %{progress: true, unit: name, result: result, done: done, elapsed_s: elapsed}
      |> then(&if failure, do: Map.put(&1, :failure, failure), else: &1)
      |> then(&if result == "failed" and state.log, do: Map.put(&1, :log, state.log), else: &1)
      |> Menard.encode()

    said(state, line)
    state = %{state | done: done, failed: failed, last: name, last_at: System.os_time(:second), moved: tick()}
    if result == "failed" and not state.told, do: told(state, line), else: state
  end

  # the run's own notice channel: the launcher's stderr as it was given. A run with none (the MCP
  # server's, a test's) keeps its progress in the status file alone, not on the VM's stderr.
  defp said(%{notice: path}, line) do
    if is_binary(path), do: File.write(path, line <> "\n", [:append])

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
      |> Map.take([
        :dir,
        :what,
        :log,
        :done,
        :failed,
        :last,
        :started_at,
        :last_at,
        :ended,
        :pid,
        :running_since,
        :phase,
        :phase_since,
        :waited_s,
        :tests,
        :tests_failed
      ])
      |> Map.put(:running_unit, List.last(state.open))

    File.write(status_file(id), saved |> Output.scrub() |> JSON.encode!())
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
