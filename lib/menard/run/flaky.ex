defmodule Menard.Run.Flaky do
  @moduledoc """
  `run test --flaky`: test files run many times, each run with its own seed (so its own order),
  alone or beside the suite's neighbours, a quarter of them under load; a test that does not pass
  every run is named with the seed, order and load of its first miss, so it can be run again.
  """

  alias Menard.Run.MixRunner
  alias Menard.Run.Output
  alias Menard.Run.Progress

  @runs 20
  @busy 2

  @doc "Whether `args` ask for a flaky hunt."
  @spec flaky?([String.t()]) :: boolean()
  def flaky?(args), do: "--flaky" in args

  @doc "The seed run number `i` (from 0) uses: fixed, so a hunt repeats exactly."
  @spec seed(non_neg_integer()) :: pos_integer()
  def seed(i), do: i * 7919 + 1

  @doc "Runs the test files in `args` (or, with `--changed`, the branch's changed ones) `--runs N` times."
  @spec run(map(), [String.t()]) :: map()
  def run(run, args) do
    with {:ok, runs, files} <- parse(run.dir, args),
         :ok <- supported(files) do
      hunt(run, files, runs)
    else
      {:error, message} -> %{ok: false, exit: 1, failures: [%{kind: "error", message: message}]}
    end
  end

  defp parse(dir, args) do
    {runs, rest} = take_runs(args -- ["--flaky"], @runs, [])
    {changed?, rest} = {"--changed" in rest, rest -- ["--changed"]}

    cond do
      runs == :error ->
        {:error, "--runs takes a number of runs, one or more"}

      changed? and rest == [] ->
        case changed_tests(dir) do
          [] -> {:error, "--changed: no test file changed against main"}
          files -> {:ok, runs, files}
        end

      rest == [] ->
        {:error, "--flaky takes the test files to repeat, or --changed"}

      true ->
        {:ok, runs, rest}
    end
  end

  defp take_runs(["--runs", n | rest], _runs, acc), do: take_runs(rest, count(n), acc)
  defp take_runs(["--runs=" <> n | rest], _runs, acc), do: take_runs(rest, count(n), acc)
  defp take_runs([arg | rest], runs, acc), do: take_runs(rest, runs, [arg | acc])
  defp take_runs([], runs, acc), do: {runs, Enum.reverse(acc)}

  defp count(n) do
    case Integer.parse(n) do
      {n, ""} when n >= 1 -> n
      _ -> :error
    end
  end

  # the branch's changes against main, committed and not, as test files
  defp changed_tests(dir) do
    git = &System.cmd("git", ["-C", dir | &1], stderr_to_stdout: true)

    committed =
      with {base, 0} <- git.(["merge-base", "main", "HEAD"]),
           {diff, 0} <- git.(["diff", "--name-only", "--relative", String.trim(base), "HEAD"]) do
        String.split(diff, "\n", trim: true)
      else
        _ -> []
      end

    pending =
      case Output.changed_tests(dir) do
        :unknown -> []
        set -> MapSet.to_list(set)
      end

    (committed ++ pending)
    |> Enum.uniq()
    |> Enum.filter(&(String.ends_with?(&1, "_test.exs") and File.regular?(Path.join(dir, &1))))
  end

  defp supported(files) do
    case Enum.reject(files, &(&1 |> strip_line() |> String.ends_with?("_test.exs"))) do
      [] ->
        :ok

      [file | _] = other ->
        {:error,
         "cannot repeat #{Enum.join(other, ", ")}: #{language(file)}; --flaky repeats ExUnit test files (_test.exs) only"}
    end
  end

  defp strip_line(file), do: String.replace(file, ~r/(:\d+)+$/, "")

  defp language(file) do
    case file |> strip_line() |> Path.extname() do
      ".zig" -> "zig tests are not repeated yet"
      ".zsh" -> "the zsh e2e is not repeated yet"
      ".sh" -> "shell tests are not repeated yet"
      "" -> "a file with no extension is no language it can repeat"
      ext -> "a #{ext} file is no language it can repeat"
    end
  end

  defp hunt(run, files, runs) do
    files = Enum.map(files, &strip_line/1)
    neighbours = Enum.uniq(files ++ siblings(run.dir, files))

    results =
      Enum.reduce_while(0..(runs - 1), %{}, fn i, acc ->
        plan = %{
          i: i,
          seed: seed(i),
          order: if(rem(i, 2) == 0, do: "alone", else: "with neighbours"),
          load: rem(i, 4) == 0
        }

        reply = once(run, plan, if(plan.order == "alone", do: files, else: neighbours))

        case counted(reply, files, plan, acc) do
          {:ok, acc} ->
            say(run, plan, runs, acc)
            {:cont, acc}

          :unrun ->
            {:halt, {:unrun, reply}}
        end
      end)

    case results do
      {:unrun, reply} -> reply
      results -> answer(results, runs)
    end
  end

  # the suite's other test files in the directories of the named ones
  defp siblings(dir, files) do
    for file <- files,
        sibling <- Path.wildcard(Path.join([dir, Path.dirname(file), "*_test.exs"])),
        do: Path.relative_to(sibling, dir)
  end

  defp once(run, plan, files) do
    held = "#{run.log}.flaky#{plan.i}.exunit"
    args = ["--seed", Integer.to_string(plan.seed), "--slowest", "1000000" | files]
    loaded(plan.load, fn -> MixRunner.tested(run, args, held) end)
  end

  # a red run that ran no test (a file that does not compile) is that, not a flake
  defp counted(%{slowest: nil}, _files, _plan, _acc), do: :unrun
  defp counted(%{ok: false, slowest: [], failures: [_ | _]}, _files, _plan, _acc), do: :unrun

  defp counted(reply, files, plan, acc) do
    failed = for f <- reply.failures, f[:kind] == "test", into: %{}, do: {key(f), f}
    ran = for t <- reply.slowest, in_files?(t.at, files), into: %{}, do: {key(t), t}
    ran = Map.merge(ran, Map.filter(failed, fn {_k, f} -> f[:at] == nil or in_files?(f.at, files) end))

    {:ok,
     Enum.reduce(ran, acc, fn {k, t}, acc ->
       entry = Map.get(acc, k, %{name: t.name, at: t[:at], runs: 0, passes: 0, miss: nil})
       Map.put(acc, k, record(%{entry | runs: entry.runs + 1}, failed[k], plan))
     end)}
  end

  defp record(entry, nil, _plan), do: %{entry | passes: entry.passes + 1}

  defp record(%{miss: nil} = entry, failure, plan),
    do: %{entry | miss: %{seed: plan.seed, order: plan.order, load: plan.load, message: failure[:message]}}

  defp record(entry, _failure, _plan), do: entry

  defp key(%{at: at}) when is_binary(at), do: at
  defp key(%{name: name}), do: name

  defp in_files?(at, files), do: strip_line(at) in files

  defp answer(results, runs) do
    entries = results |> Map.values() |> Enum.sort_by(&(&1.at || &1.name))
    missed = Enum.filter(entries, &(&1.passes < &1.runs))

    %{
      ok: missed == [],
      runs: runs,
      results: Enum.map(entries, &Map.reject(&1, fn {_k, v} -> v == nil end)),
      failures: Enum.map(missed, &failure/1)
    }
  end

  defp failure(%{miss: miss} = entry) do
    %{
      kind: "flaky",
      name: entry.name,
      at: entry.at,
      message:
        "passed #{entry.passes} of #{entry.runs} runs; first miss: `mix test --seed #{miss.seed}` " <>
          "#{miss.order}#{if miss.load, do: ", under load"}: #{miss.message}"
    }
  end

  defp say(%{progress: pid}, plan, runs, acc) when is_pid(pid) do
    missed = Enum.count(acc, fn {_k, e} -> e.miss != nil end)
    word = if missed == 0, do: "ok  ", else: "FAIL"
    load = if plan.load, do: ", load", else: ""

    Progress.lines(pid, [
      "#{word}  run #{plan.i + 1}/#{runs} (seed #{plan.seed}, #{plan.order}#{load}; #{missed} tests missed so far)"
    ])
  end

  defp say(_run, _plan, _runs, _acc), do: :ok

  # busy loops on the cores for as long as `fun` runs; each ends when this VM does, and is killed after
  defp loaded(false, fun), do: fun.()

  defp loaded(true, fun) do
    sh = System.find_executable("sh")

    ports =
      for _ <- 1..@busy do
        Port.open({:spawn_executable, sh}, args: ["-c", "while kill -0 $PPID 2>/dev/null; do :; done"])
      end

    try do
      fun.()
    after
      for port <- ports, {:os_pid, pid} <- [Port.info(port, :os_pid)] do
        System.cmd("kill", [Integer.to_string(pid)])
      end
    end
  end
end
