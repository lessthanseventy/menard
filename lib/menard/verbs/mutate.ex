defmodule Menard.Verbs.Mutate do
  @moduledoc """
  The `mutate` verb (`Menard.Verbs`): does a test bite? Each `FILE:LINE` (or `FILE:A-B`) in `at` is
  blanked, or replaced by `with`, and the test file `test` run on the mutated file; the file is put
  back as it was before the next mutation and before the reply, whatever the run did. The answer
  per mutation is `red` (the test failed: it covers that line), `green` (it passed: it does not),
  or `broke` (the mutated file did not compile, so nothing is shown).
  """

  import Menard.Verbs

  alias Menard.Verbs.Run

  @compile_kinds ~w(compile build error)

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
      `broke` the mutated file did not compile (nothing shown; give a `with` that does). Several
      `at` are run one after another, each alone.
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
      {:ok, %{mutations: Enum.map(targets, &mutate(&1, p))}}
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

  defp mutate({at, path, source, range}, p) do
    File.write!(path, mutated(source, range, p[:with]))

    try do
      p |> run_test() |> verdict(at, p.test)
    after
      File.write!(path, source)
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

  defp run_test(p) do
    params = p |> Map.take([:root, :timeout, :run]) |> Map.merge(%{verb: "test", args: [p.test], wait: true})

    case Run.run(params) do
      {:ok, reply} -> reply
      {:error, why} -> %{ok: false, failures: [%{kind: "error", message: why}]}
    end
  end

  defp verdict(%{ok: true}, at, test), do: %{mutated: at, test: test, result: "green", failures: []}

  defp verdict(%{ok: false} = reply, at, test) do
    failures = reply[:failures] || []
    broke? = failures != [] and Enum.all?(failures, &(&1[:kind] in @compile_kinds))
    %{mutated: at, test: test, result: if(broke?, do: "broke", else: "red"), failures: failures}
  end
end
