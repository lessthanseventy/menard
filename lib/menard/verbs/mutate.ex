defmodule Menard.Verbs.Mutate do
  @moduledoc """
  The `mutate` verb (`Menard.Verbs`): does a test bite? Each `FILE:LINE` (or `FILE:A-B`) in `at` is
  blanked, or replaced by `with`, and the test file `test` run on the mutated file; the file is put
  back as it was before the next mutation and before the reply, whatever the run did. The answer
  per mutation is `red` (the test failed: it covers that line), `green` (it passed: it does not),
  `broke` (the run failed some other way than a test: the mutated file did not compile, a lock),
  or `timeout` (the run ran out of time). `red` needs a failed test or a crash.

  The runs share the verb's deadline less 30s, each given what is left as its own `timeout`, so
  each ends and restores its file before a door kills the verb; a mutation with no time left is not
  written and answers `timeout`.
  """

  import Menard.Verbs

  alias Menard.Verbs
  alias Menard.Verbs.Run

  @red_kinds ~w(test crash)
  @margin 30_000

  @doc "The noun, as both doors are made from it (`Menard.Verbs.Noun`)."
  @spec noun() :: Menard.Verbs.Noun.t()
  def noun do
    %{
      name: "mutate",
      cli: %{shapes: [{nil, [{:rest, :at}]}], text: &__MODULE__.text/2},
      doc: """
      Prove a test bites a line: each `FILE:LINE` (or `FILE:A-B`) in `at` is blanked, or replaced by
      `with`, and `test` (a test file) run on it, expecting red. The file is restored after every
      mutation, even when the run crashes or times out. `mutations` answers each as
      `{mutated, result, failures}`: `red` the test bites, `green` it does not cover that line,
      `broke` the run failed otherwise, as when the mutated file did not compile (nothing shown;
      give a `with` that does), `timeout` it ran out of time. Several `at` are run one after
      another, each alone, within the call's deadline.
      """,
      deadline: 600_000,
      fields: [
        {:at, {:list, :string}, [required: true]},
        {:test, :string, [required: true]},
        {:with, :string, []}
      ]
    }
  end

  @doc "The reply as lines for a reader: one per mutation, `file:line  red|green|broke`."
  @spec text(map(), Menard.Verbs.params()) :: String.t()
  def text(%{mutations: mutations}, _params) do
    Enum.map_join(mutations, "\n", fn m ->
      "#{m.mutated}  #{m.result}" <> if(m.result == "red", do: "  (#{length(m.failures)} failed)", else: "")
    end)
  end

  @doc "Every target checked first, so a bad `at` writes nothing; then each mutated, tested and restored in turn."
  @spec run(Menard.Verbs.params()) :: Menard.Verbs.result()
  def run(p) do
    with :ok <- need(p, [:at, :test], "mutate"),
         {:ok, targets} <- targets(p) do
      stop = System.monotonic_time(:millisecond) + (p[:timeout] || Verbs.Noun.deadline(noun())) - @margin
      {:ok, %{mutations: Enum.map(targets, &mutate(&1, p, stop))}}
    end
  end

  defp targets(p) do
    p.at
    |> Enum.reduce_while({:ok, []}, fn at, {:ok, acc} ->
      with [file, lines] <- pad(String.split(at, ":", parts: 2)),
           {:ok, range} <- range(lines),
           {:ok, path} <- resolve(file, p),
           {:ok, source} <- read(path),
           :ok <- within(at, range, source) do
        {:cont, {:ok, [{at, path, source, range} | acc]}}
      else
        {:error, _} = error -> {:halt, error}
        _ -> {:halt, {:error, "mutate takes FILE:LINE or FILE:A-B, not #{inspect(at)}"}}
      end
    end)
    |> case do
      {:ok, targets} -> {:ok, Enum.reverse(targets)}
      error -> error
    end
  end

  defp pad([file]), do: [file, nil]
  defp pad(parts), do: parts

  defp range(nil), do: :error

  defp range(text) do
    case Enum.map(String.split(text, "-"), &Integer.parse/1) do
      [{a, ""}] when a > 0 -> {:ok, a..a}
      [{a, ""}, {b, ""}] when a > 0 and b >= a -> {:ok, a..b}
      _ -> :error
    end
  end

  defp within(at, _first..last//_, source) do
    lines = source |> String.trim_trailing("\n") |> String.split("\n") |> length()
    if last <= lines, do: :ok, else: {:error, "#{at}: the file has #{lines} lines"}
  end

  defp mutate({at, path, source, range}, p, stop) do
    left = stop - System.monotonic_time(:millisecond)

    if left <= 0 do
      %{mutated: at, test: p.test, result: "timeout", failures: []}
    else
      File.write!(path, mutated(source, range, p[:with]))

      try do
        p |> run_test(left) |> verdict(at, p.test)
      after
        File.write!(path, source)
      end
    end
  end

  # the replacement stands in for the range's first line; the rest of the range goes
  defp mutated(source, range, with_text) do
    source
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.flat_map(fn
      {_line, n} when n == range.first -> [with_text || ""]
      {line, n} -> if n in range, do: [], else: [line]
    end)
    |> Enum.join("\n")
  end

  defp run_test(p, left) do
    params =
      p |> Map.take([:root, :run]) |> Map.merge(%{verb: "test", args: [p.test], wait: true, timeout: left})

    case Run.run(params) do
      {:ok, reply} -> reply
      {:error, why} -> %{ok: false, failures: [%{kind: "error", message: why}]}
    end
  end

  defp verdict(%{ok: true}, at, test), do: %{mutated: at, test: test, result: "green", failures: []}

  defp verdict(%{ok: false} = reply, at, test) do
    failures = reply[:failures] || []

    result =
      cond do
        Enum.any?(failures, &(&1[:kind] in @red_kinds)) -> "red"
        failures != [] and Enum.all?(failures, &(&1[:kind] == "timeout")) -> "timeout"
        true -> "broke"
      end

    %{mutated: at, test: test, result: result, failures: failures}
  end
end
