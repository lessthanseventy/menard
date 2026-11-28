defmodule Menard.Run.Slot do
  @moduledoc """
  The machine-wide job pool (`job-slot`, where it is on PATH): a run's command starts as
  `job-slot CMD…`, so many sessions do not compile at once. What the pool said about a wait is
  taken out of the command's output and kept for the run's reply as `waited_s`.
  """

  @key {__MODULE__, :waited_s}
  @got ~r/^job-slot: got slot \d+ after (\d+)s\n/m
  @said ~r/^job-slot: all \d+ slots busy, waiting\n/m

  @doc "`argv` behind `job-slot` when it is on PATH, else as given."
  @spec wrap([String.t(), ...]) :: [String.t(), ...]
  def wrap(argv) do
    case System.find_executable("job-slot") do
      nil -> argv
      slot -> [slot | argv]
    end
  end

  @doc "`out` without the pool's lines; the seconds it waited are added to this process's `waited_s`."
  @spec strip(String.t()) :: String.t()
  def strip(out) do
    for [_, secs] <- Regex.scan(@got, out),
        do: Process.put(@key, (Process.get(@key) || 0) + String.to_integer(secs))

    out |> String.replace(@got, "") |> String.replace(@said, "")
  end

  @doc "The seconds this process's runs waited for a slot since the last call, or `nil` for none."
  @spec take_waited() :: non_neg_integer() | nil
  def take_waited, do: Process.delete(@key)
end
