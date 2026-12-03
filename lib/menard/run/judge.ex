defmodule Menard.Run.Judge do
  @moduledoc """
  `run judge`: a red run's failed tests, each run again alone, and answered `broken`, `flaky` or
  `unreproduced` (the contract is in docs/judge.md).
  """

  alias Menard.Run.MixRunner

  @runs 10
  @cap 10

  # a test that failed and passed on the run's own rerun failed too: the judge is for those first
  @doc "Remembers the tests that failed in `reply` of `dir` (and passed again, `flaky`), for `judge/2`; a reply with none is left alone."
  @spec remember(map(), String.t()) :: map()
  def remember(reply, dir) do
    failed = (reply[:failures] || []) ++ (reply[:flaky] || [])

    tests =
      for %{at: at} = f when is_binary(at) <- failed, f[:kind] in [nil, "test"], do: Map.take(f, [:name, :at])

    if tests != [] do
      File.mkdir_p!(Path.dirname(memory(dir)))
      File.write!(memory(dir), JSON.encode!(%{seed: reply[:seed], order: reply[:order] || [], failed: tests}))
    end

    reply
  end

  @doc "The failed tests of the checkout's last red run, each run `--runs N` times alone, and what each is."
  @spec judge(map(), [String.t()]) :: map()
  def judge(run, args) do
    with {:ok, n} <- runs(args),
         {:ok, red} <- recall(run.dir) do
      {tests, left} = Enum.split(red["failed"], @cap)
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
      |> Map.put(:unjudged, if(left != [], do: Enum.map(left, & &1["at"])))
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

  defp recall(dir) do
    with {:ok, bin} <- File.read(memory(dir)),
         {:ok, red} <- JSON.decode(bin) do
      {:ok, red}
    else
      _ ->
        if File.regular?(Path.join(dir, "mix.exs")),
          do: {:error, "no red test run in this checkout to judge: run test or check first"},
          else: {:error, "judge is for mix projects: a Zig test or an e2e step is not judged yet"}
    end
  end

  # seeds: the red run's first, then 1, 2, …; each run alone
  defp test(run, %{"name" => name, "at" => at}, red, n) do
    seeds = Enum.take([red["seed"] | Enum.to_list(1..n)] |> Enum.reject(&is_nil/1), n)
    results = Enum.map(seeds, &{&1, attempt(run, at, [at, "--seed", to_string(&1)])})
    failed = for {seed, {:red, message}} <- results, do: {seed, message}
    broken = for {_seed, {:error, message}} <- results, do: message
    base = %{name: name, at: at, runs: n, passes: n - length(failed)}

    cond do
      broken != [] -> Map.merge(base, %{verdict: "unreproduced", message: hd(broken)})
      length(failed) == n -> Map.merge(base, %{verdict: "broken", message: elem(hd(failed), 1)})
      failed != [] -> Map.merge(base, flaky(failed))
      true -> beside(run, at, red, base)
    end
  end

  defp flaky([{seed, message} | _]), do: %{verdict: "flaky", seed: seed, message: message}

  # green alone every time: beside the files that ran before it in the red run, at its seed, then
  # under load. Green still is `unreproduced`, never green.
  defp beside(run, at, red, base) do
    files = before(at, red["order"])

    case files != [file(at)] and attempt(run, at, files ++ ["--seed", to_string(red["seed"] || 0)]) do
      {:red, message} ->
        Map.merge(base, %{verdict: "flaky", order: files, message: message})

      _ ->
        case loaded(run, at, base.runs) do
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

  defp loaded(run, at, n) do
    cores = System.schedulers_online()

    ports =
      for _ <- 1..cores,
          do:
            Port.open({:spawn_executable, System.find_executable("timeout")}, [
              :exit_status,
              args: ["120", "sh", "-c", "while :; do :; done"]
            ])

    try do
      Enum.find_value(1..min(n, 5), :green, fn k ->
        case attempt(run, at, [at, "--seed", to_string(k)]) do
          {:red, _} = red -> red
          _ -> nil
        end
      end)
    after
      for port <- ports do
        with {:os_pid, pid} <- Port.info(port, :os_pid), do: System.cmd("kill", [to_string(pid)])
      end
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
