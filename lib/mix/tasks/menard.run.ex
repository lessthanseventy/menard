defmodule Mix.Tasks.Menard.Run do
  @shortdoc "A run verb with structured output: mix menard.run (check|test|format|compile) [ARGS]"
  @moduledoc """
  The run-and-update verbs an agent calls instead of a shell chain with greps on the end:

      mix menard.run check                # this app's gate (mix precommit): {ok, exit, failures, tail}
      mix menard.run test [FILE[:LINE]]   # one file / one test, or the suite: {ok, tests, failed, skipped, failures, tail, seed, runs}
      mix menard.run format [FILES]       # format; {ok, changed, failures}
      mix menard.run compile              # compile --warnings-as-errors: {ok, failures, tail}
      mix menard.run build                # the real binary: the build mise task, else zig build: {ok, failures, tail}
      mix menard.run credo [FILES] [--strict] [--changed]
                                          # the project's credo, when it has one: {ok, failures};
                                          # --changed, only lines changed since the last commit (clean tree: since main)
      mix menard.run e2e [--only REGEX]   # the repo's own e2e mise task: {ok, failures: [{kind: "e2e", name, screen}], tail};
                                          # --only sets E2E_ONLY, to run the matching steps alone
      mix menard.run status [ID]          # what run ID (a queued run, `--run-id ID`) has done so far, from its progress lines;
                                          # no ID (or one that is no run): this checkout's runs, newest first
      mix menard.run last [--wait]        # this checkout's last run again, from what menard kept: its reply while the tree is unchanged,
                                          # `running` (--wait waits, to --deadline MS), or `stale` once the tree changed
      mix menard.run cancel [RUN]         # ends this checkout's running queued run (RUN: that one only), its processes killed: {ok, cancelled}
      mix menard.run check --committed   # check, test or compile on the last commit, in a worktree
                                          # menard keeps: the files can be edited while it runs

  In a babylon ticket's worktree `check` and `e2e` answer at once `{queued, run, log, result, notify}`
  and run on detached; `--wait` runs them here and answers when done, `--deadline MS` kills a run
  past it.

  Every verb's `failures` is one shape: `{kind, message, at}`, where `kind` is `test`, `error`,
  `warning`, `format`, `credo`, `compile`, `build`, `e2e`, `excluded`, `lock`, `step` or `timeout`,
  `message` says why, and `at` is `file:line` (a file, for `format`),
  with `file` and `line` beside it where it has a line. A test
  failure adds `name`, `module`, `source` (its body as written) and, for an assertion, `code`,
  `left` and `right`.

  Always prints ONE JSON object on the last line, and exits 1 when `ok` is false, so a caller
  reads one line and gates on the status. Human output above it is the underlying task's.
  """
  use Mix.Task

  alias Menard.Verbs

  import Menard.CLI

  @impl true
  def run([flag | _]) when flag in ["--help", "-h"], do: Menard.CLI.help("run")

  def run(argv) do
    # Only `--in` and `--committed` are menard's; every other flag belongs to the mix task behind the verb
    # (`--repeat-until-failure 50`, `--seed 0`, `--only integration`) and passes through untouched.
    {dir, args} = split_in(argv, ".", [])
    {committed, args} = {"--committed" in args, args -- ["--committed"]}
    {wait, args} = {"--wait" in args, args -- ["--wait"]}
    {timeout, args} = split_deadline(args, nil, [])
    {stall, args} = split_stall(args, nil, [])
    {run_id, args} = split_run_id(args, nil, [])

    case args do
      [verb | rest] when verb in ~w(check test format compile build credo e2e status last cancel) ->
        params = %{verb: verb, args: rest, dir: dir, committed: committed, wait: wait}
        params = if timeout, do: Map.put(params, :timeout, timeout), else: params
        params = if stall, do: Map.put(params, :stall_s, stall), else: params
        finish(Verbs.Run.run(if(run_id, do: Map.put(params, :run_id, run_id), else: params)))

      _ ->
        usage(Verbs.Run.noun().usage)
    end
  end

  defp split_in(["--in", dir | rest], _dir, acc), do: split_in(rest, dir, acc)
  defp split_in(["--in=" <> dir | rest], _dir, acc), do: split_in(rest, dir, acc)
  defp split_in([arg | rest], dir, acc), do: split_in(rest, dir, [arg | acc])
  defp split_in([], dir, acc), do: {dir, Enum.reverse(acc)}

  # `--deadline MS` is menard's too (`mix test` has its own `--timeout`): the run is killed past it
  defp split_deadline(["--deadline", ms | rest], _ms, acc),
    do: split_deadline(rest, String.to_integer(ms), acc)

  defp split_deadline([arg | rest], ms, acc), do: split_deadline(rest, ms, [arg | acc])
  defp split_deadline([], ms, acc), do: {ms, Enum.reverse(acc)}

  # `--stall SECONDS` is menard's too: the quiet that stops a run, in place of a wall-clock limit
  defp split_stall(["--stall", s | rest], _s, acc), do: split_stall(rest, String.to_integer(s), acc)
  defp split_stall([arg | rest], s, acc), do: split_stall(rest, s, [arg | acc])
  defp split_stall([], s, acc), do: {s, Enum.reverse(acc)}

  # `--run-id N` is menard's too: the babylon run this one is, whose progress `run status N` reads
  defp split_run_id(["--run-id", id | rest], _id, acc), do: split_run_id(rest, String.to_integer(id), acc)
  defp split_run_id([arg | rest], id, acc), do: split_run_id(rest, id, [arg | acc])
  defp split_run_id([], id, acc), do: {id, Enum.reverse(acc)}
end
