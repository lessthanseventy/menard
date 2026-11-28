defmodule Menard.Run.Slot do
  @moduledoc """
  The machine-wide job pool (`job-slot`, where it is on PATH): a run's command starts as
  `job-slot CMD…`, so many sessions do not compile at once. What the pool said about a wait is
  taken out of the command's output and kept for the run's reply as `waited_s`.
  """

  @key {__MODULE__, :waited_s}
  @queued {__MODULE__, :queued}
  @got ~r/^job-slot: got slot \d+ after (\d+)s\n/m
  @said ~r/^job-slot: all \d+ slots busy, waiting\n/m

  @doc """
  `argv` behind `job-slot` when it is on PATH, else as given. `MENARD_NO_SLOT` set keeps a run out of
  the pool: the suite's own runs would otherwise wait in the queue with the machine's other sessions.
  """
  @spec wrap([String.t(), ...]) :: [String.t(), ...]
  def wrap(argv) do
    with nil <- System.get_env("MENARD_NO_SLOT"),
         slot when slot != nil <- System.find_executable("job-slot") do
      [slot | argv]
    else
      _ -> argv
    end
  end

  @doc "`out` without the pool's lines; the seconds it waited are added to this process's `waited_s`."
  @spec strip(String.t()) :: String.t()
  def strip(out) do
    for [_, secs] <- Regex.scan(@got, out),
        do: Process.put(@key, (Process.get(@key) || 0) + String.to_integer(secs))

    if out =~ @said and not (out =~ @got), do: Process.put(@queued, true)
    out |> String.replace(@got, "") |> String.replace(@said, "")
  end

  @doc """
  What this process's runs say of the pool since the last call, for the reply: `waited_s` when they
  waited for a slot, `queued: true` when one was still waiting for it when it ended (a deadline
  killed it in the queue: nothing ran).
  """
  @spec take() :: %{optional(:waited_s) => non_neg_integer(), optional(:queued) => true}
  def take do
    waited = Process.delete(@key)
    queued = Process.delete(@queued)

    for {key, value} <- [waited_s: waited, queued: queued], value != nil, into: %{}, do: {key, value}
  end
end
