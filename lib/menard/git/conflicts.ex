defmodule Menard.Git.Conflicts do
  @moduledoc """
  The conflicts of a rebase, merge or cherry-pick in progress, as data. What is in progress comes
  from the checkout's own git dir (so a linked worktree reads its own); the hunks of a file come
  from re-merging its three index stages with `git merge-file --diff3`, never from the markers in
  the working file, which the user's `merge.conflictStyle` changes.
  """

  alias Menard.Git
  alias Menard.Verbs.Outline
  alias Menard.ZigOutline

  @kinds %{[1, 3] => "deleted_by_us", [1, 2] => "deleted_by_them", [2, 3] => "both_added"}
  @heads %{"rebase" => "REBASE_HEAD", "merge" => "MERGE_HEAD", "cherry_pick" => "CHERRY_PICK_HEAD"}

  @doc """
  What is in progress in `dir` and each unmerged file: `op` (`rebase`, `merge`, `cherry_pick` or
  `none`), the `commit` being applied, a rebase's `step: [n, of]`, and `files`. A file with all
  three stages answers its `hunks` (`n`, `line` of its first marker in the working file, `ours`,
  `base`, `theirs`, and `in`, the function on the ours side, with `in_theirs` when that differs);
  a delete/modify or add/add file answers its `kind` instead, and so does a binary one.
  """
  @spec read(String.t()) :: {:ok, map()} | {:error, %{status: integer(), out: String.t()}}
  def read(dir) do
    with {:ok, op} <- operation(dir) do
      case op do
        "none" -> {:ok, %{op: "none", files: []}}
        _ -> in_progress(dir, op)
      end
    end
  end

  defp in_progress(dir, op) do
    with {:ok, out} <- Git.git(dir, ["ls-files", "-u", "-z"]) do
      files =
        out
        |> unmerged()
        |> Enum.map(fn {path, stages} -> file(dir, path, stages) end)
        |> Enum.sort_by(& &1.path)

      {:ok, %{op: op, files: files} |> put_commit(dir, op) |> put_step(dir, op)}
    end
  end

  defp operation(dir) do
    with {:ok, rebase_merge} <- git_path(dir, "rebase-merge"),
         {:ok, rebase_apply} <- git_path(dir, "rebase-apply"),
         {:ok, merge_head} <- git_path(dir, "MERGE_HEAD"),
         {:ok, pick_head} <- git_path(dir, "CHERRY_PICK_HEAD") do
      cond do
        File.dir?(rebase_merge) or File.dir?(rebase_apply) -> {:ok, "rebase"}
        File.exists?(merge_head) -> {:ok, "merge"}
        File.exists?(pick_head) -> {:ok, "cherry_pick"}
        true -> {:ok, "none"}
      end
    end
  end

  defp git_path(dir, name) do
    with {:ok, out} <- Git.git(dir, ["rev-parse", "--git-path", name]),
         do: {:ok, Path.expand(String.trim(out), dir)}
  end

  defp put_commit(reply, dir, op) do
    with {:ok, sha} <- Git.git(dir, ["rev-parse", "--verify", "-q", Map.fetch!(@heads, op)]),
         sha = String.trim(sha),
         {:ok, subject} <- Git.git(dir, ["log", "-1", "--format=%s", sha]) do
      Map.put(reply, :commit, %{sha: sha, subject: String.trim(subject)})
    else
      _ -> reply
    end
  end

  defp put_step(reply, dir, "rebase") do
    steps =
      for {done, last} <- [
            {"rebase-merge/msgnum", "rebase-merge/end"},
            {"rebase-apply/next", "rebase-apply/last"}
          ],
          {:ok, n} <- [number(dir, done)],
          {:ok, of} <- [number(dir, last)],
          do: [n, of]

    case steps do
      [step | _] -> Map.put(reply, :step, step)
      [] -> reply
    end
  end

  defp put_step(reply, _dir, _op), do: reply

  defp number(dir, name) do
    with {:ok, path} <- git_path(dir, name),
         {:ok, text} <- File.read(path),
         {n, _} <- Integer.parse(String.trim(text)) do
      {:ok, n}
    else
      _ -> :error
    end
  end

  # "MODE SHA STAGE\tPATH" entries: path => the stages it has, sorted
  defp unmerged(out) do
    out
    |> String.split("\0", trim: true)
    |> Enum.map(fn entry ->
      [meta, path] = String.split(entry, "\t", parts: 2)
      [_mode, _sha, stage] = String.split(meta, " ")
      {path, String.to_integer(stage)}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {path, stages} -> {path, Enum.sort(stages)} end)
  end

  defp file(dir, path, stages) do
    case Map.fetch(@kinds, stages) do
      {:ok, kind} -> %{path: path, kind: kind}
      :error -> three_way(dir, path)
    end
  end

  defp three_way(dir, path) do
    texts = for stage <- 1..3, do: stage_text(dir, stage, path)

    if Enum.any?(texts, &String.contains?(&1, "\0")),
      do: %{path: path, kind: "binary"},
      else: %{path: path, hunks: hunks(dir, path, List.to_tuple(texts))}
  end

  defp stage_text(dir, stage, path) do
    case Git.blob(dir, ":#{stage}", path) do
      {:ok, text} -> text
      :missing -> ""
    end
  end

  defp hunks(dir, path, {base, ours, theirs}) do
    parsed = base |> merge_file(ours, theirs) |> parse()
    markers = marker_lines(dir, path)
    # git coalesces conflicts a few lines apart in the working file, so past a mismatch the markers
    # cannot be matched to hunks by order
    markers = if length(markers) == length(parsed), do: markers, else: []

    parsed
    |> Enum.with_index(1)
    |> Enum.map(fn {h, n} ->
      in_ours = enclosing(path, ours, h.ours_at)
      in_theirs = enclosing(path, theirs, h.theirs_at)

      hunk = %{n: n, line: Enum.at(markers, n - 1), ours: h.ours, base: h.base, theirs: h.theirs, in: in_ours}
      if in_theirs == in_ours, do: hunk, else: Map.put(hunk, :in_theirs, in_theirs)
    end)
  end

  defp merge_file(base, ours, theirs) do
    tmp =
      Path.join(System.tmp_dir!(), "menard-conflicts-#{System.pid()}-#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp)

    try do
      [o, b, t] =
        for {name, text} <- [{"ours", ours}, {"base", base}, {"theirs", theirs}] do
          File.write!(Path.join(tmp, name), text)
          Path.join(tmp, name)
        end

      # the exit status is the number of conflicts, so a conflicted merge is not a failure here
      case Git.git(tmp, [
             "merge-file",
             "-p",
             "-q",
             "--diff3",
             "-L",
             "ours",
             "-L",
             "base",
             "-L",
             "theirs",
             o,
             b,
             t
           ]) do
        {:ok, out} -> out
        {:error, %{status: status, out: out}} when status in 1..127 -> out
      end
    after
      File.rm_rf!(tmp)
    end
  end

  # the first line of each conflict as the working file shows it, in order
  defp marker_lines(dir, path) do
    case File.read(Path.join(dir, path)) do
      {:ok, text} ->
        for {line, n} <- text |> String.split("\n") |> Enum.with_index(1),
            String.starts_with?(line, "<<<<<<< "),
            do: n

      {:error, _} ->
        []
    end
  end

  # merge-file's own output: each conflict's three sides, and where its sides start in the ours
  # and theirs texts (a line outside a conflict is a line of both)
  defp parse(merged) do
    lines = String.split(merged, "\n")
    lines = if List.last(lines) == "", do: Enum.drop(lines, -1), else: lines
    walk(lines, 1, 1, [])
  end

  defp walk([], _o, _t, acc), do: Enum.reverse(acc)

  defp walk(["<<<<<<< ours" | rest], o, t, acc) do
    {ours, [_ | rest]} = Enum.split_while(rest, &(&1 != "||||||| base"))
    {base, [_ | rest]} = Enum.split_while(rest, &(&1 != "======="))
    {theirs, [_ | rest]} = Enum.split_while(rest, &(&1 != ">>>>>>> theirs"))
    hunk = %{ours: ours, base: base, theirs: theirs, ours_at: o, theirs_at: t}
    walk(rest, o + length(ours), t + length(theirs), [hunk | acc])
  end

  defp walk([_ | rest], o, t, acc), do: walk(rest, o + 1, t + 1, acc)

  defp enclosing(path, source, line) do
    case Path.extname(path) do
      ext when ext in [".ex", ".exs"] ->
        Outline.enclosing(source, line)

      ".zig" ->
        case ZigOutline.at(source, line) do
          {:ok, %{label: label}} -> label
          {:error, _} -> nil
        end

      _ ->
        nil
    end
  end
end
