defmodule Menard.Verbs.Run do
  @moduledoc """
  The `run` verbs (`Menard.Verbs`): `check`, `test`, `format`, `compile`, `credo`, with `args` for
  the mix task behind them, in the project at `dir` (default: the root, else the caller's
  directory), under `timeout` ms when a door gives one. The reply is `Menard.Run.lean/1`'s: `ok`
  false is an answer, never a refusal.
  """

  alias Menard.Run.Again
  alias Menard.Run.Committed
  alias Menard.Run.Last
  alias Menard.Run.Progress
  alias Menard.Run.Queue

  import Menard.Verbs

  @verbs ~w(check test format compile build credo e2e smoke judge)
  @no_run "no run of this checkout is running"

  @doc "The noun, as both doors are made from it (`Menard.Verbs.Noun`)."
  @spec noun() :: Menard.Verbs.Noun.t()
  def noun do
    %{
      name: "run",
      usage:
        "mix menard.run [--in DIR] [--committed] (check [--strict]|test [FILE[:LINE]] [MIX TEST FLAGS]|format [FILES]|compile|build|credo [FILES] [--strict] [--changed]|e2e [--only REGEX]|again [--wider]|last [--wait]|cancel [RUN])",
      doc: """
      In a directory with no mix.exs, `check`, `test` and `compile` run its mise task of that name
      and answer with its tail; with a build.zig and no such task, `zig build` (`test`, and for `check`
      `install test`), its compile errors and failed tests as `failures`. In a Zig project, `test`
      with `--test-filter NAME` and no file runs `zig build test -Dtest-filter=NAME` where build.zig
      declares a `test-filter` option. In a mix project, run a verb and get ONE structured answer: `check` (the
      project formatted first, `formatted` naming what changed, then its `mix precommit`: format,
      warnings-as-errors, tests), `test` (args: files, file:line,
      and any `mix test` flag), `format` (args: files), `compile`, `credo` (args: files, `--strict`,
      `--changed` for the lines changed since the last commit, or since main on a clean tree). `dir` defaults to the root; a `test`
      given no `dir` runs in the project above its files (a `demo/` with its own mix.exs).

      `build` makes the repo's real binary, where `compile` only checks: its `build` mise task, else
      `zig build` in a Zig project, with `check`'s process-group handling and the same compile errors as `failures`.

      `e2e` runs the repo's own `e2e` mise task alone (a mix project or not), with `run check`'s
      process-group handling: a failing step is a `failures` entry `{kind: "e2e", name, screen}` from
      the task's `FAIL  name` lines and the `      | ` screen under each. With no `e2e` task it
      refuses at once and says so. `--only REGEX` (in `args`) sets `E2E_ONLY` for the task, to run
      only its matching steps; no other variable of the caller's reaches it. `--fail-fast` ends the
      run at its first failing step, with its process group killed; without it the run carries on.

      In a babylon ticket's worktree, `check` and `e2e` answer at once `{queued, run, log, result,
      notify}` and run on detached: babylon types their result into your pane, so end your turn.
      When babylon already has a green run of the same verb and args at this commit it answers
      `{ok: true, queued: false, green: "already green on SHA"}` and runs nothing.
      A long run says each unit as it finishes (an e2e step, a mix task of `check`) as a line
      `{progress, unit, result, done, elapsed_s}` in its log, and the first failure of a
      queued run reaches babylon at once, as the failing step's name (its screen is in the run's
      result); `--fail-fast` (e2e) ends the run at the first failure. While `check`'s test stage
      runs, a line `{progress, unit: "test", result: "running", tests, failed, elapsed_s}` says every
      10 seconds how many tests have run so far (failed ones included) and how many of them failed,
      counted from ExUnit's own output. No `of` total is given: no runner says one up front.
      `run cancel [RUN]` ends the queued runs of this checkout that are still running (only RUN, by its
      number, when given): their processes are killed, each is closed at babylon with a result
      `{ok: false, cancelled: true}`, which it types into the session's pane, and the reply's `cancelled`
      names them. A newer run of the same verb and args replaces an older one the same way, and its
      reply's `said` names what it cancelled. A run of babylon's gate is not touched.
      `run status` alone lists this checkout's runs that left a status, newest first, as `runs`, each
      as below plus its `what` and `log`; an ID that is no run says `no run ID` and lists them.
      `run status ID` answers what run ID has done so far: `state` (`running`, `done`, or `dead`: its
      process is gone and it never said it ended), `done`, `failed`, `last`, `elapsed_s`, `quiet_s`
      since a unit last finished, `running_unit` (the open mix task) with `running_for_s`, and the
      `tests` and `tests_failed` so far.
      No run is killed for taking long. Every run, by MCP or from the shell, in a ticket's worktree
      or outside one, answers as it ends, or, still running after 100 seconds (the shell tool gives
      up at 120), `{queued, run, log, result, notify}` and goes on detached; `result` is the file the
      answer lands in, `log` what it has said so far. In a ticket's worktree babylon types the result
      into your pane, so end your turn; elsewhere, or when `notify` says nothing will tell you (babylon
      could not register it), wait with `run last --wait` or read `result`. A detached run is
      stopped only when it stalls: no unit finished and no test counted for 10 minutes (a wait for a
      job slot is not quiet; for `build`, `credo`, `smoke` and `judge`, which have no units, it is 10
      minutes with no output). The failure `{kind: "timeout"}` names the unit and the test it was
      in, the test files it never reached, and says to run fewer files. `wait: true` (`--wait`) keeps
      the run here and answers when done, within the tool's own limit. From the shell only an
      agent's session (`CLAUDECODE` or `CLAUDE_CODE_SESSION_ID` set, `MENARD_NO_HANDOFF` unset) is
      handed over: a script, such as a gate or a release, waits for the end and its exit code.

      In a babylon ticket's worktree a `test` of the whole suite (no files, or directories holding
      more than half the test files) is refused: the gate runs the whole suite; name the files you
      changed.

      `last` answers this checkout's last run again, from what menard kept, so a session that did not
      start it (a handoff, a new shell) never reruns it to learn what it said: its own reply, plus `of`
      (the command), when the tree (HEAD, the diff and the untracked files) is unchanged; `{running,
      of}` while it goes on, and with `--wait` it waits for the end; `stale` (an error naming the
      command) when the tree changed since or the run's process died; an error when none was run.

      `again` reruns only what this checkout's last `test`, `check` and `e2e` runs left failing, the
      same in every repo: the failing ExUnit tests (by `file:line`), Zig tests (`--test-filter`) and
      e2e sections (`--only`). `--wider` goes one ring out: the failing tests' whole files, and the
      repo's `smoke` mise task where it has one. Nothing failed last time: it says so and runs
      nothing. A pass forgets its failure; each rerun is the same run as a hand-made one, so a still
      running run of the same target is replaced as for any run.

      While you work, `test` with the test files of what you changed: seconds, and their failures
      alone; after a fix, `again`, never the whole suite. In a babylon ticket's worktree that is all:
      `check` and a whole `e2e` are babylon's gate, run once by `submit_ticket`. Outside one, `check`
      once, when the change is done.

      A `test` of FILE:LINE names what the line ran in `ran`: ExUnit takes the closest test at or
      before it. Every verb answers `failures` in one shape: `{kind, message, at}` — `kind` is `test`, `error`,
      `warning`, `format`, `credo`, `compile`, `build`, `e2e`, `excluded`, `lock`, `step` or `timeout`, `message` says why, `at` is `file:line`, and where it has a
      line, `file` and `line` say it as data. A test failure adds `name`,
      `module`, `source` (the test as written) and, for an assertion, `code`, `left`, `right`; past
      the third, a failure is `{kind, name, at, file, line, message}` and the `log` has the rest. A failed test
      runs once more: one that passes is in `flaky`, not `failures`. A run whose tests were all
      excluded by the project's tags is not ok, and says which to `--include`.

      `judge` (args: `--runs N`, default 10) takes the failed tests of the last red `test` or `check`
      in this checkout and runs each alone N times, the red run's seed first: `judged` answers per
      test `broken`, `flaky` or `unreproduced` (docs/judge.md has the shape). It costs seconds, not a
      suite: only the failed tests run. A mix project only.

      `test --flaky FILES` (or `--flaky --changed`: the test files this branch changed against main)
      runs each ExUnit test file 20 times (`--runs N`), every run with its own seed and so its own
      order, alone or beside the suite's neighbours, a quarter of them under load. `steady` counts the
      tests that passed every run; `results` has each one that missed any, with its `runs` and
      `passes`, and it is a `flaky` failure with the `seed`, order and load of its first miss and
      its message. A `.zig` file repeats through `zig build test`, each run with a cache of its own.
      A `.zsh` file stands for the repo's `e2e` task (`--only REGEX` narrows it), repeated alone, the
      same quarter under load; it takes no seed, the reply's `note` says so, and it names no passing
      step, so has no `steady`. A shell file is refused by name. It queues, as `check` does.

      Every reply's `v` is the version of this shape; its `dir` is where it ran, from the
      repository's root (`.` is the root). `outer: "."` says that was a project nested in a repository whose root is a mix project too: not its gate.

      `committed: true` (`--committed`) runs `check`, `test` or `compile` on the last commit, in a
      worktree menard keeps: the files can be edited while it runs. The reply's `committed` is the
      commit, `uncommitted` how many changed paths it did not see.
      """,
      deadline: 600_000,
      fields: [
        {:verb, :enum,
         [
           values: [
             "check",
             "test",
             "format",
             "compile",
             "build",
             "credo",
             "e2e",
             "smoke",
             "again",
             "status",
             "last",
             "judge",
             "cancel"
           ],
           required: true
         ]},
        {:args, {:list, :string}, []},
        {:dir, :string, []},
        {:committed, :boolean, []},
        {:wait, :boolean, []}
      ]
    }
  end

  @doc """
  `run` for a caller that gives up on a long call: past the hand-over time it is answered `queued`
  and the run goes on detached.
  """
  @spec detached(Path.t(), (-> Menard.Verbs.result())) :: Menard.Verbs.result()
  def detached(dir, fun), do: Queue.within(dir, fun)

  @doc "The seconds a call may run before it is handed over."
  @spec hand_over_s() :: pos_integer()
  def hand_over_s, do: div(Queue.early(), 1000)

  @spec run(Menard.Verbs.params()) :: Menard.Verbs.result()
  def run(%{verb: "status"} = p) do
    with {:ok, dir} <- resolve(p[:dir] || ".", p), do: status(p[:args] || [], dir)
  end

  def run(%{verb: "last"} = p) do
    with {:ok, dir} <- resolve(p[:dir] || ".", p),
         do: {:ok, Last.answer(dir, if(p[:wait] == true, do: p[:timeout] || 100_000, else: 0))}
  end

  def run(%{verb: "cancel"} = p) do
    with {:ok, dir} <- resolve(p[:dir] || ".", p),
         {:ok, run} <- cancel_target(p[:args] || []) do
      case Queue.cancel(dir, run, queue_opts(p)) do
        [] ->
          {:ok, %{ok: false, v: 1, failures: [%{kind: "error", message: @no_run}]}}

        runs ->
          {:ok, %{ok: true, v: 1, cancelled: Enum.map(runs, &%{run: &1.run, what: &1.what})}}
      end
    end
  end

  def run(%{verb: "again"} = p) do
    with {:ok, dir} <- resolve(p[:dir] || ".", p),
         do: again(p, Again.plan(dir, "--wider" in (p[:args] || [])))
  end

  def run(%{verb: verb} = p) when verb in @verbs do
    with {:ok, base} <- resolve(p[:dir] || ".", p),
         {:ok, dir, args} <- project(verb, p[:dir], base, p[:args] || []),
         :ok <- takes(verb, dir, args),
         :ok <- partial_suite(verb, dir, args, p[:committed], queue_opts(p)),
         {:ok, dir, said} <- at(dir, verb, p[:committed]) do
      opts = if ms = p[:timeout], do: [last: true, timeout: ms], else: [last: true]
      opts = if s = p[:stall_s], do: [stall_s: s] ++ opts, else: opts
      qopts = queue_opts(p)
      opts = if id = p[:run_id], do: [run_id: id, ticket: Queue.ticket(dir, qopts)] ++ opts, else: opts
      timer = if p[:wait], do: nil, else: Queue.timer(dir, [what: Enum.join([verb | args], " ")] ++ qopts)

      result = result(p, {dir, verb, args, opts}, timer)

      reply = result |> Menard.Run.lean() |> Map.merge(said) |> Map.merge(where(dir))
      Queue.settle(timer, reply, qopts)
      {:ok, reply}
    end
  end

  def run(%{verb: verb}), do: {:error, "run has no verb #{inspect(verb)}: one of #{Enum.join(@verbs, ", ")}"}

  def run(_params), do: {:error, "run needs verb: one of #{Enum.join(@verbs, ", ")}"}

  # a mix project's check would drop them: its tests run inside `mix precommit`, which takes no
  # arguments. Elsewhere `check` is `mise run check` or `zig build`, and its args are passed on.
  defp takes("check", dir, args) do
    case {File.regular?(Path.join(dir, "mix.exs")), args -- ["--strict"]} do
      {true, [_ | _] = extra} ->
        {:error,
         "run check takes only --strict, not #{Enum.join(extra, " ")}: `run test #{Enum.join(extra, " ")}` runs the suite with them"}

      _ ->
        :ok
    end
  end

  defp takes(_verb, _dir, _args), do: :ok

  defp status([], dir), do: {:ok, %{ok: true, v: 1, runs: Progress.list(dir)}}

  defp status([id], dir) do
    status = with {n, ""} <- Integer.parse(id), do: Progress.status(n)
    {:ok, status_of(status, id, dir)}
  end

  defp status(_args, _dir), do: {:error, "run status takes at most a run's id: `run status [ID]`"}

  defp status_of(%{} = status, _id, _dir), do: Map.merge(%{ok: true, v: 1}, status)

  defp status_of(_none, id, dir),
    do: %{ok: false, v: 1, failures: [%{kind: "error", message: "no run #{id}"}], runs: Progress.list(dir)}

  defp again(_p, []), do: {:ok, Again.nothing()}

  defp again(p, calls) do
    Enum.reduce_while(calls, {:ok, []}, fn {verb, args}, {:ok, replies} ->
      case run(Map.merge(p, %{verb: verb, args: args})) do
        {:ok, reply} -> {:cont, {:ok, [reply | replies]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, replies} -> {:ok, Again.merge(calls, Enum.reverse(replies))}
      error -> error
    end
  end

  defp cancel_target([]), do: {:ok, nil}

  defp cancel_target([id]) do
    case Integer.parse(id) do
      {run, ""} -> {:ok, run}
      _ -> {:error, "run cancel takes a run's number: `run cancel [RUN]`"}
    end
  end

  defp cancel_target(_args), do: {:error, "run cancel takes a run's number: `run cancel [RUN]`"}

  defp result(p, {dir, verb, args, opts}, timer) do
    cond do
      # the runner a test gives in the host mix's place, as `then`'s credo takes it
      run = p[:run] -> run.(dir, verb, args)
      queued = queued(p, dir, verb, args) -> queued
      true -> Menard.Run.result(dir, verb, args, opts)
    end
  rescue
    e ->
      # a run handed over is closed at babylon, or it stays open for good
      failure = %{kind: "error", message: Exception.format(:error, e, __STACKTRACE__)}
      Queue.settle(timer, %{ok: false, v: 1, failures: [failure]}, queue_opts(p))
      reraise e, __STACKTRACE__
  end

  # Test files run in the project above them, wherever the caller stands.
  defp project("test", nil, base, args) do
    files =
      for arg <- args,
          path = Path.expand(arg, base),
          File.exists?(bare(path)),
          into: %{},
          do: {arg, path}

    case files |> Map.values() |> Enum.map(&mix_root(bare(&1))) |> Enum.uniq() do
      [project] when is_binary(project) ->
        {:ok, project, Enum.map(args, &if(path = files[&1], do: Path.relative_to(path, project), else: &1))}

      [_, _ | _] ->
        {:error, "run test was given files of two projects: run each project's on its own"}

      _none ->
        {:ok, base, args}
    end
  end

  defp project(_verb, _dir, base, args), do: {:ok, base, args}

  # a long run in a ticket's worktree is handed to babylon and answers at once; `wait` keeps it here
  defp queued(%{wait: true}, _dir, _verb, _args), do: nil
  defp queued(%{committed: true}, _dir, _verb, _args), do: nil

  defp queued(p, dir, verb, args) do
    qopts = queue_opts(p)

    with true <- Queue.long?(verb, args),
         ticket when ticket != nil <- Queue.ticket(dir, qopts),
         {:ok, reply} <- Queue.start(dir, verb, args, ticket, qopts) do
      reply
    else
      _ -> nil
    end
  end

  # in a babylon worktree the whole suite is the gate's: a `test` names the files it changed
  defp partial_suite("test", dir, args, committed, qopts) when committed != true do
    with true <- File.regular?(Path.join(dir, "mix.exs")),
         true <- Queue.worktree_ticket(dir, qopts) != nil,
         false <- Enum.any?(args, &(&1 in ["--failed", "--flaky", "--changed"])) do
      suite_or_missing(dir, args)
    else
      _ -> :ok
    end
  end

  defp partial_suite(_verb, _dir, _args, _committed, _qopts), do: :ok

  # what Queue reads from the VM's environment, as a caller (a test) gives it: `path`, `pane`,
  # `handoff`, `handoff_after`
  defp queue_opts(p),
    do:
      for(key <- [:path, :pane, :handoff, :handoff_after, :pulse_dir], is_map_key(p, key), do: {key, p[key]})

  # a test file that is not there is said by name, not taken for "no files"
  defp suite_or_missing(dir, args) do
    missing =
      for arg <- args, arg =~ ~r/\.exs?(:\d+)*$/, not File.exists?(Path.expand(bare(arg), dir)), do: arg

    cond do
      missing != [] ->
        {:error, "no such test file: #{Enum.join(missing, ", ")}"}

      whole_suite?(dir, args) ->
        {:error,
         "the gate runs the whole suite; name the files you changed (a directory holding more than half the test files is the whole suite)"}

      true ->
        :ok
    end
  end

  defp whole_suite?(dir, args) do
    named = for arg <- args, path = Path.expand(bare(arg), dir), File.exists?(path), uniq: true, do: path
    total = dir |> Path.join("test/**/*_test.exs") |> Path.wildcard() |> length()

    named == [] or
      (total > 0 and
         named |> Enum.flat_map(&test_files/1) |> Enum.uniq() |> length() |> Kernel.*(2) |> Kernel.>(total))
  end

  defp test_files(path) do
    if File.dir?(path), do: Path.wildcard(Path.join(path, "**/*_test.exs")), else: [path]
  end

  defp bare(path), do: Regex.replace(~r/(:\d+)+$/, path, "")

  defp mix_root("/"), do: nil

  defp mix_root(path),
    do: if(File.regular?(Path.join(path, "mix.exs")), do: path, else: mix_root(Path.dirname(path)))

  defp at(dir, verb, true) when verb in ~w(check test compile) do
    with {:ok, %{dir: dir, sha: sha, uncommitted: n}} <- Committed.at_head(dir) do
      {:ok, dir, if(n > 0, do: %{committed: sha, uncommitted: n}, else: %{committed: sha})}
    end
  end

  defp at(_dir, verb, true),
    do: {:error, "run #{verb} is of the working tree: --committed is for check, test and compile"}

  defp at(dir, _verb, _committed), do: {:ok, dir, %{}}

  # From the repository's root, so a check of a nested project is not read as the repository's gate.
  defp where(dir) do
    case System.cmd("git", ["-C", dir, "rev-parse", "--show-toplevel", "--show-prefix"],
           stderr_to_stdout: true
         ) do
      {out, 0} -> out |> String.split("\n") |> below()
      _outside -> %{dir: dir}
    end
  end

  defp below([_top, "" | _]), do: %{dir: "."}

  defp below([top, prefix | _]) do
    dir = String.trim_trailing(prefix, "/")
    if File.regular?(Path.join(top, "mix.exs")), do: %{dir: dir, outer: "."}, else: %{dir: dir}
  end
end
