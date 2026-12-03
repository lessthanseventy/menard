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

  # the loops are children of the one shell that runs the command, so they start after the slot is
  # held (the slot wraps this) and are killed with the command's end
  @load ~S"""
  n=$1; shift
  while [ "$n" -gt 0 ]; do (while :; do :; done) & n=$((n - 1)); done
  "$@"; code=$?
  kill $(jobs -p) 2>/dev/null
  exit $code
  """

  @doc """
  `argv` behind `job-slot` when it is on PATH, else as given. `MENARD_NO_SLOT` set keeps a run out of
  the pool: the suite's own runs would otherwise wait in the queue with the machine's other sessions.
  `env` (`{name, value | nil}` pairs) is read before the VM's own for both and for PATH, so a run
  can name its own pool settings without changing the VM's.
  """
  @spec wrap([String.t(), ...], [{String.t(), String.t() | nil}]) :: [String.t(), ...]
  def wrap(argv, env \\ []) do
    with nil <- setting(env, "MENARD_NO_SLOT"),
         slot when is_list(slot) <-
           :os.find_executable(~c"job-slot", String.to_charlist(setting(env, "PATH") || "")) do
      [List.to_string(slot) | argv]
    else
      _ -> argv
    end
  end

  @doc "`argv` run beside `n` busy loops for as long as it runs; as given for none."
  @spec loaded([String.t(), ...], non_neg_integer()) :: [String.t(), ...]
  def loaded(argv, 0), do: argv
  def loaded(argv, n), do: ["sh", "-c", @load, "sh", Integer.to_string(n) | argv]

  @doc "`n` busy loops, or `MENARD_LOAD_CAP` when that is set and lower: the suite sets it to 1, so its tests of the load path do not spin every core."
  @spec load_count(pos_integer()) :: pos_integer()
  def load_count(n) do
    case Integer.parse(System.get_env("MENARD_LOAD_CAP") || "") do
      {cap, ""} when cap > 0 -> min(n, cap)
      _ -> n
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

  defp setting(env, name) do
    case List.keyfind(env, name, 0) do
      {_, value} -> value
      nil -> System.get_env(name)
    end
  end
end
