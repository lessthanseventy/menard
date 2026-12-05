defmodule Menard.Test.Slowest do
  @moduledoc """
  An ExUnit formatter that ends the suite's output with its slowest modules and tests, so a gate's
  log says where its time went: nothing else kept per-test times, and each look at the suite's
  speed began with a serial run of all of it by hand.
  """
  use GenServer

  @top 15

  @doc "The report's lines for `tests`, the finished `ExUnit.Test`s: the `top` slowest modules, then tests."
  @spec report([ExUnit.Test.t()], pos_integer()) :: String.t()
  def report(tests, top \\ @top) do
    modules =
      tests
      |> Enum.group_by(& &1.module)
      |> Enum.map(fn {module, its} -> {Enum.sum_by(its, & &1.time), length(its), module} end)
      |> Enum.sort(:desc)
      |> Enum.take(top)
      |> Enum.map(fn {us, count, module} -> "#{seconds(us)}  #{pad(count, 4)} tests  #{inspect(module)}" end)

    slowest =
      tests
      |> Enum.sort_by(& &1.time, :desc)
      |> Enum.take(top)
      |> Enum.map(fn test ->
        "#{seconds(test.time)}  #{Path.relative_to_cwd(test.tags.file)}:#{test.tags.line}"
      end)

    # tests run several at a time, so the modules' sums pass the suite's wall time
    Enum.join(
      ["", "Slowest modules, by the sum of their tests' own time:"] ++
        modules ++ ["", "Slowest tests:"] ++ slowest,
      "\n"
    )
  end

  @impl true
  def init(_opts), do: {:ok, []}

  @impl true
  def handle_cast({:test_finished, %ExUnit.Test{} = test}, tests), do: {:noreply, [test | tests]}

  def handle_cast({:suite_finished, _times}, tests) do
    IO.puts(report(tests))
    {:noreply, tests}
  end

  def handle_cast(_event, tests), do: {:noreply, tests}

  defp seconds(us), do: pad(:erlang.float_to_binary(us / 1_000_000, decimals: 1), 7) <> "s"

  defp pad(value, width), do: String.pad_leading("#{value}", width)
end
