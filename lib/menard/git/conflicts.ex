defmodule Menard.Git.Conflicts do
  @moduledoc """
  The conflicts of a rebase, merge, cherry-pick, am or revert in progress, as data. What is in progress comes
  from the checkout's own git dir (so a linked worktree reads its own); the hunks of a file come
  from re-merging its three index stages with `git merge-file --diff3`, never from the markers in
  the working file, which the user's `merge.conflictStyle` changes.
  """

  alias Menard.Git
  alias Menard.Verbs.Outline
  alias Menard.ZigOutline

  @kinds %{[1, 3] => "deleted_by_us", [1, 2] => "deleted_by_them", [2, 3] => "both_added"}
  @heads %{
    "rebase" => "REBASE_HEAD",
    "merge" => "MERGE_HEAD",
    "cherry_pick" => "CHERRY_PICK_HEAD",
    "revert" => "REVERT_HEAD"
  }

  @doc """
  What is in progress in `dir` and each unmerged file: `op` (`rebase`, `merge`, `cherry_pick`, `am`,
  `revert` or `none`), the `commit` being applied (an am has none), a rebase's `step: [n, of]`, and `files`. A file with all
  three stages answers its `hunks` (`n`, `line` of its first marker in the working file, `ours`,
  `base`, `theirs`, and `in`, the function on the ours side, with `in_theirs` when that differs);
  a delete/modify or add/add file answers its `kind` instead, and so does a binary one.
  """
  @spec read(String.t()) :: {:ok, map()} | {:error, %{status: integer(), out: String.t()}}
  def read(dir) do
    with {:ok, top} <- Git.git(dir, ["rev-parse", "--show-toplevel"]),
         top = String.trim(top),
         {:ok, op} <- operation(top) do
      case op do
        "none" -> {:ok, %{op: "none", files: []}}
        _ -> in_progress(top, op)
      end
    end
  end

  @doc """
  The index stages of `path` in the checkout at `dir` (its top): `{base, ours, theirs}`, or `:binary`.
  """
  @spec stages(String.t(), String.t()) :: {:ok, {String.t(), String.t(), String.t()}} | :binary
  def stages(dir, path) do
    texts = for stage <- 1..3, do: stage_text(dir, stage, path)
    if Enum.any?(texts, &String.contains?(&1, "\0")), do: :binary, else: {:ok, List.to_tuple(texts)}
  end

  @doc """
  The diff3 re-merge of `path`'s three stages as items in file order: `{:line, text}` for a line the
  merge settled, `{:hunk, hunk}` for a conflict (`ours`, `base`, `theirs` as line lists), the
  hunks in the order `read/1` numbers them. The file's end is its last line `""` when it ends in a newline.
  """
  @spec merged(String.t(), String.t()) ::
          {:ok, [{:line, String.t()} | {:hunk, map()}]}
          | :binary
          | {:error, %{status: integer(), out: String.t()}}
  def merged(dir, path) do
    with {:ok, {base, ours, theirs}} <- stages(dir, path),
         {:ok, text} <- merge_file(base, ours, theirs) do
      {:ok, items(text)}
    end
  end

  # `dir` is the work tree's top: `ls-files` lists only what is under where it runs
  defp in_progress(dir, op) do
    with {:ok, out} <- Git.git(dir, ["ls-files", "-u", "-z"]),
         {:ok, files} <- files(dir, unmerged(out)) do
      {:ok, %{op: op, files: Enum.sort_by(files, & &1.path)} |> put_commit(dir, op) |> put_step(dir, op)}
    end
  end

  defp files(dir, unmerged) do
    Enum.reduce_while(unmerged, {:ok, []}, fn {path, stages}, {:ok, acc} ->
      case file(dir, path, stages) do
        {:ok, file} -> {:cont, {:ok, [file | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp operation(dir) do
    with {:ok, rebase_merge} <- git_path(dir, "rebase-merge"),
         {:ok, rebase_apply} <- git_path(dir, "rebase-apply"),
         {:ok, merge_head} <- git_path(dir, "MERGE_HEAD"),
         {:ok, pick_head} <- git_path(dir, "CHERRY_PICK_HEAD"),
         {:ok, revert_head} <- git_path(dir, "REVERT_HEAD") do
      cond do
        File.dir?(rebase_merge) -> {:ok, "rebase"}
        File.exists?(Path.join(rebase_apply, "applying")) -> {:ok, "am"}
        File.dir?(rebase_apply) -> {:ok, "rebase"}
        File.exists?(merge_head) -> {:ok, "merge"}
        File.exists?(pick_head) -> {:ok, "cherry_pick"}
        File.exists?(revert_head) -> {:ok, "revert"}
        true -> {:ok, "none"}
      end
    end
  end

  defp git_path(dir, name) do
    with {:ok, out} <- Git.git(dir, ["rev-parse", "--git-path", name]),
         do: {:ok, Path.expand(String.trim(out), dir)}
  end

  defp put_commit(reply, dir, op) do
    with head when is_binary(head) <- @heads[op],
         {:ok, sha} <- Git.git(dir, ["rev-parse", "--verify", "-q", head]),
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
      {:ok, kind} -> {:ok, %{path: path, kind: kind}}
      :error -> three_way(dir, path)
    end
  end

  defp three_way(dir, path) do
    case stages(dir, path) do
      :binary ->
        {:ok, %{path: path, kind: "binary"}}

      {:ok, texts} ->
        with {:ok, hunks} <- hunks(dir, path, texts), do: {:ok, %{path: path, hunks: hunks}}
    end
  end

  defp stage_text(dir, stage, path) do
    case Git.blob(dir, ":#{stage}", path) do
      {:ok, text} -> text
      :missing -> ""
    end
  end

  defp hunks(dir, path, {base, ours, theirs}) do
    with {:ok, merged} <- merge_file(base, ours, theirs) do
      parsed = for {:hunk, h} <- items(merged), do: h
      markers = marker_lines(dir, path)
      # git coalesces conflicts a few lines apart in the working file, so past a mismatch the markers
      # cannot be matched to hunks by order
      markers = if length(markers) == length(parsed), do: markers, else: []

      hunks =
        parsed
        |> Enum.with_index(1)
        |> Enum.map(fn {h, n} -> hunk(path, {ours, theirs}, h, n, Enum.at(markers, n - 1)) end)

      {:ok, hunks}
    end
  end

  defp hunk(path, {ours, theirs}, h, n, line) do
    in_ours = enclosing(path, ours, h.ours_at)
    in_theirs = enclosing(path, theirs, h.theirs_at)
    hunk = %{n: n, line: line, ours: h.ours, base: h.base, theirs: h.theirs, in: in_ours}
    if in_theirs == in_ours, do: hunk, else: Map.put(hunk, :in_theirs, in_theirs)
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
        {:ok, out} -> {:ok, out}
        {:error, %{status: status, out: out}} when status in 1..127 -> {:ok, out}
        {:error, _} = error -> error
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
  defp items(merged), do: merged |> String.split("\n") |> walk(1, 1, [])

  defp walk([], _o, _t, acc), do: Enum.reverse(acc)

  defp walk(["<<<<<<< ours" | rest], o, t, acc) do
    {ours, [_ | rest]} = Enum.split_while(rest, &(&1 != "||||||| base"))
    {base, [_ | rest]} = Enum.split_while(rest, &(&1 != "======="))
    {theirs, [_ | rest]} = Enum.split_while(rest, &(&1 != ">>>>>>> theirs"))
    hunk = %{ours: ours, base: base, theirs: theirs, ours_at: o, theirs_at: t}
    walk(rest, o + length(ours), t + length(theirs), [{:hunk, hunk} | acc])
  end

  defp walk([line | rest], o, t, acc), do: walk(rest, o + 1, t + 1, [{:line, line} | acc])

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
