defmodule Menard.Verbs.Git do
  @moduledoc """
  The `git` verbs (`Menard.Verbs`). `diff A B`: what changed between two revs, by function. An
  Elixir file answers its defs `added`, `removed` and `changed` (a def is its module plus
  `name/arity`, changed when its clauses' text differs), a Zig file its declarations by label, and
  any other file, or one that does not parse (`unparsed: true`), its hunks with line counts.
  """

  import Menard.Verbs
  alias Menard.Diff
  alias Menard.Git
  alias Menard.Outline
  alias Menard.ZigOutline

  @status %{
    "A" => "added",
    "D" => "deleted",
    "M" => "modified",
    "T" => "modified",
    "R" => "renamed",
    "C" => "copied"
  }

  @doc "The noun, as both doors are made from it (`Menard.Verbs.Noun`)."
  @spec noun() :: Menard.Verbs.Noun.t()
  def noun do
    %{
      name: "git",
      cli: %{shapes: [{"diff", [:a, :b]}], text: &__MODULE__.text/2},
      doc: """
      `diff` (with `a` and `b`, two revs, and `dir` for another checkout): what changed between them
      by function. Each changed file answers its `status` and, for Elixir (`Module.name/arity`) and
      Zig (`pub fn name`), the `functions` `added`, `removed` and `changed`; any other file, or one
      that does not parse (`unparsed: true`), answers its `hunks`: `start` in `a`, and the lines
      `removed` and `added`. A renamed file names its `from`.
      """,
      fields: [
        {:verb, :enum, [values: ["diff"]]},
        {:a, :string, []},
        {:b, :string, []},
        {:dir, :string, []},
        {:json, :boolean, []}
      ]
    }
  end

  @spec run(Menard.Verbs.params()) :: Menard.Verbs.result()
  def run(%{verb: "diff"} = p) do
    with :ok <- need(p, [:a, :b], "git diff"),
         :ok <- rev(p.a),
         :ok <- rev(p.b),
         {:ok, dir} <- dir(p),
         {:ok, changes} <- git(Git.changed_files(dir, p.a, p.b)) do
      {:ok, %{files: changes |> Enum.map(&file(dir, p.a, p.b, &1)) |> Enum.sort_by(& &1.path)}}
    end
  end

  def run(%{verb: verb}), do: {:error, "git has no verb #{inspect(verb)}: diff"}
  def run(p), do: run(Map.put(p, :verb, "diff"))

  @doc "What the CLI prints without `--json`: each file, then its functions as `+`, `-` and `~` lines."
  @spec text(map(), Menard.Verbs.params()) :: String.t()
  def text(%{files: files}, _params), do: files |> Enum.flat_map(&file_lines/1) |> Enum.join("\n")
  def text(reply, _params), do: Menard.encode(reply)

  defp file_lines(f) do
    head = if f[:from], do: "#{f.path}  (from #{f.from})", else: f.path

    body =
      case f do
        %{functions: fns} ->
          Enum.map(fns.added, &"  + #{&1}") ++
            Enum.map(fns.removed, &"  - #{&1}") ++ Enum.map(fns.changed, &"  ~ #{&1}")

        %{hunks: hunks} ->
          Enum.map(hunks, &"  @#{&1.start} -#{&1.removed} +#{&1.added}")
      end

    [head | if(f[:unparsed], do: ["  (does not parse)" | body], else: body)]
  end

  defp rev("-" <> _ = rev), do: {:error, "#{inspect(rev)} is not a rev: it starts with a dash"}
  defp rev(_rev), do: :ok

  defp dir(%{dir: <<_::binary>> = dir} = p), do: resolve(dir, p)
  defp dir(p), do: {:ok, p[:root] || Menard.caller_dir()}

  defp git({:ok, _} = ok), do: ok
  defp git({:error, %{out: out}}), do: {:error, "git: " <> String.trim(out)}

  defp file(dir, a, b, %{status: status, path: path, from: from}) do
    before_path = from || path
    old = blob(dir, a, before_path)
    new = blob(dir, b, path)

    base = %{path: path, status: Map.fetch!(@status, status)}
    base = if from, do: Map.put(base, :from, from), else: base

    case functions(path, old, new) do
      {:ok, %{added: [], removed: [], changed: []}} -> Map.put(base, :hunks, hunks(old, new))
      {:ok, fns} -> Map.put(base, :functions, fns)
      :unparsed -> base |> Map.put(:unparsed, true) |> Map.put(:hunks, hunks(old, new))
      :plain -> Map.put(base, :hunks, hunks(old, new))
    end
  end

  defp blob(dir, rev, path) do
    case Git.blob(dir, rev, path) do
      {:ok, text} -> text
      :missing -> ""
    end
  end

  defp hunks(old, new) do
    for h <- Diff.hunks(old, new), do: %{start: h.start, removed: length(h.removed), added: length(h.added)}
  end

  defp functions(path, old, new) do
    case Path.extname(path) do
      ext when ext in [".ex", ".exs"] -> compare(&elixir_defs/1, old, new)
      ".zig" -> compare(&zig_decls/1, old, new)
      _ -> :plain
    end
  end

  defp compare(read, old, new) do
    with {:ok, before_defs} <- read.(old), {:ok, after_defs} <- read.(new) do
      {:ok,
       %{
         added: sorted(Map.keys(after_defs) -- Map.keys(before_defs)),
         removed: sorted(Map.keys(before_defs) -- Map.keys(after_defs)),
         changed: sorted(for {k, text} <- before_defs, after_defs[k] not in [nil, text], do: k)
       }}
    else
      :error -> :unparsed
    end
  end

  defp sorted(keys), do: Enum.sort(keys)

  # key => the text of its clauses (and spec), clauses in file order
  defp elixir_defs(source) do
    case Outline.run(source) do
      {:ok, modules} ->
        lines = String.split(source, "\n")

        defs =
          modules
          |> flatten()
          |> Enum.reduce(%{}, fn {module, d}, acc ->
            Map.update(
              acc,
              "#{module}.#{d.name}/#{d.arity}",
              clause(lines, d),
              &(&1 <> "\n" <> clause(lines, d))
            )
          end)

        {:ok, defs}

      {:error, _} ->
        :error
    end
  end

  defp flatten(modules) do
    Enum.flat_map(modules, fn m -> Enum.map(m.defs, &{m.module, &1}) ++ flatten(m.modules) end)
  end

  defp clause(lines, %{lines: {a, b}} = d),
    do: Enum.join([d.spec | Enum.slice(lines, (a - 1)..(b - 1)//1)], "\n")

  defp zig_decls(source) do
    lines = String.split(source, "\n")

    {:ok,
     Map.new(ZigOutline.run(source), fn %{lines: [a, b]} = d ->
       {ZigOutline.label(d), Enum.join(Enum.slice(lines, (a - 1)..(b - 1)//1), "\n")}
     end)}
  end
end
