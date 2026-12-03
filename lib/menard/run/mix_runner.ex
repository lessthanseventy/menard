defmodule Menard.Run.MixRunner do
  @moduledoc """
  The mix verbs' runner: the target project's mix and its log, and the tests' reply read from what
  mix printed.
  """

  alias Menard.Run.Output
  alias Menard.Run.Progress

  # A pull that moved mix.lock leaves deps/ behind it, and every run failed on "dependency not
  # available" until someone ran deps.get. mix's own message is the signal: fetch, run once more,
  # and name what came.
  @doc "`mix/3`, with the deps fetched and the run repeated once when mix says they are missing."
  @spec mix_fetching(map(), [String.t()], keyword()) :: {String.t(), integer(), [String.t()]}
  def mix_fetching(run, args, host \\ []) do
    {out, status} = mix(run, args, host)

    if status != 0 and out =~ ~s(run "mix deps.get") do
      {got, _status} = mix(run, ["deps.get"])
      fetched = ~r/\* Getting (\S+)/ |> Regex.scan(got) |> Enum.map(&List.last/1)
      {out, status} = mix(run, args, host)
      {out, status, fetched}
    else
      {out, status, []}
    end
  end

  # the TARGET project's mix, in its own directory and env — never this project's
  # UNSET, not pinned. `mix test` picks :test itself and `mix precommit` picks per task inside the
  # alias; anything forced here overrides both, which is how elixirc_paths(:test) got dropped and
  # every test/support module read as "not loaded" — first under `run test`, then again under
  # `run check`. nil unsets, so menard's own MIX_ENV cannot leak into the target either, which is
  # what the pin was for.
  @doc "Runs the target project's mix with `args`, appends its output to the run's log, and answers it uncoloured with the exit status."
  @spec mix(map(), [String.t()], keyword()) :: {String.t(), integer()}
  def mix(run, args, host \\ []) do
    left = if at = run.deadline, do: max(at - System.monotonic_time(:millisecond), 1_000)
    {env, host} = Keyword.pop(host, :env, [])
    # the session's id or MENARD_ROOT, set, has every MCP call in the run resolve by the session's directory
    env = [{"MIX_ENV", nil}, {"CLAUDE_CODE_SESSION_ID", nil}, {"MENARD_ROOT", nil} | env]
    host = Keyword.put_new(host, :watch, Progress.watcher(run))
    host = Keyword.update(host, :slot, false, &(&1 and Map.get(run, :slot, true)))
    host = Keyword.put(host, :slot_env, Map.get(run, :slot_env, []))
    {out, status} = Menard.host_mix(run.dir, args, [env: env, timeout: left] ++ host)
    File.write!(run.log, "$ mix #{Enum.join(args, " ")}\n#{out}\n", [:append])
    # uncoloured, once, for every parser: `config :elixir, :ansi_enabled, true` colours ExUnit's
    # report even into this pipe, and `mix format --check-formatted` colours its list anyway
    {String.replace(out, ~r/\e\[[0-9;]*m/, ""), status}
  end

  # A red precommit whose output no parser read (a `cmd` step, a task menard knows nothing of): the
  # step that failed and the last lines it printed above its stack trace, as its failure
  @doc "A red `reply` with no failures, named after the precommit step `{task, printed}` that failed."
  @spec step_named(map(), {String.t(), String.t()} | nil) :: map()
  def step_named(%{ok: false, failures: []} = reply, {task, printed}) do
    {said, stack} = printed |> String.split("\n") |> Enum.split_while(&(not String.starts_with?(&1, "** (")))

    lines =
      said
      |> Enum.reject(&(String.trim(&1) == ""))
      |> Enum.take(-10)
      |> Kernel.++(Enum.take(stack, 1))

    %{
      reply
      | failures: [
          %{
            kind: "step",
            at: "mix.exs",
            step: task,
            message: Enum.join(["mix #{task} failed:" | lines], "\n")
          }
        ]
    }
  end

  def step_named(reply, _step), do: reply

  # ExUnit's failures as data, from a formatter required into the host's VM beside its CLI one: read
  # from the prose, a `left:` that did not fit one line came back as its first line. The prose
  # still says what no formatter sees (a test file that does not compile, mix refusing an option).
  @doc "Runs `mix test` with `args` and answers its failures as data, read from the formatter's file `held`."
  @spec tested(map(), [String.t()], String.t(), keyword()) :: map()
  def tested(run, args, held, extra \\ []) do
    formatters = ["--formatter", "Menard.ExUnitFormatter", "--formatter", "ExUnit.CLIFormatter"]

    host =
      [
        require: Application.app_dir(:menard, "priv/ex_unit_formatter.exs"),
        env: [{"MENARD_EXUNIT_OUT", held}],
        slot: true
      ] ++ extra

    {out, status, fetched} = mix_fetching(run, ["test" | formatters ++ args], host)

    held = Output.read_held(held)

    out
    |> Output.parse_test(status, held, run.dir)
    |> Output.with_sources(run.dir)
    |> Map.put(:fetched, fetched)
    |> Map.put(:ran, ran(args, held))
    |> Map.put(:order, order(held))
    |> Map.put(:slowest, slowest(args, held))
    |> Map.put(:slowest_modules, slowest_modules(args, held))
  end

  # the tests in the order they finished, for `run judge`'s order-dependent rerun
  defp order(%{times: times}), do: times |> Enum.reverse() |> Enum.map(& &1.at)
  defp order(_held), do: nil

  # `--slowest-modules N`: the test files that took longest, each its tests' time summed and counted
  defp slowest_modules(args, %{times: times}) do
    with [_, n | _] <- Enum.drop_while(args, &(&1 != "--slowest-modules")),
         {n, ""} <- Integer.parse(n) do
      times
      |> Enum.group_by(&(&1.at |> String.split(":") |> hd()))
      |> Enum.map(fn {file, tests} ->
        %{file: file, ms: tests |> Enum.map(& &1.ms) |> Enum.sum(), tests: length(tests)}
      end)
      |> Enum.sort_by(& &1.ms, :desc)
      |> Enum.take(n)
    else
      _ -> nil
    end
  end

  defp slowest_modules(_args, _held), do: nil

  # A FILE:LINE runs the closest test at or before the line: which one, as a line that has drifted
  # runs another, and a green of counts alone says nothing of it. A describe's line runs them all.
  defp ran(args, %{times: times}) do
    if Enum.any?(args, &(&1 =~ ~r/:\d+$/)) do
      times |> Enum.reverse() |> Enum.take(10) |> Enum.map(&Map.take(&1, [:name, :at]))
    end
  end

  defp ran(_args, _held), do: nil

  # `--slowest N`: mix prints them, and a reply of the counts alone dropped them
  defp slowest(args, %{times: times}) do
    with [_, n | _] <- Enum.drop_while(args, &(&1 != "--slowest")),
         {n, ""} <- Integer.parse(n) do
      times |> Enum.sort_by(& &1.ms, :desc) |> Enum.take(n)
    else
      _ -> nil
    end
  end

  defp slowest(_args, _held), do: nil
end
