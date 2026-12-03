defmodule Menard.Run.Stages do
  @moduledoc """
  What `run check` says of where its time went, read from mix's task trace: each `precommit` step's
  wall time in seconds, and ExUnit's own `Finished in` line (its async and sync split).
  """

  @finished ~r/^Finished in .*$/m

  @doc "The `stages` (`%{step, s}`, in the order they ran) and the `suite` line of a `precommit` run's `out`."
  @spec read(String.t()) :: %{
          required(:stages) => [%{step: String.t(), s: float()}],
          optional(:suite) => String.t()
        }
  def read(out) do
    stages =
      out
      |> String.split("\n")
      |> Enum.reduce({[], 0}, &trace/2)
      |> elem(0)
      |> Enum.reverse()
      |> Enum.reject(&(&1.step == "loadconfig"))

    case Regex.run(@finished, out) do
      [line] -> %{stages: stages, suite: line}
      nil -> %{stages: stages}
    end
  end

  # an alias's steps run at depth 0, the tasks they run under them
  defp trace(line, {done, depth}) do
    case Regex.run(~r/^(->|<-) (?:Running|Ran) mix (\S.*?)(?: \(inside [\w.]+\)| in (\d+)ms)?$/, line) do
      [_, "->", _task] ->
        {done, depth + 1}

      [_, "<-", task, ms] when depth == 1 ->
        {[%{step: task, s: Float.round(String.to_integer(ms) / 1000, 2)} | done], 0}

      [_, "<-", _task | _] ->
        {done, depth - 1}

      nil ->
        {done, depth}
    end
  end
end
