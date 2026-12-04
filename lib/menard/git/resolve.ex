defmodule Menard.Git.Resolve do
  @moduledoc """
  Resolves the conflicted hunks of one file of a rebase, merge, cherry-pick, am or revert in progress. The file
  is built from the diff3 re-merge of its stages (`Menard.Git.Conflicts.merged/2`), each hunk
  replaced by its pick; a hunk with no pick keeps its markers. With no hunk left the file goes
  through `Menard.write/3` (parse check, format), is staged, and, when it was the last conflicted
  file, the project is compiled and the operation continued.

  An Elixir file with every hunk `both` is merged by function from its stages
  (`Menard.Git.MergeByFunction`) instead of hunk by hunk.
  """

  alias Menard.Git
  alias Menard.Git.Chain
  alias Menard.Git.Conflicts
  alias Menard.Git.MergeByFunction

  @takes ~w(ours theirs both)
  @continues %{
    "rebase" => "rebase",
    "merge" => "merge",
    "cherry_pick" => "cherry-pick",
    "am" => "am",
    "revert" => "revert"
  }

  @type take :: :ours | :theirs | :both | {:text, String.t()}

  @doc """
  Resolves `file` in the checkout of `dir`. `entries` are the picks (`"1=ours"`, a JSON object
  `{"n":1,"take":"text","text":"…"}`, or the same as a map); `opts[:all]` (`"ours"`, `"theirs"` or
  `"both"`) takes that for every hunk the entries do not name; `opts[:continue]` false stops before
  continuing. The reply says which hunks are `open`; when none are, the file is `staged`, and once
  no file is left, `compile` (or `skipped`) and then `done: true` with the new `head`, or the next
  stop's `conflicts`.
  """
  @spec run(String.t(), String.t(), [term()], keyword()) :: {:ok, map()} | {:error, String.t()}
  def run(dir, file, entries, opts \\ []) do
    with {:ok, picks} <- picks(entries),
         {:ok, all} <- all(opts[:all]),
         {:ok, top} <- top(dir),
         {:ok, state} <- failed(Conflicts.read(top)),
         {:ok, path, hunks} <- locate(state, file, dir, top),
         :ok <- known(picks, hunks),
         {:ok, items} <- failed(Conflicts.merged(top, path)),
         {:ok, memory} <- memory(top, path) do
      picks = picks |> then(&Map.merge(recalled(memory), &1)) |> with_all(all, hunks)

      with {:ok, text, open, said} <- by_function(top, path, hunks, picks, items) do
        finish(top, path, state.op, {text, open, said}, picks, opts)
      end
    end
  end

  @doc """
  The file's text with each hunk (numbered from 1 in file order) replaced by its pick in `picks`
  (`%{n => take}`), and the numbers of the hunks left with their markers.
  """
  @spec build([{:line, String.t()} | {:hunk, map()}], %{pos_integer() => take()}) ::
          {String.t(), [pos_integer()]}
  def build(items, picks) do
    {lines, _n, open} =
      Enum.reduce(items, {[], 0, []}, fn
        {:line, line}, {acc, n, open} ->
          {[line | acc], n, open}

        {:hunk, hunk}, {acc, n, open} ->
          n = n + 1

          case picks do
            %{^n => take} -> {Enum.reverse(taken(take, hunk), acc), n, open}
            _ -> {Enum.reverse(markers(hunk), acc), n, [n | open]}
          end
      end)

    {lines |> Enum.reverse() |> Enum.join("\n"), Enum.reverse(open)}
  end

  defp taken(:ours, hunk), do: hunk.ours
  defp taken(:theirs, hunk), do: hunk.theirs
  defp taken(:both, hunk), do: hunk.ours ++ hunk.theirs
  defp taken({:text, ""}, _hunk), do: []
  defp taken({:text, text}, _hunk), do: text |> String.trim_trailing("\n") |> String.split("\n")

  defp markers(hunk) do
    ["<<<<<<< ours"] ++
      hunk.ours ++ ["||||||| base"] ++ hunk.base ++ ["======="] ++ hunk.theirs ++ [">>>>>>> theirs"]
  end

  # A hunk is a text notion: a function both sides grew lands in one hunk as two halves of
  # different functions, so `both` on every hunk of an Elixir file merges the whole file by unit.
  defp by_function(top, path, hunks, picks, items) do
    if Path.extname(path) in [".ex", ".exs"] and Enum.all?(hunks, &(picks[&1.n] == :both)) do
      {:ok, {base, ours, theirs}} = Conflicts.stages(top, path)
      merged(MergeByFunction.merge(base, ours, theirs), hunks, items, picks)
    else
      {text, open} = build(items, picks)
      {:ok, text, open, %{}}
    end
  end

  defp merged({:ok, m}, _hunks, _items, _picks),
    do: {:ok, m.text, [], %{merged_by: "function", ours: m.ours, theirs: m.theirs}}

  defp merged({:error, {:both_changed, names}}, hunks, _items, _picks) do
    at = for h <- hunks, h.in in names or h[:in_theirs] in names, do: h.n

    {:error,
     "both sides changed #{Enum.join(names, ", ")}: resolve " <>
       hunk_list(at) <> " with text, ours or theirs, and the rest with both"}
  end

  defp merged(:unparsed, _hunks, items, picks) do
    {text, open} = build(items, picks)

    {:ok, text, open,
     %{
       merged_by: "text",
       why:
         "not merged by function: a side does not parse, a function's clauses are apart, " <>
           "or theirs changed lines outside every function"
     }}
  end

  defp hunk_list([]), do: "their hunks"
  defp hunk_list([n]), do: "hunk #{n}"
  defp hunk_list(ns), do: "hunks " <> Enum.join(ns, ", ")

  defp finish(top, path, op, {text, open, said}, picks, opts) do
    abs = Path.join(top, path)
    resolved = picks |> Map.keys() |> Enum.sort()
    {:ok, memory} = memory(top, path)

    if open == [] do
      with {:ok, write} <- Menard.write(abs, text, did: "resolve #{path}"),
           {:ok, _} <- failed(Git.git(top, ["add", "--", path])) do
        File.rm(elem(memory, 0))

        reply =
          Map.merge(%{file: path, resolved: resolved, open: [], staged: true, stages: write.stages}, said)

        continue(top, op, reply, opts[:continue])
      end
    else
      File.write!(abs, text)
      remember(memory, picks)
      {:ok, %{file: path, resolved: resolved, open: open, staged: false}}
    end
  end

  # The picks of earlier calls on this file: each call builds from the stages, so a hunk picked
  # last time would come back as markers. Kept in the git dir, tied to the stages' content, so
  # the next stop of a rebase on the same path starts empty.
  defp memory(top, path) do
    with {:ok, out} <- failed(Git.git(top, ["rev-parse", "--git-path", "menard-resolve"])),
         {:ok, texts} <- failed(Conflicts.stages(top, path)) do
      name = :crypto.hash(:sha256, path) |> Base.encode16(case: :lower)
      print = :crypto.hash(:sha256, :erlang.term_to_binary(texts))
      {:ok, {Path.join(Path.expand(String.trim(out), top), name), print}}
    end
  end

  defp recalled({file, print}) do
    with {:ok, bytes} <- File.read(file),
         {^print, picks} <- :erlang.binary_to_term(bytes, [:safe]) do
      picks
    else
      _ -> %{}
    end
  end

  defp remember({file, print}, picks) do
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, :erlang.term_to_binary({print, picks}))
  end

  defp continue(_top, _op, reply, false), do: {:ok, reply}

  defp continue(top, op, reply, _continue) do
    with {:ok, state} <- failed(Conflicts.read(top)) do
      case state.files do
        [] -> compile_and_continue(top, op, reply)
        files -> {:ok, Map.put(reply, :unmerged, Enum.map(files, & &1.path))}
      end
    end
  end

  defp compile_and_continue(top, op, reply) do
    case compile(top) do
      {:red, run} -> {:ok, Map.merge(reply, %{compile: run, continued: false})}
      {:green, said} -> continue_op(top, op, Map.put(reply, :compile, said))
    end
  end

  defp compile(top) do
    if File.regular?(Path.join(top, "mix.exs")) do
      case Menard.Run.result(top, "compile", []) do
        %{ok: true} = run -> {:green, run}
        run -> {:red, run}
      end
    else
      {:green, "skipped"}
    end
  end

  defp continue_op(top, op, reply) do
    verb = Map.fetch!(@continues, op)
    result = Git.git(top, [verb, "--continue"])

    with {:ok, state} <- failed(Conflicts.read(top)) do
      case {state, result} do
        {%{op: "none"}, _} ->
          {:ok, head} = Git.git(top, ["rev-parse", "HEAD"])
          reply = Map.merge(reply, %{continued: true, done: true, head: String.trim(head)})

          {:ok,
           if(Chain.in_progress?(top), do: Map.put(reply, :next, "menard git chain --continue"), else: reply)}

        {%{files: [_ | _]}, _} ->
          {:ok, Map.merge(reply, %{continued: true, done: false, conflicts: state})}

        {_, {:error, %{out: out}}} ->
          {:error, "git #{verb} --continue: " <> String.trim(out)}

        {_, {:ok, _}} ->
          {:ok, Map.merge(reply, %{continued: true, done: false, conflicts: state})}
      end
    end
  end

  defp with_all(picks, nil, _hunks), do: picks

  defp with_all(picks, all, hunks),
    do: Enum.reduce(hunks, picks, fn %{n: n}, acc -> Map.put_new(acc, n, all) end)

  defp all(nil), do: {:ok, nil}
  defp all(side) when side in @takes, do: {:ok, String.to_existing_atom(side)}
  defp all(other), do: {:error, "--all takes ours, theirs or both, got #{inspect(other)}"}

  defp known(picks, hunks) do
    have = Enum.map(hunks, & &1.n)

    case Enum.reject(Map.keys(picks), &(&1 in have)) do
      [] -> :ok
      [n | _] -> {:error, "no hunk #{n}: this file has #{length(have)} (#{Enum.join(have, ", ")})"}
    end
  end

  defp locate(%{files: files}, file, dir, top) do
    wanted = [file, Path.relative_to(Path.expand(file, dir), top)]

    case Enum.find(files, &(&1.path in wanted)) do
      %{path: path, hunks: hunks} -> {:ok, path, hunks}
      %{path: path, kind: kind} -> {:error, "#{path} is #{kind}: it has no hunks to resolve"}
      nil -> {:error, "#{file} is not conflicted: " <> unmerged(files)}
    end
  end

  defp unmerged([]), do: "no file is"
  defp unmerged(files), do: "the conflicted files are " <> Enum.map_join(files, ", ", & &1.path)

  defp top(dir) do
    with {:ok, out} <- failed(Git.git(dir, ["rev-parse", "--show-toplevel"])), do: {:ok, String.trim(out)}
  end

  defp failed({:error, %{out: out}}), do: {:error, "git: " <> String.trim(out)}
  defp failed(:binary), do: {:error, "the file is binary: it has no hunks to resolve"}
  defp failed(ok), do: ok

  defp picks(entries) do
    Enum.reduce_while(List.wrap(entries), {:ok, %{}}, fn entry, {:ok, acc} ->
      with {:ok, n, take} <- pick(entry),
           :ok <- unnamed(acc, n) do
        {:cont, {:ok, Map.put(acc, n, take)}}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp unnamed(picks, n),
    do: if(is_map_key(picks, n), do: {:error, "hunk #{n} is named twice"}, else: :ok)

  defp pick("{" <> _ = json) do
    case JSON.decode(json) do
      {:ok, %{} = entry} -> pick(entry)
      _ -> {:error, "a hunk in braces is a JSON object, got #{inspect(json)}"}
    end
  end

  defp pick(text) when is_binary(text) do
    case Regex.run(~r/^(\d+)=(ours|theirs|both)$/, text) do
      [_, n, take] -> {:ok, String.to_integer(n), String.to_existing_atom(take)}
      _ -> {:error, "a hunk is N=ours, N=theirs or N=both (or a JSON object for text), got #{inspect(text)}"}
    end
  end

  defp pick(%{} = entry) do
    entry = Map.new(entry, fn {key, value} -> {to_string(key), value} end)

    with {:ok, n} <- number(entry["n"]), {:ok, take} <- named_take(n, entry), do: {:ok, n, take}
  end

  defp named_take(_n, %{"take" => take}) when take in @takes, do: {:ok, String.to_existing_atom(take)}
  defp named_take(_n, %{"take" => "text", "text" => text}) when is_binary(text), do: {:ok, {:text, text}}
  defp named_take(n, _entry), do: {:error, "hunk #{n} needs `take`: ours, theirs, both, or text with `text`"}

  defp number(n) when is_integer(n) and n > 0, do: {:ok, n}

  defp number(n) when is_binary(n) do
    case Integer.parse(n) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> {:error, "a hunk's `n` is its number from 1, got #{inspect(n)}"}
    end
  end

  defp number(n), do: {:error, "a hunk's `n` is its number from 1, got #{inspect(n)}"}
end
