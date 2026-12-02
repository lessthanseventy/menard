defmodule Menard.Split do
  @moduledoc """
  `clause split`: a module into several, the whole plan in one call. Each entry of the plan is a
  `Menard.Move` (the functions for one new module, with what they need carried along), made in the
  order given, so a helper two entries share stays in the source, made public, and both call it
  there.

  All of it lands or none of it: an entry that is refused puts every file back as it was and takes
  away the ones the split created, and the refusal names the entry. A split that half lands is
  worse than one that does not.
  """

  alias Menard.Move

  @type entry :: %{
          required(:to) => String.t(),
          required(:functions) => [String.t()],
          optional(:as) => String.t() | nil,
          optional(:moduledoc) => String.t() | nil
        }

  @doc """
  Split `file` by `plan`: each entry's `functions` (`"name/arity"`) to the file `to` (absolute),
  `as` naming a module it creates and `moduledoc` its `@moduledoc`. `delegate:` (true unless told)
  leaves a `defdelegate` for each public function moved, so the source keeps its API; `root:` is
  where the calls left behind are looked for, without it; `format_as:` is `Menard.Move.run/4`'s.

  Returns `{:ok, reply}`: `changed`, each new module's file and then the source, with its version
  and stages (the source's are every move's, in the order made), and `modules`, each entry's `to`
  and what `Menard.Move` said of it: `moved`, `carried`, `published`, `left` and `cycle` always,
  the rest (`created`, `unresolved`, `undocumented`, …) where there is any.
  """
  @spec run(String.t(), [entry()], keyword()) :: {:ok, map()} | {:error, String.t()}
  def run(file, plan, opts \\ []) do
    plan = Enum.map(plan, &Map.update!(&1, :functions, fn names -> Move.names(names) end))

    with :ok <- once(plan) do
      before = Map.new([file | Enum.map(plan, & &1.to)], &{&1, File.read(&1)})
      done(moves(file, plan, opts), file, plan, before)
    end
  end

  defp done({:ok, moves}, file, plan, _before) do
    froms = for %{changed: [_to, from]} <- moves, do: from

    source =
      froms
      |> List.last()
      |> Map.put(:stages, Enum.flat_map(froms, & &1.stages))
      |> unformatted(Enum.find_value(froms, & &1[:unformatted]))

    {:ok,
     %{
       did: did(file, plan),
       changed: for(%{changed: [to, _from]} <- moves, do: to) ++ [source],
       modules: Enum.map(moves, &lean/1),
       note: hd(moves).note
     }}
  end

  defp done({:error, entry, reason}, _file, _plan, before) do
    restore(before)

    {:error,
     "moving to #{Path.basename(entry.to)}: #{reason}. The split stopped there, and nothing was written"}
  end

  defp did(file, plan),
    do: "split #{Path.basename(file)} into #{Enum.map_join(plan, ", ", &Path.basename(&1.to))}"

  defp once([]), do: {:error, "split needs a plan: the functions for each new module"}

  defp once(plan) do
    twice = plan |> Enum.flat_map(& &1.functions) |> Enum.frequencies() |> Enum.filter(&(elem(&1, 1) > 1))

    case twice do
      [] -> :ok
      _ -> {:error, "the plan sends #{Enum.map_join(twice, ", ", &elem(&1, 0))} to more than one module"}
    end
  end

  defp moves(file, plan, opts) do
    delegate = Keyword.get(opts, :delegate, true)

    Enum.reduce_while(plan, {:ok, []}, fn entry, {:ok, done} ->
      move =
        [as: entry[:as], moduledoc: entry[:moduledoc], delegate: delegate] ++
          Keyword.take(opts, [:root, :format_as])

      # the first move rewrites the source: the version the caller read is the one to hold it to
      move = if done == [], do: move ++ Keyword.take(opts, [:version, :force]), else: move

      case Move.run(file, entry.to, entry.functions, move) do
        {:ok, moved} -> {:cont, {:ok, done ++ [moved]}}
        {:error, reason} -> {:halt, {:error, entry, reason}}
      end
    end)
  end

  # a move of the split: its file is in `changed`, and what every move says is said empty or not
  defp lean(%{changed: [to, _from]} = moved) do
    moved
    |> Map.drop([:changed, :note])
    |> Map.reject(fn {_key, value} -> value in [nil, []] end)
    |> Map.merge(Map.take(moved, [:moved, :carried, :published, :left, :cycle]))
    |> Map.put(:to, to.file)
  end

  # one move's write left unformatted leaves the source so, whatever the later ones said
  defp unformatted(source, nil), do: source
  defp unformatted(source, reason), do: Map.put(source, :unformatted, reason)

  defp restore(before) do
    for {file, was} <- before do
      case was do
        {:ok, content} -> :ok = Menard.write_file(file, content)
        {:error, _} -> File.rm(file)
      end
    end
  end
end
