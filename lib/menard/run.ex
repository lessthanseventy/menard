defmodule Menard.Run do
  @moduledoc """
  The run verbs: each runs mix in the project and answers `failures` in one shape for every verb
  (`kind`, `message`, `at`; a test failure adds its name, module, source and the assertion's
  code/left/right), the counts, and a tail that is the summary, not the logs a suite prints on its
  way. `Menard.Run.Output` reads what mix printed; `mix menard.run` prints what these return, as
  one JSON line.
  """

  alias Menard.Run.Again
  alias Menard.Run.FlakeLint
  alias Menard.Run.Flakes
  alias Menard.Run.Flaky
  alias Menard.Run.FormatterConfig
  alias Menard.Run.Judge
  alias Menard.Run.Last
  alias Menard.Run.Lint
  alias Menard.Run.Lock
  alias Menard.Run.MixRunner
  alias Menard.Run.Output
  alias Menard.Run.Progress
  alias Menard.Run.Slot
  alias Menard.Run.Stages
  alias Menard.Run.Tasks

  @keep 40
  @page 2_000
  @line 200
  @reply_version 1
  # what a repo with no mix.exs answers through its mise task of that name
  @tasks ~w(check test compile)
  # the long runs, whose units are said as they finish
  @reporting ~w(check e2e)
  # no units to count: stopped when they print nothing for the stall time. `format` runs in the
  # server itself, its tools under `timeout`: no child output to watch.
  @quiet_clocked ~w(build credo smoke judge)

  @type issue :: %{kind: String.t(), message: String.t(), at: String.t()}

  @budget_s 60

  @doc """
  `result/3` under a deadline: `timeout:` in ms for the whole verb, however many mix calls it
  makes. Past it the host's mix is killed and the reply says so; the MCP door passes one under its
  client's timeout, the CLI none. `stuck_ms:` replaces the 10 s a zig project's mise task may wait
  on a lock no one lets go before the wait is ended (tests pass a shorter one); `zig build` and
  `zig test FILE` runs keep the 10 s. The calling process's `:menard_slot_env` (env pairs, see
  `Menard.Run.Slot.wrap/2`) is the pool's and the command's env for this run, in place of the VM's.
  `last: true` keeps the run as the checkout's last (`Menard.Run.Last`): only a run its caller asked
  for, never one a hook makes on its own, or it would displace the run a session is waiting on.
  """
  @spec result(String.t(), String.t(), [String.t()], keyword()) :: map()
  def result(dir, verb, args, opts) do
    # the run's context, handed to every mix it makes: its deadline, and its one log (the MCP server
    # lives across calls, and each call's output is its own)
    log = log_path(dir, [verb | args])
    # a handed-over run's caller is told where to read it (`Menard.Run.Queue.handed_reply/2`)
    Process.put(:menard_run_log, log)
    Process.put(:menard_run_what, Enum.join([verb | args], " "))
    opts = Keyword.merge(opts, dir: dir, what: Enum.join([verb | args], " "), stall_s: stall_s(opts))

    run = %{
      dir: dir,
      log: log,
      slot: not focused?(verb, args),
      stuck_ms: opts[:stuck_ms],
      slot_env: Process.get(:menard_slot_env, []),
      deadline: if(ms = opts[:timeout], do: System.monotonic_time(:millisecond) + ms),
      progress: progress(verb, args, Keyword.put(opts, :log, log))
    }

    started = System.monotonic_time(:second)

    reply =
      kept(opts[:last], {dir, verb, args}, fn ->
        reply = run(run, verb, args)
        stalled = run.progress && Progress.stalled(run.progress)
        reply = reply |> stopped_for(stalled, args) |> advised(stalled, args)
        Again.remember(dir, verb, args, reply)
        if run.progress, do: Progress.finish(run.progress, reply[:ok] == true)
        reply = if File.exists?(run.log), do: Map.put(reply, :log, run.log), else: reply

        queued_said(Map.merge(Output.scrub(reply), Map.merge(Slot.take(), Menard.take_strays())))
        |> small_said(run, started)
      end)

    # nothing is left in the caller's dictionary
    Process.delete(:menard_run_log)
    Process.delete(:menard_run_what)
    reply
  end

  @doc """
  A small check that took past its budget (60s) says where the time went: the wait on the
  project's run lock (`waited`), the rest compiling and running the tests. Under it, the reply as
  it was.
  """
  @spec slow_said(map(), integer()) :: map()
  def slow_said(reply, took) when took > @budget_s do
    waited = Map.get(reply, :waited, 0)

    Map.put(
      reply,
      :slow,
      "a small check took #{took}s: #{waited}s waiting for another run's lock in this project, " <>
        "#{took - waited}s compiling and running"
    )
  end

  def slow_said(reply, _took), do: reply

  @doc """
  Whether a run is a small check of what the caller changed, told by what it names: `test` of
  files, `compile`, `credo --changed`. Those start at once, outside the job pool; every other run
  (`check`, `e2e`, `test` of the whole suite, a build) queues in it.
  """
  @spec focused?(String.t(), [String.t()]) :: boolean()
  def focused?("test", args), do: Enum.any?(args, &Regex.match?(~r/\.(exs?|zig)(:\d+)*$/, &1))
  def focused?("compile", _args), do: true
  def focused?("credo", args), do: "--changed" in args
  def focused?(_verb, _args), do: false

  @doc """
  A run verb in the mix project at `dir` — `"check"` (its `mix precommit`), `"test"` (args: files,
  file:line), `"format"` (args: files; reports what changed), `"compile"` (warnings as
  diagnostics) — as one map with `ok`, and `log` when it ran mix. Both doors (`mix menard.run`, the
  MCP `run` tool) call this, and `deps` for its compile after an update.
  """
  @spec result(String.t(), String.t(), [String.t()]) :: map()
  def result(dir, verb, args), do: result(dir, verb, args, [])

  @doc "See `Menard.Run.FormatterConfig.formatter_inputs/1`."
  @spec formatter_inputs(String.t()) :: [String.t()]
  defdelegate formatter_inputs(dir), to: FormatterConfig

  @doc "See `Menard.Run.FormatterConfig.formatter_takes/2`."
  @spec formatter_takes(String.t(), String.t()) :: {:ok, boolean()} | {:error, String.t()}
  defdelegate formatter_takes(dir, file), to: FormatterConfig

  @doc "See `Menard.Run.FormatterConfig.read_formatter_inputs/1`."
  @spec read_formatter_inputs(String.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  defdelegate read_formatter_inputs(dir), to: FormatterConfig

  @doc """
  The reply as both doors print it: what a reader looks for, nothing it has to filter out. Green,
  `ok` and the counts; red, the failures and the seed that reproduces them. Either way the `log`,
  so a green that looks wrong can be searched. `ok`, `failures`
  and `v`, the version of this shape, are always there, so every reply is the same shape. A tail stays only where it is the answer: a
  verb with no counts (`check`, `compile`), or a failure nothing parsed.
  """
  @spec lean(map()) :: map()
  def lean(result) do
    ok = result[:ok]

    result
    |> Enum.reject(fn
      {_key, nil} -> true
      {:fetched, []} -> true
      {:tail, ""} -> true
      {:skipped, 0} -> true
      {:excluded, 0} -> true
      {:exit, _} -> ok
      {:seed, _} -> ok
      {:runs, runs} -> runs <= 1 and result[:judged] == nil
      {:order, _} -> true
      {:tail, _} -> (ok and result[:tests] != nil) or result[:failures] not in [nil, []]
      _ -> false
    end)
    |> Map.new()
    |> Map.update(:failures, [], fn failures -> failures |> brief() |> Enum.map(&located/1) end)
    |> Map.put(:v, @reply_version)
  end

  defp verb(%{dir: dir} = run, "check", args) do
    # Formatting is mechanical, as an editor does it on save: the project formatted first, so the gate
    # fails on nothing a formatter fixes, and the reply names what it formatted
    formatted = for file <- verb(run, "format", []).changed, do: Path.relative_to(file, Path.expand(dir))

    # mix's task trace on (priv/mix_debug.exs): it names each task it runs and each it finished, so
    # the alias step that failed is the one it never finished. Read here, out of every parser's way.
    {out, status, fetched} =
      MixRunner.mix_fetching(run, ["precommit"],
        require: Application.app_dir(:menard, "priv/mix_debug.exs"),
        slot: true
      )

    timings = Stages.read(out)
    {out, failed_step} = untrace(out)

    reply =
      if status != 0 and out =~ ~s(The task "precommit" could not be found),
        do: check_steps(run, args),
        else:
          out
          |> Output.parse_check(status, fetched, dir)
          |> credo_named(out, run, "--strict" in args)
          |> unparsed_named(out, run)
          |> MixRunner.step_named(failed_step)
          |> Output.explain_red(out)

    # kind "flake" is not a test failure: with one here the red tests are not run again below
    reply =
      case FlakeLint.changed(dir) do
        [] -> reply
        flakes -> %{reply | ok: false, failures: reply.failures ++ flakes}
      end

    # its failed tests once more, as `run test` does: a flake is not the change's
    reply = run |> Flakes.check_flakes(reply, failed_step) |> Judge.remember(dir)
    if reply.ok, do: warm_stale(run)

    reply = if timings.stages == [], do: reply, else: Map.merge(reply, timings)
    if formatted == [], do: reply, else: Map.put(reply, :formatted, formatted)
  end

  # Failed, a few test failures run once more (`--failed`): one that passes is the suite's flake,
  # named, not the change's
  defp verb(run, "test", args) do
    first = MixRunner.tested(run, args, run.log <> ".exunit")
    if first.ok and full?(args), do: warm_stale(run)

    reply =
      if Flakes.rerun?(first, args, run.dir),
        do:
          first
          |> Flakes.flakes(
            MixRunner.tested(run, List.delete(args, "--stale") ++ ["--failed"], run.log <> ".rerun.exunit")
          )
          |> Flakes.record_flakes(run.dir),
        else: first

    Judge.remember(reply, run.dir)
  end

  defp verb(%{dir: dir}, "format", files) do
    # no files named: what the project's own `mix format` would take, its formatter inputs. Given
    # none, this formatted nothing and answered ok, while the project's check failed.
    rel = &Path.relative_to(&1, Path.expand(dir))

    {files, broken} =
      case files do
        [] ->
          case read_formatter_inputs(dir) do
            {:ok, inputs} -> {inputs, []}
            {:error, why} -> {[], [%{kind: "format", message: why, at: ".formatter.exs"}]}
          end

        files ->
          {Enum.map(files, &Path.expand(&1, dir)), []}
      end

    {files, missing} = Enum.split_with(files, &File.regular?/1)
    missing = for file <- missing, do: %{kind: "format", message: "no such file", at: rel.(file)}
    before = Map.new(files, &{&1, File.read!(&1)})

    # menard's own formatter, not the host's bare `mix format`: it works while the host's deps do not
    # resolve or its mix.exs does not parse, and never formats without a plugin the host uses. A file
    # it cannot format (a plugin the host never built) is checked instead: formatted already, the
    # plugins left out, is no failure (the format hook blocked on files as they were at HEAD).
    failed = for {file, {:error, message}} <- Menard.Format.files(files), do: {file, message}
    passing = Menard.Format.formatted_without_plugins(Enum.map(failed, &elem(&1, 0)))

    failures =
      for {file, message} <- failed,
          file not in passing,
          do: %{kind: "format", message: message, at: rel.(file)}

    failures = broken ++ missing ++ failures
    changed = Enum.filter(files, &(File.read!(&1) != before[&1]))
    %{ok: failures == [], changed: changed, failures: failures}
  end

  defp verb(run, "compile", _args) do
    # no --force: the Elixir mix.exs requires reports, and fails on, warnings an earlier compile stored
    {out, status, fetched} = MixRunner.mix_fetching(run, ["compile", "--warnings-as-errors"], slot: true)

    %{
      ok: status == 0,
      exit: status,
      failures: Output.diagnostics(out, run.dir),
      tail: Output.tail(out),
      fetched: fetched
    }
  end

  defp verb(run, "credo", args) do
    cond do
      Lint.credo?(run.dir) -> credo(run, args)
      Lint.zlint?(run.dir) -> zlint(run, args)
      true -> %{ok: true, failures: [], skipped: "no credo in this project"}
    end
  end

  # A precommit that failed in credo printed its report as text: the same report as data puts each
  # issue in `failures`, at the alias's own strictness. `--strict` asked of an alias that lints at
  # credo's default level runs credo --strict as well: dropped, it passed a gate it was asked to fail.
  defp credo_named(reply, out, run, strict?) do
    alias_strict? = Lint.credo_strict?(run.dir)

    cond do
      not Lint.credo?(run.dir) ->
        reply

      strict? and not alias_strict? ->
        lint = credo(run, ["--strict"])
        %{reply | ok: reply.ok and lint.ok, failures: reply.failures ++ lint.failures}

      not reply.ok and out =~ "mix credo explain" ->
        %{
          reply
          | failures: reply.failures ++ credo(run, if(alias_strict?, do: ["--strict"], else: [])).failures
        }

      true ->
        reply
    end
  end

  defp unparsed_named(reply, out, run) do
    case if(Lint.credo?(run.dir), do: Lint.unparsed(out), else: []) do
      [] -> reply
      unparsed -> %{reply | ok: false, failures: Enum.uniq(reply.failures ++ unparsed)}
    end
  end

  defp credo(run, args) do
    # as strict as the project gates, asked or not: a clean answer its gate would not give is none
    {strict, args} = {"--strict" in args or Lint.credo_strict?(run.dir), args -- ["--strict"]}
    {changed, files} = {"--changed" in args, args -- ["--changed"]}
    # the report is read as JSON: a caller's `--format oneline` came after it, won, and nothing parsed
    files = drop_format(files)

    {out, status, fetched} =
      MixRunner.mix_fetching(
        run,
        ["credo", "--format", "json"] ++ if(strict, do: ["--strict"], else: []) ++ files,
        slot: true
      )

    case Lint.credo_issues(out) do
      {:ok, issues} ->
        unparsed = Lint.unparsed(out)

        {issues, unparsed} =
          if changed,
            do: {Lint.only_changed(issues, run.dir), Lint.only_changed_files(unparsed, run.dir)},
            else: {issues, unparsed}

        issues = issues ++ unparsed ++ if(changed, do: FlakeLint.changed(run.dir), else: [])
        %{ok: issues == [], failures: issues, fetched: fetched}

      :error ->
        %{
          ok: false,
          exit: status,
          failures: [%{kind: "error", message: "credo gave no report"}],
          tail: Output.tail(out),
          fetched: fetched
        }
    end
  end

  # mix's task trace out of the output, and the alias step it started and never finished with what
  # that step printed: `{output, nil | {task, printed}}`
  defp untrace(out) do
    lines = String.split(out, "\n")
    trace = ~r/^(->|<-) (?:Running|Ran) mix (\S.*?)(?: \(inside [\w.]+\)| in \d+ms)?$/

    {open, _depth} =
      lines
      |> Enum.with_index()
      |> Enum.reduce({[], 0}, fn {line, i}, {open, depth} ->
        case Regex.run(trace, line) do
          [_, "->", task] -> {[{task, i, depth} | open], depth + 1}
          [_, "<-", _task] -> {tl(open), depth - 1}
          nil -> {open, depth}
        end
      end)

    untraced = &(&1 |> Enum.reject(fn line -> Regex.match?(trace, line) end) |> Enum.join("\n"))

    # an alias's steps run at depth 0, the tasks they run under them
    step =
      case Enum.find(open, fn {_task, _i, depth} -> depth == 0 end) do
        {task, i, _depth} -> {task, untraced.(Enum.drop(lines, i + 1))}
        nil -> nil
      end

    {untraced.(lines), step}
  end

  # A host with no `precommit` alias: the steps `run check` stands for, each its own mix, so `test`
  # picks its own env. The first that fails is the answer. Credo too, when the project has it: at
  # its default level, `--strict` when the caller asks.
  # `test` through `tested/3`, as `run test` is: its failures the formatter's, not the prose's.
  defp check_steps(%{dir: dir} = run, args) do
    steps = [["format", "--check-formatted"], ["compile", "--warnings-as-errors"]]

    reply =
      steps
      |> Enum.reduce_while({"", 0, []}, fn step, {_out, _status, fetched} ->
        {out, status, more} = MixRunner.mix_fetching(run, step, slot: true)
        next = {out, status, fetched ++ more}
        if status == 0, do: {:cont, next}, else: {:halt, next}
      end)
      |> case do
        {_out, 0, fetched} ->
          Map.update!(MixRunner.tested(run, [], run.log <> ".exunit"), :fetched, &(fetched ++ &1))

        {out, status, fetched} ->
          out |> Output.parse_check(status, fetched, dir) |> Output.explain_red(out)
      end

    lint =
      if Lint.credo?(dir),
        do: credo(run, Enum.filter(args, &(&1 == "--strict"))),
        else: %{ok: true, failures: []}

    %{reply | ok: reply.ok and lint.ok, failures: reply.failures ++ lint.failures}
    |> Map.put(
      :ran,
      "format --check-formatted, compile --warnings-as-errors, test#{if Lint.credo?(dir), do: ", credo"} (no precommit alias)"
    )
  end

  defp drop_format(["--format", _ | rest]), do: drop_format(rest)
  defp drop_format(["--format=" <> _ | rest]), do: drop_format(rest)
  defp drop_format([arg | rest]), do: [arg | drop_format(rest)]
  defp drop_format([]), do: []

  # `--stale` is the tests a change touches since the last `--stale` run, and nothing ran one: cold,
  # it was every test (1,084 here). A green full run warms it, running nothing (every test excluded),
  # so the next `--stale` (`then test` where no test file mirrors the change) is the change's tests
  defp warm_stale(run), do: MixRunner.mix(run, ["test", "--stale", "--exclude", "test"], [])

  # the whole suite: no file named, nor a selection of its own
  defp full?(args),
    do:
      Enum.all?(args, &String.starts_with?(&1, "-")) and
        not Enum.any?(args, &(&1 in ["--stale", "--failed", "--only"]))

  # Every mix a verb runs, its whole output kept in one log, the last #{@keep} per project: every
  # reply, green or red, names it, so what the failures leave out is a grep away, not a second run (a host's cap.sh
  # rule: run once, read the log; 40% of the operator's test runs were run again to see more)
  @doc false
  @spec log_path(String.t(), [String.t()]) :: String.t()
  def log_path(dir, words) do
    dir = Path.expand(dir)
    # the slug is cut short, and two projects under one long path shared it, each's rotation
    # deleting the other's logs
    hash = :md5 |> :crypto.hash(dir) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    logs = Path.join(Menard.log_dir(), slug(dir) <> "-" <> hash)
    File.mkdir_p!(logs)
    # room for this run's: all but one of the last @keep stay
    logs |> File.ls!() |> Enum.sort(:desc) |> Enum.drop(@keep - 1) |> Enum.each(&File.rm(Path.join(logs, &1)))
    stamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%dT%H%M%S%f")
    Path.join(logs, "#{stamp}-#{slug(Enum.join(words, " "))}.log")
  end

  defp slug(text),
    do: text |> String.replace(~r/[^A-Za-z0-9]+/, "-") |> String.trim("-") |> String.slice(0, 60)

  # The first few failures whole; past them, where and what, the message's first line, and its code,
  # left and right cut to @line characters: the log has all
  defp brief(failures) do
    {whole, rest} = Enum.split(failures, 3)

    Enum.map(whole, &cut/1) ++
      Enum.map(rest, fn f ->
        f
        |> Map.take([:kind, :name, :at, :message, :code, :left, :right])
        |> Map.update(:message, nil, &(&1 |> String.split("\n", parts: 2) |> hd()))
        |> Map.new(fn
          {key, text} when key in [:code, :left, :right] and is_binary(text) -> {key, cut_to(text, @line)}
          pair -> pair
        end)
        |> Map.reject(fn {_k, v} -> v == nil end)
      end)
  end

  # `at` stays for the eye; a reader that wants the place as data takes `file` and `line`
  defp located(%{at: at} = failure) when is_binary(at) do
    case Regex.run(~r/^(.+):(\d+)$/, at) do
      [_, file, line] -> Map.merge(failure, %{file: file, line: String.to_integer(line)})
      nil -> failure
    end
  end

  defp located(failure), do: failure

  defp cut_to(text, max) do
    if String.length(text) > max,
      do: String.slice(text, 0, max) <> "\n… #{String.length(text) - max} more characters, in the log",
      else: text
  end

  # an inspected value of pages (the map a KeyError missed in) is its start: the log has it whole
  defp cut(failure) do
    Map.new(failure, fn
      {key, text} when key in [:message, :left, :right] and is_binary(text) ->
        {key, cut_to(text, @page)}

      pair ->
        pair
    end)
  end

  # A deadline spent in the job-slot queue is the machine's load, not a hung command
  defp queued_said(%{queued: true, failures: failures} = reply) when is_list(failures) do
    said =
      Enum.map(failures, fn
        %{kind: "timeout", message: message} = failure ->
          [secs] = Regex.run(~r/in (\d+)s/, message, capture: :all_but_first) || ["?"]

          %{failure | message: "still waiting for a job slot at the #{secs}s deadline; it never started"}

        failure ->
          failure
      end)

    %{reply | failures: said}
  end

  defp queued_said(reply), do: reply

  defp run(run, verb, args) do
    %{dir: dir} = run

    reply =
      cond do
        verb in ["e2e", "build", "smoke"] ->
          Tasks.own(run, verb, args)

        verb == "test" and Flaky.flaky?(args) ->
          Lock.one_at_a_time(run, fn -> Flaky.run(run, args) end)

        verb in @tasks and not File.regular?(Path.join(dir, "mix.exs")) ->
          Tasks.task(run, verb, args)

        verb == "judge" ->
          Lock.one_at_a_time(run, fn -> Judge.judge(run, args) end)

        verb in ["check", "test"] ->
          Lock.one_at_a_time(run, fn -> verb(run, verb, args) end)

        true ->
          verb(run, verb, args)
      end

    reply
  end

  defp small_said(reply, %{slot: true}, _started), do: reply
  defp small_said(reply, _run, started), do: slow_said(reply, System.monotonic_time(:second) - started)

  defp kept(true, {dir, verb, args}, fun), do: Last.guard(dir, verb, args, fun)
  defp kept(_last, _call, fun), do: fun.()

  # a run is stopped when it stalls, not for taking long: 10 minutes with no unit finished and no
  # test counted (`MENARD_STALL_S` shortens it for a test's stub)
  defp stall_s(opts) do
    opts[:stall_s] || String.to_integer(System.get_env("MENARD_STALL_S") || "600")
  end

  defp progress(verb, args, opts) do
    cond do
      verb in @reporting or (verb == "test" and Flaky.flaky?(args)) ->
        Progress.start(Keyword.put(opts, :fail_fast, "--fail-fast" in args))

      verb == "compile" ->
        Progress.start(Keyword.put(opts, :phases, true))

      verb == "test" ->
        Progress.start(Keyword.put(opts, :always_test, true))

      verb in @quiet_clocked ->
        Progress.start(Keyword.put(opts, :quiet_verb, verb))

      true ->
        nil
    end
  end

  defp stopped_for(reply, nil, _args), do: reply

  defp stopped_for(reply, %{verb: verb, quiet_s: quiet, heard: heard}, _args) do
    last = if heard, do: "; its last line: #{heard}", else: "; it printed nothing"
    message = "stalled: `#{verb}` printed no output for #{quiet}s#{last}"

    reply
    |> Map.put(:ok, false)
    |> Map.update(:failures, [], &(&1 ++ [%{kind: "timeout", message: message}]))
  end

  defp stopped_for(reply, %{quiet_s: quiet, unit: unit, tests: tests}, _args) do
    in_flight = for %{kind: "timeout", name: name} <- reply[:failures] || [], do: name

    where =
      cond do
        in_flight != [] -> "; in test #{Enum.join(in_flight, ", ")}"
        reply[:order] not in [nil, []] -> "; the last test to finish was #{List.last(reply.order)}"
        true -> ""
      end

    message =
      "stalled: no unit finished and no test counted for #{quiet}s; stopped in " <>
        "#{unit || "its first unit"} after #{tests} tests#{where}"

    reply
    |> Map.put(:ok, false)
    |> Map.update(:failures, [], &(&1 ++ [%{kind: "timeout", message: message}]))
  end

  # what to do after a run was stopped: the files it never reached, and fewer files next time
  # a quiet verb has no files to run fewer of
  defp advised(reply, %{verb: _}, _args), do: reply
  defp advised(reply, _stalled, args), do: advised(reply, args)

  defp advised(%{failures: failures} = reply, args) when is_list(failures) do
    if Enum.any?(failures, &(&1[:kind] == "timeout" and not Map.has_key?(&1, :name))) do
      files = for arg <- args, arg =~ ~r/\.exs?(:\d+)*$/, do: Regex.replace(~r/(:\d+)+$/, arg, "")
      reached = for at <- reply[:order] || [], do: at |> String.split(":") |> hd()
      missed = if reply[:order] == nil, do: [], else: Enum.uniq(files) -- reached
      not_reached = if missed == [], do: "", else: " Not reached: #{Enum.join(missed, ", ")}."
      advice = not_reached <> " Run fewer files; the gate runs the whole suite."

      %{
        reply
        | failures:
            Enum.map(failures, fn
              %{kind: "timeout"} = f when not is_map_key(f, :name) ->
                %{f | message: String.trim_trailing(f.message, ".") <> "." <> advice}

              f ->
                f
            end)
      }
    else
      reply
    end
  end

  defp advised(reply, _args), do: reply

  # A Zig repo's credo: zlint over the named files, or the whole project, as credo's one shape.
  defp zlint(run, args) do
    {changed, files} = {"--changed" in args, args -- ["--changed", "--strict"]}

    case System.find_executable("zlint") do
      nil ->
        %{
          ok: false,
          failures: [%{kind: "error", message: "zlint is not installed: this repo has a zlint.json"}]
        }

      exe ->
        # zlint's own errors go in the reply's tail, not menard's stderr; JSON lines are read alone
        {out, status} =
          System.cmd(exe, ["--format", "json", "--no-summary" | drop_format(files)],
            cd: run.dir,
            stderr_to_stdout: true
          )

        zlint_reply(Lint.zlint_issues(out), status, out, run.dir, changed)
    end
  end

  defp zlint_reply([], status, out, _dir, _changed) when status != 0 do
    %{
      ok: false,
      exit: status,
      failures: [%{kind: "error", message: "zlint failed"}],
      tail: Output.tail(out)
    }
  end

  defp zlint_reply(issues, _status, _out, dir, changed) do
    issues = if changed, do: Lint.only_changed(issues, dir), else: issues
    %{ok: issues == [], failures: issues}
  end
end
