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
  alias Menard.Git.Chain
  alias Menard.Git.Conflicts
  alias Menard.Git.Resolve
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
      cli: %{
        shapes: [
          {"diff", [:a, :b]},
          {"conflicts", []},
          {"resolve", [:file, {:rest, :hunks}]},
          {"resolve", [:file]},
          {"chain", [{:rest, :branches}]},
          {"chain", []}
        ],
        text: &__MODULE__.text/2
      },
      doc: """
      `diff --range` (`a` the old and `b` the new version of a branch, each `BASE..TIP` or one rev,
      read as `merge-base(rev, base)..rev` with `base` default `main`): the two versions compared
      commit by commit. The counts `same`, `changed`, `dropped` and `added` lead; `commits` lists
      each commit's `state`, `subject`, `sha`s, and for `changed` the `functions` (and `hunks` of
      a file that does not parse) its two patches touch differently. `commits` is not in branch
      order: `dropped` first, then `same`, `changed` and `added`, each oldest first.

      `diff` (with `a` and `b`, two revs, and `dir` for another checkout): what changed between them
      by function. Each changed file answers its `status` and, for Elixir (`Module.name/arity`) and
      Zig (`pub fn name`), the `functions` `added`, `removed` and `changed`; any other file, or one
      that does not parse (`unparsed: true`), answers its `hunks`: `start` in `a`, and the lines
      `removed` and `added`. A renamed file names its `from`.

      `conflicts` (with `dir`): the rebase, merge, cherry-pick, am or revert in progress as `op`
      (`none` when nothing is), the `commit` it applies (an am has none) and a rebase's `step: [n, of]`. Each unmerged `file`
      answers its `hunks`: `n`, `line` of its first marker, the `ours`, `base` and `theirs` lines,
      and `in`, the function on the ours side (`in_theirs` when that differs). A delete/modify,
      add/add or binary file answers its `kind` and no hunks.

      `resolve` (with `file`, and `hunks`, each `{n, take}` where `take` is `ours`, `theirs`, `both`
      or `text` with its `text`; or `all` for `ours`, `theirs` or `both` on every hunk not named): builds the
      file from the re-merge with each hunk replaced by its pick and writes it as `write` does (a
      result that does not parse is refused, nothing written). A hunk not named keeps its markers and
      is `open`; picks of earlier calls on the file are kept, so hunks may be named over several
      calls. With none left the file is staged; once no file is left the project is compiled
      (`compile: "skipped"` with no mix.exs) and, green, the operation continues with its own verb:
      `done: true` with the new `head`, or the next stop's `conflicts`. Red, `compile` holds the
      failures and nothing continues. `continue: false` stops before compiling and continuing. On
      the CLI a hunk is `N=ours`, `N=theirs`, `N=both`, or a JSON object for `text`. An Elixir file
      with every hunk `both` is merged by function from base, ours and theirs: each side's changed
      and added functions are kept (`merged_by: "function"`, naming the `ours` and `theirs` taken),
      a function both changed is refused with its hunks named, and a file that will not split into
      functions falls back to lines (`merged_by: "text"`, with `why`).

      `chain` (with `branches`, a stack's branches bottom first, and `onto`, default `main`): rebases
      each in turn onto the one below's new tip (the first onto `onto`), in its own worktree or a
      temporary one, keeping only its own commits: those after the latest of its merge-base with
      `onto` and the old tips below it. A dirty worktree or a chain already in progress is refused.
      Done, each branch answers its `old` and `new` tip, `commits` and `unchanged`, with `chain_ok`.
      A conflict stops it: the branches done, and the `stopped` branch's `worktree` and `conflicts`.
      `resolve` there (its done reply says `next`), then `continue: true` goes on; `abort: true` puts
      every branch back to its old tip.
      """,
      fields: [
        {:verb, :enum, [values: ["diff", "conflicts", "resolve", "chain"]]},
        {:a, :string, []},
        {:b, :string, []},
        {:dir, :string, []},
        {:range, :boolean, []},
        {:base, :string, []},
        {:file, :string, []},
        {:hunks, {:list, %{n: {:required, :integer}, take: {:required, :string}, text: :string}}, []},
        {:all, :string, []},
        {:continue, :boolean, []},
        {:branches, {:list, :string}, []},
        {:onto, :string, []},
        {:abort, :boolean, []},
        {:json, :boolean, []}
      ]
    }
  end

  @spec run(Menard.Verbs.params()) :: Menard.Verbs.result()
  def run(%{verb: "diff", range: true} = p) do
    with :ok <- need(p, [:a, :b], "git diff --range"),
         :ok <- rev(p.a),
         :ok <- rev(p.b),
         :ok <- rev(p[:base] || "main"),
         {:ok, dir} <- dir(p),
         {:ok, old} <- side(dir, p.a, p[:base] || "main"),
         {:ok, new} <- side(dir, p.b, p[:base] || "main") do
      {:ok, range_reply(dir, old, new)}
    end
  end

  def run(%{verb: "diff"} = p) do
    with :ok <- need(p, [:a, :b], "git diff"),
         :ok <- rev(p.a),
         :ok <- rev(p.b),
         {:ok, dir} <- dir(p),
         {:ok, changes} <- git(Git.changed_files(dir, p.a, p.b)) do
      {:ok, %{files: changes |> Enum.map(&file(dir, p.a, p.b, &1)) |> Enum.sort_by(& &1.path)}}
    end
  end

  def run(%{verb: "conflicts"} = p) do
    with {:ok, dir} <- dir(p), do: git(Conflicts.read(dir))
  end

  def run(%{verb: "resolve"} = p) do
    with :ok <- need(p, [:file], "git resolve"),
         {:ok, dir} <- dir(p) do
      Resolve.run(dir, p.file, p[:hunks] || [], all: p[:all], continue: p[:continue])
    end
  end

  def run(%{verb: "chain"} = p) do
    with {:ok, dir} <- dir(p) do
      case p do
        %{abort: true} -> Chain.abort(dir)
        %{continue: true} -> Chain.continue(dir)
        _ -> Chain.start(dir, p[:branches] || [], p[:onto] || "main")
      end
    end
  end

  def run(%{verb: verb}), do: {:error, "git has no verb #{inspect(verb)}: diff, conflicts, resolve, chain"}
  def run(p), do: run(Map.put(p, :verb, "diff"))

  @doc "What the CLI prints without `--json`: each file, then its functions as `+`, `-` and `~` lines."
  @spec text(map(), Menard.Verbs.params()) :: String.t()
  def text(%{op: op} = reply, _params) do
    head = if reply[:commit], do: " #{String.slice(reply.commit.sha, 0, 8)} #{reply.commit.subject}", else: ""
    step = if reply[:step], do: " (#{Enum.join(reply.step, "/")})", else: ""
    Enum.join(["#{op}#{step}#{head}" | Enum.flat_map(reply.files, &conflict_lines/1)], "\n")
  end

  def text(%{files: files}, _params), do: files |> Enum.flat_map(&file_lines/1) |> Enum.join("\n")

  def text(%{commits: commits} = reply, _params) do
    counts = "same #{reply.same}, changed #{reply.changed}, dropped #{reply.dropped}, added #{reply.added}"
    order = %{"dropped" => 0, "changed" => 1, "added" => 2, "same" => 3}

    lines =
      commits
      |> Enum.sort_by(&order[&1.state])
      |> Enum.reject(&(&1.state == "same"))
      |> Enum.flat_map(fn c ->
        ["#{c.state} #{String.slice(c[:old] || c.new, 0, 8)} #{c.subject}"] ++
          Enum.map(c[:functions] || [], &"  ~ #{&1}") ++
          Enum.map(c[:hunks] || [], &"  @ #{&1.path}")
      end)

    Enum.join([counts | lines], "\n")
  end

  def text(reply, _params), do: Menard.encode(reply)

  defp conflict_lines(%{path: path, kind: kind}), do: ["#{path}  (#{kind})"]

  defp conflict_lines(%{path: path, hunks: hunks}) do
    [path | for(h <- hunks, do: "  ##{h.n}#{if h.line, do: " line #{h.line}"}#{if h.in, do: " in " <> h.in}")]
  end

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

  defp side(dir, spec, base) do
    range =
      if String.contains?(spec, "..") do
        {:ok, spec}
      else
        with {:ok, mb} <- git(Git.merge_base(dir, spec, base)), do: {:ok, mb <> ".." <> spec}
      end

    with {:ok, range} <- range, do: git(Git.commits(dir, range))
  end

  defp range_reply(dir, old, new) do
    {pairs, old_left, new_left} = pair(old, new)

    commits =
      Enum.map(old_left, &%{state: "dropped", subject: &1.subject, old: &1.sha}) ++
        Enum.map(pairs, &pair_entry(dir, &1)) ++
        Enum.map(new_left, &%{state: "added", subject: &1.subject, new: &1.sha})

    count = fn state -> Enum.count(commits, &(&1.state == state)) end

    %{
      same: count.("same"),
      changed: count.("changed"),
      dropped: count.("dropped"),
      added: count.("added"),
      commits: commits
    }
  end

  # {[{old, new, :same | :changed}], old left over, new left over}: equal patch-ids first, then
  # equal subjects, each taking the first still unpaired commit of the other side
  defp pair(old, new) do
    {same, old, new} = take_pairs(old, new, :same, & &1.patch_id)
    {changed, old, new} = take_pairs(old, new, :changed, & &1.subject)
    {same ++ changed, old, new}
  end

  defp take_pairs(old, new, kind, key) do
    Enum.reduce(old, {[], [], new}, fn o, {pairs, left, new_left} ->
      case match_index(new_left, key, o) do
        nil -> {pairs, left ++ [o], new_left}
        i -> {pairs ++ [{o, Enum.at(new_left, i), kind}], left, List.delete_at(new_left, i)}
      end
    end)
  end

  defp match_index(commits, key, o) do
    case key.(o) do
      nil -> nil
      k -> Enum.find_index(commits, &(key.(&1) == k))
    end
  end

  defp pair_entry(_dir, {o, n, :same}), do: %{state: "same", subject: n.subject, old: o.sha, new: n.sha}

  defp pair_entry(dir, {o, n, :changed}) do
    {old_fns, old_hunks} = touched(dir, o.sha)
    {new_fns, new_hunks} = touched(dir, n.sha)

    functions =
      for k <- Enum.uniq(Map.keys(old_fns) ++ Map.keys(new_fns)),
          Map.fetch(old_fns, k) != Map.fetch(new_fns, k),
          do: k

    hunks = for {path, h} <- new_hunks, old_hunks[path] != h, do: %{path: path}
    hunks = hunks ++ for {path, _} <- old_hunks, not Map.has_key?(new_hunks, path), do: %{path: path}

    entry = %{state: "changed", subject: n.subject, old: o.sha, new: n.sha, functions: Enum.sort(functions)}
    if hunks == [], do: entry, else: Map.put(entry, :hunks, Enum.sort_by(hunks, & &1.path))
  end

  # what one commit's own patch touches: {"path Mod.fun/1" => text after, "path" => hunks of a
  # file with no functions to name}
  defp touched(dir, sha) do
    parent = Git.parent(dir, sha)

    case Git.changed_files(dir, parent, sha) do
      {:ok, changes} ->
        Enum.reduce(changes, {%{}, %{}}, &touch(dir, parent, sha, &1, &2))

      {:error, _} ->
        {%{}, %{}}
    end
  end

  defp touch(dir, parent, sha, change, {fns, hunks}) do
    case file_info(dir, parent, sha, change) do
      {%{functions: f, path: path}, after_defs} ->
        keys = f.added ++ f.removed ++ f.changed
        {Enum.reduce(keys, fns, &Map.put(&2, "#{path} #{&1}", after_defs[&1])), hunks}

      {%{hunks: _, path: path} = info, _} ->
        from = info[:from] || path
        {fns, Map.put(hunks, path, Diff.hunks(blob(dir, parent, from), blob(dir, sha, path)))}
    end
  end

  defp rev("-" <> _ = rev), do: {:error, "#{inspect(rev)} is not a rev: it starts with a dash"}
  defp rev(_rev), do: :ok

  defp dir(%{dir: <<_::binary>> = dir} = p), do: resolve(dir, p)
  defp dir(p), do: {:ok, p[:root] || Menard.caller_dir()}

  defp git({:ok, _} = ok), do: ok
  defp git({:error, %{out: out}}), do: {:error, "git: " <> String.trim(out)}

  defp file(dir, a, b, change), do: dir |> file_info(a, b, change) |> elem(0)

  defp file_info(dir, a, b, %{status: status, path: path, from: from}) do
    before_path = from || path
    old = blob(dir, a, before_path)
    new = blob(dir, b, path)

    base = %{path: path, status: Map.fetch!(@status, status)}
    base = if from, do: Map.put(base, :from, from), else: base

    case functions(path, old, new) do
      {:ok, %{added: [], removed: [], changed: []}, _} -> {Map.put(base, :hunks, hunks(old, new)), %{}}
      {:ok, fns, after_defs} -> {Map.put(base, :functions, fns), after_defs}
      :unparsed -> {base |> Map.put(:unparsed, true) |> Map.put(:hunks, hunks(old, new)), %{}}
      :plain -> {Map.put(base, :hunks, hunks(old, new)), %{}}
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
       }, after_defs}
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
