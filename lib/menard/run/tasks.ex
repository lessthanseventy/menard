defmodule Menard.Run.Tasks do
  @moduledoc """
  The verbs of a repo with no mix.exs: its mise task, zig's own build, and the e2e task.
  """

  alias Menard.Run.Output
  alias Menard.Run.Progress
  alias Menard.Run.Zig

  # A repo with no mix.exs, whose gate is its own: nothing to parse, so what it printed is the answer
  @doc "Runs `verb` as the repo's mise task or zig build, as `run`'s context says."
  @spec task(map(), String.t(), [String.t()]) :: map()
  def task(%{dir: dir} = run, "compile", args) do
    if zig?(dir), do: Zig.compile(run, args), else: task_of(run, "compile", args)
  end

  # `zig build test` takes steps and flags, no files: handed one, it would fail as `no such step`
  # after a whole build, so a file's tests run as `zig test FILE`.
  def task(%{dir: dir} = run, "test", args) do
    if zig?(dir), do: zig_test(run, args), else: task_of(run, "test", args)
  end

  def task(run, verb, args), do: task_of(run, verb, args)

  @doc """
  `e2e` (the repo's e2e task) or `build` (its `build` mise task, else `zig build`: the real
  binary, which `compile` only checks), in a mix project or not.
  """
  @spec own(map(), String.t(), [String.t()]) :: map()
  def own(run, "e2e", args), do: e2e(run, args)
  def own(run, "build", args), do: task_of(run, "build", args)
  def own(run, "smoke", args), do: task_of(run, "smoke", args)

  # The repo's own `e2e` mise task, in a mix project or not. Its report is `FAIL  name` then the
  # screen, each line prefixed `      | `.
  # `--only REGEX` is the task's E2E_ONLY, and only that: the server's own environment is not the caller's.
  @doc "Runs the repo's `e2e` mise task; `--only REGEX` in `args` is its E2E_ONLY."
  @spec e2e(map(), [String.t()]) :: map()
  def e2e(run, args) do
    {only, args} = only(List.delete(args, "--fail-fast"), nil, [])
    reply = task_of(run, "e2e", args, [{"E2E_ONLY", only}])
    out = if File.exists?(run.log), do: File.read!(run.log), else: ""
    failures = Output.e2e_failures(out)
    if failures == [], do: reply, else: %{reply | failures: failures}
  end

  defp only(["--only", regex | rest], _only, acc), do: only(rest, regex, acc)
  defp only(["--only=" <> regex | rest], _only, acc), do: only(rest, regex, acc)
  defp only([arg | rest], only, acc), do: only(rest, only, [arg | acc])
  defp only([], only, acc), do: {only, Enum.reverse(acc)}

  defp pooled?(run, verb),
    do: Map.get(run, :slot, true) and verb in ["check", "test", "compile", "build", "e2e"]

  defp task_of(%{dir: dir} = run, verb, args, env \\ []) do
    none = no_task(dir, verb)

    with mise when is_binary(mise) <- System.find_executable("mise"),
         {_info, 0} <- System.cmd(mise, ["tasks", "info", verb, "--json"], cd: dir, stderr_to_stdout: true) do
      left = if at = run.deadline, do: max(at - System.monotonic_time(:millisecond), 1_000)

      cmd = fn ->
        Menard.host_cmd(dir, [mise, "run", verb | args],
          timeout: left,
          label: "mise run #{verb}",
          env: env,
          slot: pooled?(run, verb),
          load: Map.get(run, :load, 0),
          slot_env: Map.get(run, :slot_env, []),
          watch: Progress.watcher(run)
        )
      end

      {{out, status}, stuck} = if zig?(dir), do: Zig.watched(dir, cmd, run[:stuck_ms]), else: {cmd.(), []}

      File.write!(run.log, "$ mise run #{Enum.join([verb | args], " ")}\n#{out}\n", [:append])
      out = String.replace(out, ~r/\e\[[0-9;]*m/, "")

      reply = %{
        ok: status == 0 and stuck == [],
        exit: status,
        failures: stuck,
        ran: "mise run #{verb}",
        tail: Output.tail(out)
      }

      # a task of its own that runs zig: its failures read as `zig build`'s are
      reply =
        if zig?(dir) do
          parsed = Zig.parse(out, status, dir)

          reply
          |> Map.merge(Map.take(parsed, [:tests, :failed]))
          |> Map.put(:failures, stuck ++ parsed.failures)
        else
          reply
        end

      listed(reply, out)
    else
      nil ->
        if zig_verb?(dir, verb), do: Zig.result(run, verb, args), else: %{ok: false, failures: [], tail: none}

      {out, _status} ->
        cond do
          zig_verb?(dir, verb) -> Zig.result(run, verb, args)
          out =~ "Task not found" -> %{ok: false, failures: [], tail: none}
          true -> %{ok: false, failures: [], tail: Output.tail(out)}
        end
    end
  end

  # a red task lists the e2e steps it printed (mise prefixes them when the task runs inside another),
  # else names the task mise says failed, else (no such line: a stopped run) what `explain_red` reads:
  # never ok:false with nothing in `failures`
  defp listed(%{ok: false, failures: failures} = reply, out) do
    failures = failures ++ Output.e2e_failures(out)

    Output.explain_red(
      %{reply | failures: if(failures == [], do: Output.task_failed(out), else: failures)},
      out
    )
  end

  defp listed(reply, _out), do: reply

  defp no_task(dir, verb) do
    if verb == "e2e" or File.regular?(Path.join(dir, "mix.exs")),
      do: "no mise task #{verb} in #{dir}",
      else: "no mix.exs in #{dir}, and no mise task #{verb} to run instead"
  end

  # zig's own build has no e2e step to fall back to
  defp zig_verb?(dir, verb), do: zig?(dir) and verb != "e2e"

  defp zig?(dir), do: File.regular?(Path.join(dir, "build.zig"))

  defp zig_test(run, args) do
    case Enum.split_with(args, &(&1 =~ ~r/\.zig(:\d+)?$/)) do
      {[_ | _] = files, rest} ->
        Zig.test_files(run, files, rest)

      {[], _} ->
        if "--test-filter" in args, do: Zig.test_filtered(run, args), else: task_of(run, "test", args)
    end
  end
end
