defmodule Menard.Run.Lint do
  @moduledoc "Credo for the run verbs: whether a project has it and how strictly it gates, its JSON report as failures, and the issues on the lines changed since the last commit."

  require Menard.Tree, as: Tree

  alias Menard.Run

  @doc """
  Credo's findings on the lines changed in `rels` (paths from `dir`), as strict as the project's
  gate, or none where the project has no credo. `run` is `result/3`, or a test's stand-in.
  """
  @spec credo_changed(String.t(), [String.t()], (String.t(), String.t(), [String.t()] -> map())) :: [map()]
  def credo_changed(dir, rels, run \\ &Run.result/3)
  def credo_changed(_dir, [], _run), do: []

  def credo_changed(dir, rels, run) do
    # as strict as the project's gate: at credo's default a strict-only check (AliasUsage) passed
    # every write, and failed the gate
    strict = if credo_strict?(dir), do: ["--strict"], else: []
    if credo?(dir), do: run.(dir, "credo", ["--changed" | rels] ++ strict)[:failures] || [], else: []
  end

  @doc "Whether `dir`'s project gates with `credo --strict`: what a lint of it must match."
  @spec credo_strict?(String.t()) :: boolean()
  def credo_strict?(dir) do
    case File.read(Path.join(dir, "mix.exs")) do
      {:ok, mix} -> mix =~ "credo --strict"
      _ -> false
    end
  end

  # The project lints with credo when it has it: its lock names it, or its deps hold it
  @doc "Whether the project at `dir` has credo: its lock names it, or its deps hold it."
  @spec credo?(String.t()) :: boolean()
  def credo?(dir) do
    File.dir?(Path.join(dir, "deps/credo")) or
      case File.read(Path.join(dir, "mix.lock")) do
        {:ok, lock} -> lock =~ ~s("credo":)
        _ -> false
      end
  end

  @doc "Whether the project at `dir` opted in to zlint, the Zig linter, with a `zlint.json`."
  @spec zlint?(String.t()) :: boolean()
  def zlint?(dir), do: File.regular?(Path.join(dir, "zlint.json"))

  @doc "The diagnostics in `zlint --format json` output (one object a line), as failures."
  @spec zlint_issues(String.t()) :: [Run.issue()]
  def zlint_issues(out) do
    for line <- String.split(out, "\n", trim: true),
        {:ok, %{"code" => code, "message" => message, "source_name" => file} = d} <- [JSON.decode(line)] do
      line_no = get_in(d, ["labels", Access.at(0), "start", "line"]) || 1
      %{kind: "zlint", message: "#{message} (#{code})", at: "#{file}:#{line_no}"}
    end
  end

  # `--format json` prints the report after whatever compiling said first: the object from a line
  # that opens a brace to the end, however it is laid out
  @doc "The issues in `credo --format json` output, as failures, or `:error` where it holds no report."
  @spec credo_issues(String.t()) :: {:ok, [Run.issue()]} | :error
  def credo_issues(out) do
    ~r/^\{/m
    |> Regex.scan(out, return: :index)
    |> Enum.find_value(:error, fn [{at, _}] ->
      case JSON.decode(binary_part(out, at, byte_size(out) - at)) do
        {:ok, %{"issues" => issues}} -> {:ok, Enum.map(issues, &credo_issue/1)}
        _ -> nil
      end
    end)
  end

  # credo prints this as an `info:` line and exits 0: a file it never read passes. Its header ends in
  # "\n" and goes out through IO.puts, so a blank line comes before the numbered list
  @doc "A failure for each file credo's output says it left unparsed in its time limit."
  @spec unparsed(String.t()) :: [Run.issue()]
  def unparsed(out) do
    case Regex.run(~r/not parsed in the time allotted:\s*\n((?:[ \t]*\d+\) [^\n]+\n?)+)/, out) do
      [_, list] ->
        for [_, file] <- Regex.scan(~r/^[ \t]*\d+\) (\S.*?)\s*$/m, list) do
          %{
            kind: "credo",
            at: "#{file}:1",
            message: "credo did not parse this file in its time limit, so it was not checked (Unparsed)"
          }
        end

      nil ->
        []
    end
  end

  # Only what an edit brought: issues on the lines changed since the last commit, every line of a file
  # git does not track yet. Old debt in the file is not the edit's to answer for. Credo anchors a
  # function's complexity or arity on its def line, so a finding there counts a change anywhere in it.
  # Two git calls for every file at once, not two per file: which are tracked, and one diff.
  @doc """
  The `issues` on lines changed since the last commit (with a clean tree, since the branch left
  main) in the repo at `dir`, every one of an
  untracked file, and those on a def line whose function holds a changed line.
  """
  @spec only_changed([Run.issue()], String.t()) :: [Run.issue()]
  def only_changed([], _dir), do: []

  def only_changed(issues, dir) do
    {lines, hunks} = changes(issues, dir)
    # def spans are Elixir's: another language's file (zlint's .zig) is never parsed as Elixir
    elixir = hunks |> Map.keys() |> Enum.filter(&String.ends_with?(&1, [".ex", ".exs"]))
    defs = Map.new(elixir, &{&1, def_spans(Path.join(dir, &1))})

    Enum.filter(issues, fn %{at: at} ->
      [file, line] = split_at(at)
      line = String.to_integer(line)
      changed = lines[file]

      changed == :all or line in changed or
        Enum.any?(get_in(defs, [file, line]) || [], &(&1 in changed))
    end)
  end

  @doc """
  The `issues` whose file the branch changed (as `only_changed/2` reads a change), wherever in the
  file: for a finding about the file as a whole, such as credo leaving it unparsed.
  """
  @spec only_changed_files([Run.issue()], String.t()) :: [Run.issue()]
  def only_changed_files([], _dir), do: []

  def only_changed_files(issues, dir) do
    # a file in the diff is changed even when its hunks only delete lines, and so hold none
    {lines, hunks} = changes(issues, dir)

    Enum.filter(issues, fn %{at: at} ->
      file = at |> split_at() |> hd()
      lines[file] == :all or Map.has_key?(hunks, file)
    end)
  end

  @doc "`FILE:LINE` as `[file, line]`, split at the last colon: a path may hold one."
  @spec split_at(String.t()) :: [String.t()]
  def split_at(at) do
    case Regex.run(~r/^(.+):(\d+)$/, at) do
      [_, file, line] -> [file, line]
      nil -> [at, "0"]
    end
  end

  defp credo_issue(i) do
    %{
      kind: "credo",
      message: "#{i["message"]} (#{i["check"] |> String.split(".") |> List.last()})",
      at: "#{i["filename"]}:#{i["line_no"]}"
    }
  end

  # each def's first line and the lines it spans; none where the file does not parse
  defp def_spans(path) do
    with {:ok, source} <- File.read(path),
         {:ok, ast} <- Code.string_to_quoted(source, token_metadata: true) do
      {_, spans} =
        Macro.prewalk(ast, %{}, fn
          {kind, meta, [_ | _]} = node, acc when Tree.is_def(kind) ->
            {node, Map.put(acc, meta[:line], meta[:line]..last_line(node))}

          node, acc ->
            {node, acc}
        end)

      spans
    else
      _ -> %{}
    end
  end

  defp last_line(node) do
    {_, last} =
      Macro.prewalk(node, 0, fn
        {_, meta, _} = n, acc when is_list(meta) ->
          {n,
           Enum.max([
             acc,
             meta[:line] || 0,
             get_in(meta, [:end, :line]) || 0,
             get_in(meta, [:closing, :line]) || 0
           ])}

        n, acc ->
          {n, acc}
      end)

    last
  end

  # each file's changed lines, from one diff of them all
  defp hunks(diff) do
    for [_, file, body] <- Regex.scan(~r/^\+\+\+ b\/(.+)\n((?:(?!diff --git ).*\n?)*)/m, diff),
        into: %{},
        do: {file, hunk_lines(body)}
  end

  defp hunk_lines(body) do
    # the count's group always matches, empty when a hunk has none (`@@ -2 +2 @@`): an optional group
    # that did not match drops out of scan's list, and the pattern skipped every one-line hunk
    for [_, start, count] <- Regex.scan(~r/^@@ -\S+ \+(\d+),?(\d*) @@/m, body),
        n = if(count == "", do: 1, else: String.to_integer(count)),
        n > 0,
        line <- String.to_integer(start)..(String.to_integer(start) + n - 1),
        into: MapSet.new(),
        do: line
  end

  # A clean tree has nothing uncommitted, so the lines to answer for are the branch's commits: from
  # its merge-base with main. With edits pending, or no main to compare, it is HEAD. An untracked
  # file is not a pending edit here: its lines are all the edit's anyway, whatever the base.
  defp diff_base(git) do
    with {"", 0} <- git.(["status", "--porcelain", "--untracked-files=no"]),
         base when is_binary(base) <- merge_base(git) do
      base
    else
      _ -> "HEAD"
    end
  end

  defp merge_base(git) do
    Enum.find_value(~w(main origin/main master origin/master), fn trunk ->
      case git.(["merge-base", "HEAD", trunk]) do
        {sha, 0} -> String.trim(sha)
        _ -> nil
      end
    end)
  end

  defp changes(issues, dir) do
    files = issues |> Enum.map(&(&1.at |> split_at() |> hd())) |> Enum.uniq()
    # paths as the project names them, whatever its place in the repo, and unquoted
    git = &System.cmd("git", ["-C", dir, "-c", "core.quotePath=false" | &1], stderr_to_stdout: true)
    {tracked, _} = git.(["ls-files", "-z", "--" | files])
    tracked = tracked |> String.split(<<0>>, trim: true) |> MapSet.new()
    # the prefixes and no external differ named, whatever the user's diff.* config says; with no
    # commit to diff against nothing is old, so every line is the edit's
    {diff, status} =
      git.([
        "diff",
        "-U0",
        "--relative",
        "--src-prefix=a/",
        "--dst-prefix=b/",
        "--no-ext-diff",
        diff_base(git),
        "--" | files
      ])

    hunks = hunks(diff)
    old? = fn file -> file in tracked and status == 0 end
    {Map.new(files, &{&1, if(old?.(&1), do: Map.get(hunks, &1, MapSet.new()), else: :all)}), hunks}
  end
end
