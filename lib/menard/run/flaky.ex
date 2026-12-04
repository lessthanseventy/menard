defmodule Menard.Run.Flaky do
  @moduledoc """
  `run test --flaky`: test files run many times, each run with its own seed (so its own order),
  alone or beside the suite's neighbours, a quarter of them under load; a test that does not pass
  every run is named with the seed, order and load of its first miss, so it can be run again.

  A `.zsh` file stands for the repo's `e2e` task, repeated with a quarter of its runs under load.
  The task takes no seed, so the reply says so (`note`) and a miss names its load only; `results`
  lists the steps that failed at least once, the task naming no other.
  """

  alias Menard.Run.MixRunner
  alias Menard.Run.Output
  alias Menard.Run.Progress
  alias Menard.Run.Slot
  alias Menard.Run.Tasks
  alias Menard.Run.Zig

  @runs 20

  @doc "Whether `args` ask for a flaky hunt."
  @spec flaky?([String.t()]) :: boolean()
  def flaky?(args), do: "--flaky" in args

  @doc "The seed run number `i` (from 0) uses: fixed, so a hunt repeats exactly."
  @spec seed(non_neg_integer()) :: pos_integer()
  def seed(i), do: i * 7919 + 1

  @doc "Runs the test files in `args` (or, with `--changed`, the branch's changed ones) `--runs N` times."
  @spec run(map(), [String.t()]) :: map()
  def run(run, args) do
    with {:ok, runs, files, options} <- parse(run.dir, args),
         {:ok, kind} <- supported(files) do
      case kind do
        :e2e ->
          hunt_e2e(run, options, runs)

        :tests when options == [] ->
          hunt_tests(run, files, runs)

        :tests ->
          refused("--only REGEX narrows the e2e task: #{Enum.join(options, " ")} has nothing to narrow here")
      end
    else
      {:error, message} -> refused(message)
    end
  end

  @doc "Whether the deadline killed the run, wherever its timeout stands among the failures."
  @spec timed_out?(%{failures: [map()]}) :: boolean()
  def timed_out?(%{failures: failures}), do: Enum.any?(failures, &(&1[:kind] == "timeout"))

  # a round that will not fit what is left of the deadline is not started: the deadline would kill
  # it, and the rounds already counted would be lost with it
  @doc false
  @spec no_time_for_another?(integer() | nil, non_neg_integer(), integer()) :: boolean()
  def no_time_for_another?(deadline, took, now) when is_integer(deadline),
    do: took > 0 and deadline - now < took

  def no_time_for_another?(nil, _took, _now), do: false

  defp refused(message), do: %{ok: false, exit: 1, failures: [%{kind: "error", message: message}]}

  defp hunt_tests(run, files, runs) do
    {zig, exs} = Enum.split_with(files, &(&1 |> strip_line() |> String.ends_with?(".zig")))

    merge(
      if(exs == [], do: nil, else: hunt(run, exs, runs)),
      if(zig == [], do: nil, else: hunt_zig(run, zig, runs))
    )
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
          files -> {:ok, runs, files, []}
        end

      rest == [] ->
        {:error, "--flaky takes the test files to repeat, or --changed"}

      true ->
        {files, options} = split_options(rest, [], [])
        {:ok, runs, files, options}
    end
  end

  # the e2e task's `--only REGEX` stays apart from the files
  defp split_options(["--only", regex | rest], files, options),
    do: split_options(rest, files, options ++ ["--only", regex])

  defp split_options([file | rest], files, options), do: split_options(rest, files ++ [file], options)
  defp split_options([], files, options), do: {files, options}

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
    |> Enum.filter(&(File.regular?(Path.join(dir, &1)) and test_file?(dir, &1)))
  end

  # a Zig file is a test file when it has a test block: build.zig, or a source with none, would be
  # refused by the run and stop the whole hunt
  defp test_file?(dir, file) do
    cond do
      String.ends_with?(file, "_test.exs") -> true
      String.ends_with?(file, ".zig") -> File.read!(Path.join(dir, file)) =~ ~r/^\s*test\b/m
      true -> false
    end
  end

  defp merge(reply, nil), do: reply
  defp merge(nil, reply), do: reply

  defp merge(a, b) do
    if Map.has_key?(a, :results) and Map.has_key?(b, :results) do
      %{a | ok: a.ok and b.ok, results: a.results ++ b.results, failures: a.failures ++ b.failures}
    else
      Enum.find([a, b], &(not &1.ok)) || a
    end
  end

  # Zig tests run in a fixed order, so the runs differ only in what the machine does: each run is
  # the files' tests as `run test` runs them, and a test that fails in any run is named with its misses.
  # Zig caches a passing test step in the project's local cache, so each run gets a cache of its own,
  # else every run after a pass would be that pass again.
  defp hunt_zig(run, files, runs) do
    replies =
      Enum.reduce_while(0..(runs - 1), [], fn i, acc ->
        reply = fresh_cache(run, fn run -> Zig.test_files(run, files, []) end)
        plan = %{i: i, seed: nil, order: "alone", load: false}

        cond do
          Map.get(reply, :cached) ->
            {:halt, {:cached, reply}}

          timed_out?(reply) ->
            {:halt, {:deadline, acc}}

          zig_unrun?(reply) ->
            {:halt, {:unrun, reply}}

          true ->
            say(run, plan, runs, missed_so_far([reply | acc]))
            {:cont, [reply | acc]}
        end
      end)

    case replies do
      {:unrun, reply} ->
        reply

      {:deadline, replies} ->
        replies |> zig_answer(files, length(replies)) |> stopped(runs)

      {:cached, _} ->
        %{
          ok: false,
          exit: 1,
          failures: [
            %{
              kind: "error",
              message: "zig reused a cached pass, so repeating #{Enum.join(files, ", ")} runs no test"
            }
          ]
        }

      replies ->
        zig_answer(replies, files, runs)
    end
  end

  defp zig_answer(replies, files, runs) do
    misses = zig_misses(replies)

    %{
      ok: misses == %{},
      runs: runs,
      results: [
        %{name: Enum.join(files, ", "), runs: runs, passes: runs - Enum.count(replies, &(not &1.ok))}
      ],
      failures:
        for {name, {at, n, message}} <- Enum.sort(misses) do
          %{kind: "flaky", name: name, at: at, message: "failed #{n} of #{runs} runs: #{message}"}
        end
    }
  end

  defp fresh_cache(run, fun) do
    cache = Path.join(System.tmp_dir!(), "menard-flaky-zig-#{System.unique_integer([:positive])}")

    try do
      fun.(Map.put(run, :env, [{"ZIG_LOCAL_CACHE_DIR", cache}]))
    after
      File.rm_rf(cache)
    end
  end

  defp missed_so_far(replies), do: Map.new(zig_misses(replies), fn {k, _} -> {k, %{miss: true}} end)

  # a refusal, a build that did not compile or a lock ended is that, not a flaky test
  defp zig_unrun?(%{failures: failures}), do: Enum.any?(failures, &(&1.kind not in ["test", "crash"]))

  defp zig_misses(replies) do
    for reply <- replies, f <- reply.failures, reduce: %{} do
      acc ->
        name = f[:name] || f[:message]
        Map.update(acc, name, {f[:at], 1, f[:message]}, fn {at, n, message} -> {at, n + 1, message} end)
    end
  end

  # a .zsh file stands for the whole e2e task, so it is repeated alone
  defp supported(files) do
    {e2e, rest} = Enum.split_with(files, &(&1 |> strip_line() |> String.ends_with?(".zsh")))

    case {e2e, Enum.reject(rest, &(&1 |> strip_line() |> String.ends_with?(["_test.exs", ".zig"])))} do
      {_e2e, [file | _] = other} ->
        {:error,
         "cannot repeat #{Enum.join(other, ", ")}: #{language(file)}; --flaky repeats ExUnit test files (_test.exs), Zig files and the .zsh e2e"}

      {[], []} ->
        {:ok, :tests}

      {_e2e, []} when rest == [] ->
        {:ok, :e2e}

      {_e2e, []} ->
        {:error, "--flaky repeats the e2e task alone, not beside #{Enum.join(rest, ", ")}"}
    end
  end

  defp strip_line(file), do: String.replace(file, ~r/(:\d+)+$/, "")

  defp language(file) do
    case file |> strip_line() |> Path.extname() do
      ".sh" -> "shell tests are not repeated"
      "" -> "a file with no extension is no language it can repeat"
      ext -> "a #{ext} file is no language it can repeat"
    end
  end

  # the e2e task takes no seed and has no order to shuffle: each run is the same task, a quarter of
  # them under load, and a step that fails one run in N is named with that run's load
  defp hunt_e2e(run, options, runs) do
    results =
      Enum.reduce_while(0..(runs - 1), {0, %{}}, fn i, {done, acc} ->
        plan = %{i: i, seed: nil, order: "the e2e task", load: rem(i, 4) == 0}
        reply = once_e2e(run, options, plan)

        case failed_steps(reply) do
          :unrun ->
            {:halt, {:unrun, reply}}

          failed ->
            acc = tally(acc, failed, done, plan)
            say(run, plan, runs, acc)
            {:cont, {done + 1, acc}}
        end
      end)

    case results do
      {:unrun, reply} ->
        reply

      {_done, acc} ->
        answer(acc, runs)
        |> Map.delete(:steady)
        |> Map.put(:note, "the e2e task takes no seed: runs differ only in load")
    end
  end

  defp once_e2e(run, options, plan) do
    load = if plan.load, do: Slot.load_count(max(System.schedulers_online() - 1, 1)), else: 0
    # a log per run: the e2e verb reads its whole log for failures, which would hold the runs before;
    # each run's lines then go on to the run's own log, which the reply names, and its file is removed
    own = "#{run.log}.flaky#{plan.i}"
    reply = Tasks.e2e(Map.merge(run, %{load: load, log: own}), options)

    with {:ok, out} <- File.read(own) do
      File.write!(run.log, out, [:append])
      File.rm(own)
    end

    reply
  end

  # a red run with no failed step in it (a task that did not run) is that, not a flake
  defp failed_steps(%{ok: true}), do: []

  defp failed_steps(%{failures: failures}) do
    if failures != [] and Enum.all?(failures, &(&1[:kind] == "e2e")), do: failures, else: :unrun
  end

  defp tally(acc, failed, done, plan) do
    acc = Enum.reduce(failed, acc, &miss(&2, &1, done, plan))
    missed = Enum.map(failed, &key/1)
    Map.new(acc, fn {k, e} -> {k, bump(e, k in missed)} end)
  end

  defp miss(acc, failure, done, plan) do
    k = key(failure)

    entry =
      Map.get(acc, k, %{name: failure[:name] || k, at: failure[:at], runs: done, passes: done, miss: nil})

    Map.put(acc, k, record(entry, failure, plan))
  end

  # every step of a counted run ran, so a step already named has this run counted, and its pass too unless it missed
  defp bump(entry, missed?),
    do: %{entry | runs: entry.runs + 1, passes: entry.passes + if(missed?, do: 0, else: 1)}

  defp hunt(run, files, runs) do
    files = Enum.map(files, &strip_line/1)
    neighbours = Enum.uniq(files ++ siblings(run.dir, files))

    results =
      Enum.reduce_while(0..(runs - 1), {%{}, 0}, fn i, {acc, took} ->
        if no_time_for_another?(run.deadline, took, System.monotonic_time(:millisecond)),
          do: {:halt, {:deadline, acc, i}},
          else: hunt_round(run, files, neighbours, runs, i, acc, took)
      end)

    case results do
      {:unrun, reply} -> reply
      {:deadline, results, done} -> stopped(answer(results, done), runs)
      {results, _took} -> answer(results, runs)
    end
  end

  defp hunt_round(run, files, neighbours, runs, i, acc, took) do
    started = System.monotonic_time(:millisecond)

    plan = %{
      i: i,
      seed: seed(i),
      order: if(rem(i, 2) == 0, do: "alone", else: "with neighbours"),
      load: rem(i, 4) == 0
    }

    reply = once(run, plan, if(plan.order == "alone", do: files, else: neighbours))

    # a run the deadline killed is that, not a failure of its tests, wherever its timeout stands
    # among the failures: the runs before it still count
    result = if timed_out?(reply), do: :deadline, else: counted(reply, files, plan, acc)

    case result do
      {:ok, acc} ->
        say(run, plan, runs, acc)
        {:cont, {acc, max(took, System.monotonic_time(:millisecond) - started)}}

      :deadline ->
        {:halt, {:deadline, acc, i}}

      :unrun ->
        {:halt, {:unrun, reply}}
    end
  end

  defp stopped(reply, asked) do
    missed =
      case length(reply.failures) do
        0 -> "none failed"
        1 -> "1 test missed"
        n -> "#{n} tests missed"
      end

    note = "stopped at the deadline after #{reply.runs} of #{asked} runs, #{missed}"

    Map.merge(reply, %{ok: false, stopped: note})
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
    load = if plan.load, do: Slot.load_count(max(System.schedulers_online() - 1, 1)), else: 0
    MixRunner.tested(run, args, held, load: load)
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
    do: %{
      entry
      | miss: %{
          seed: plan.seed,
          order: plan.order,
          load: plan.load,
          message: failure[:message] || failure[:screen]
        }
    }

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
      steady: length(entries) - length(missed),
      results: Enum.map(missed, &Map.reject(&1, fn {_k, v} -> v == nil end)),
      failures: Enum.map(missed, &failure/1)
    }
  end

  defp failure(%{miss: miss} = entry) do
    %{
      kind: "flaky",
      name: entry.name,
      at: entry.at,
      message:
        "passed #{entry.passes} of #{entry.runs} runs; first miss: #{first_miss(miss)}: #{miss.message}"
    }
  end

  defp first_miss(%{seed: nil, load: load}), do: if(load, do: "under load", else: "unloaded")

  defp first_miss(miss),
    do: "`mix test --seed #{miss.seed}` #{miss.order}#{if miss.load, do: ", under load"}"

  defp say(%{progress: pid}, plan, runs, acc) when is_pid(pid) do
    missed = Enum.count(acc, fn {_k, e} -> e.miss != nil end)
    word = if missed == 0, do: "ok  ", else: "FAIL"
    load = if plan.load, do: ", load", else: ""
    seed = if plan.seed, do: "seed #{plan.seed}, ", else: ""

    Progress.lines(pid, [
      "#{word}  run #{plan.i + 1}/#{runs} (#{seed}#{plan.order}#{load}; #{missed} tests missed so far)"
    ])
  end

  defp say(_run, _plan, _runs, _acc), do: :ok
end
