defmodule Menard.Run.Judge do
  @moduledoc """
  `run judge`: a red run's failed tests, each run again alone, and answered `broken`, `flaky` or
  `unreproduced` (the contract is in docs/judge.md).
  """

  alias Menard.Run.MixRunner
  alias Menard.Run.Slot

  @runs 10
  @cap 10

  # a test that failed and passed on the run's own rerun failed too: the judge is for those first
  @doc "Remembers the tests that failed in `reply` of `dir` (and passed again, `flaky`), and what else it failed, for `judge/2`; a reply that failed nothing forgets the last red run."
  @spec remember(map(), String.t()) :: map()
  def remember(reply, dir) do
    failed = (reply[:failures] || []) ++ (reply[:flaky] || [])
    {tests, other} = Enum.split_with(failed, &(&1[:kind] in [nil, "test"] and is_binary(&1[:at])))

    if failed == [] do
      File.rm(memory(dir))
    else
      File.mkdir_p!(Path.dirname(memory(dir)))

      File.write!(
        memory(dir),
        JSON.encode!(%{
          seed: reply[:seed],
          order: reply[:order] || [],
          failed: Enum.map(tests, &Map.take(&1, [:name, :at])),
          other: Enum.map(other, &Map.take(&1, [:kind, :at, :step]))
        })
      )
    end

    reply
  end

  @doc "The failed tests of the checkout's last red run, each run `--runs N` times alone, and what each is."
  @spec judge(map(), [String.t()]) :: map()
  def judge(run, args) do
    with {:ok, n} <- runs(args),
         {:ok, red} <- recall(run.dir) do
      {tests, left} = Enum.split(red["failed"], @cap)
      unjudged = Enum.map(left, &%{at: &1["at"], why: "past the #{@cap} judged per call"}) ++ other(red)
      judged = Enum.map(tests, &test(run, &1, red, n))
      count = fn verdict -> Enum.count(judged, &(&1.verdict == verdict)) end

      %{
        ok: false,
        judged: judged,
        broken: count.("broken"),
        flaky: count.("flaky"),
        unreproduced: count.("unreproduced"),
        runs: n
      }
      |> Map.put(:unjudged, if(unjudged != [], do: unjudged))
    else
      {:error, why} -> %{ok: false, failures: [%{kind: "judge", message: why, at: "."}]}
    end
  end

  defp runs(args) do
    case Enum.drop_while(args, &(&1 != "--runs")) do
      [] -> {:ok, @runs}
      [_, n | _] -> positive(Integer.parse(n))
      _ -> {:error, "--runs needs a number"}
    end
  end

  defp positive({n, ""}) when n > 0, do: {:ok, n}
  defp positive(_), do: {:error, "--runs needs a positive number"}

  # what the last run failed that is not a mix test, named: a Zig build, an e2e step, a compile
  defp other(red) do
    for f <- red["other"] || [] do
      what = f["at"] || f["step"] || f["kind"]

      %{
        at: what,
        kind: f["kind"],
        why: "a #{f["kind"]} failure: judge runs mix tests alone; Zig and e2e are not judged yet"
      }
    end
  end

  defp recall(dir) do
    with {:ok, bin} <- File.read(memory(dir)),
         {:ok, red} <- JSON.decode(bin) do
      case red do
        %{"failed" => [_ | _]} ->
          {:ok, red}

        %{"other" => [_ | _]} ->
          {:error,
           "the last run's failures are not mix tests, so none is judged: " <>
             Enum.map_join(other(red), "; ", &"#{&1.at} (#{&1.kind})")}
      end
    else
      _ ->
        if File.regular?(Path.join(dir, "mix.exs")),
          do: {:error, "the last run in this checkout was not a red test run: run test or check first"},
          else:
            {:error,
             "judge is for mix projects: a Zig test (zig build test) and an e2e step are not judged yet"}
    end
  end

  # seeds: the red run's first, then 1, 2, … without it; each run alone. A run where the test did
  # not run says nothing and is not counted: `runs` is the runs that ran.
  defp test(run, %{"name" => name, "at" => at}, red, n) do
    seeds = seeds(red["seed"], n)
    results = Enum.map(seeds, &{&1, attempt(run, at, [at, "--seed", to_string(&1)])})
    ran = for {seed, result} <- results, not match?({:error, _}, result), do: {seed, result}
    failed = for {seed, {:red, message}} <- ran, do: {seed, message}
    unrun = for {_seed, {:error, message}} <- results, do: message
    base = %{name: name, at: at, runs: length(ran), passes: length(ran) - length(failed)}
    base = if unrun == [], do: base, else: Map.put(base, :unrun, length(unrun))

    cond do
      ran == [] -> Map.merge(base, %{verdict: "unreproduced", message: hd(unrun)})
      length(failed) == length(ran) -> Map.merge(base, %{verdict: "broken", message: elem(hd(failed), 1)})
      failed != [] -> Map.merge(base, flaky(failed))
      true -> beside(run, at, red, base, seeds)
    end
  end

  defp seeds(nil, n), do: Enum.to_list(1..n)
  defp seeds(red, n), do: [red | Enum.take(Enum.reject(1..n, &(&1 == red)), n - 1)]

  defp flaky([{seed, message} | _]), do: %{verdict: "flaky", seed: seed, message: message}

  # green alone every time: beside the files that ran before it in the red run, at its seed, then
  # under load. Green still is `unreproduced`, never green.
  defp beside(run, at, red, base, seeds) do
    files = before(at, red["order"])

    case files != [file(at)] and attempt(run, at, files ++ ["--seed", to_string(red["seed"] || 0)]) do
      {:red, message} ->
        Map.merge(base, %{verdict: "flaky", order: files, message: message})

      _ ->
        case loaded(run, at, Enum.take(seeds, 5)) do
          {:red, message} -> Map.merge(base, %{verdict: "flaky", under_load: true, message: message})
          _ -> Map.put(base, :verdict, "unreproduced")
        end
    end
  end

  defp before(at, order) do
    ran = order |> Enum.take_while(&(&1 != at)) |> Enum.map(&file/1)
    Enum.uniq(ran ++ [file(at)])
  end

  defp file(at), do: at |> String.split(":") |> hd()

  # one busy loop per scheduler, under `timeout` so none outlives a crash; without `timeout` on the
  # PATH the load step is not tried
  defp loaded(run, at, seeds) do
    case System.find_executable("timeout") do
      nil ->
        :green

      timeout ->
        ports =
          for _ <- 1..Slot.load_count(System.schedulers_online()),
              do:
                Port.open({:spawn_executable, timeout}, [
                  :exit_status,
                  args: ["120", "sh", "-c", "while :; do :; done"]
                ])

        try do
          Enum.find_value(seeds, :green, &red_or_nil(attempt(run, at, [at, "--seed", to_string(&1)])))
        after
          Enum.each(ports, &stop/1)
          flush_exits()
        end
    end
  end

  defp red_or_nil({:red, _} = red), do: red
  defp red_or_nil(_), do: nil

  defp stop(port) do
    with {:os_pid, pid} <- Port.info(port, :os_pid), do: System.cmd("kill", [to_string(pid)])
  end

  defp flush_exits do
    receive do
      {port, {:exit_status, _}} when is_port(port) -> flush_exits()
    after
      500 -> :ok
    end
  end

  # :green; {:red, message} where the test at `at` failed; {:error, message} where nothing ran
  defp attempt(run, at, args) do
    held = run.log <> ".judge.exunit"
    reply = MixRunner.tested(run, args, held)

    cond do
      Enum.any?(reply.failures, &(&1[:at] == at)) ->
        {:red, Enum.find(reply.failures, &(&1[:at] == at)).message}

      reply.failures != [] ->
        {:error, hd(reply.failures).message}

      reply[:tests] in [nil, 0] ->
        {:error, "the test did not run: " <> String.slice(to_string(reply[:tail]), 0, 200)}

      true ->
        :green
    end
  end

  defp memory(dir) do
    dir = Path.expand(dir)
    hash = :md5 |> :crypto.hash(dir) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    Path.join([Menard.log_dir(), "last-red", hash <> ".json"])
  end
end
