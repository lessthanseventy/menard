defmodule Menard.Git do
  @moduledoc """
  The one place menard runs `git` for a verb: a failure is a tagged tuple, never a raise, so a
  verb's `with` stays short. Editors are turned off and the locale fixed, so no call waits on a
  prompt and its output reads the same everywhere.
  """

  @type change :: %{status: String.t(), path: String.t(), from: String.t() | nil}
  @type commit :: %{sha: String.t(), subject: String.t(), patch_id: String.t() | nil}

  @empty_tree "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

  @doc """
  Runs `git ARGS` in `dir`: `{:ok, output}`, or `{:error, %{status, out}}` for a non-zero exit, with
  stderr in `out`. `opts[:env]` adds environment variables.
  """
  @spec git(String.t(), [String.t()], keyword()) ::
          {:ok, String.t()} | {:error, %{status: integer(), out: String.t()}}
  def git(dir, args, opts \\ []) do
    env =
      [{"GIT_EDITOR", "true"}, {"GIT_SEQUENCE_EDITOR", "true"}, {"LC_ALL", "C"}] ++
        Keyword.get(opts, :env, [])

    if File.dir?(dir) do
      case System.cmd("git", args, cd: dir, stderr_to_stdout: true, env: env) do
        {out, 0} -> {:ok, out}
        {out, status} -> {:error, %{status: status, out: out}}
      end
    else
      {:error, %{status: -1, out: "no directory #{dir}"}}
    end
  end

  @doc "The text of `path` at `rev`, or `:missing` when that rev has no such file."
  @spec blob(String.t(), String.t(), String.t()) :: {:ok, String.t()} | :missing
  def blob(dir, rev, path) do
    case git(dir, ["show", rev <> ":" <> path]) do
      {:ok, text} -> {:ok, text}
      {:error, _} -> :missing
    end
  end

  @doc """
  The files that differ between revs `a` and `b`, from `git diff --name-status -z`: `status` is
  `A`, `D`, `M`, `T`, `R` or `C`, and a rename or copy names its `from`.
  """
  @spec changed_files(String.t(), String.t(), String.t()) ::
          {:ok, [change()]} | {:error, %{status: integer(), out: String.t()}}
  def changed_files(dir, a, b) do
    with {:ok, out} <- git(dir, ["diff", "--name-status", "-z", "-M", a, b, "--"]) do
      {:ok, out |> String.split("\0", trim: true) |> parse([])}
    end
  end

  @doc """
  The commits of `range` (`BASE..TIP`), oldest first, merges left out. A commit's `patch_id` is
  `git patch-id --stable` of its patch, equal across a rebase; it is nil for a commit with no
  patch.
  """
  @spec commits(String.t(), String.t()) ::
          {:ok, [commit()]} | {:error, %{status: integer(), out: String.t()}}
  def commits(dir, range) do
    with {:ok, log} <-
           git(dir, ["log", "--reverse", "--no-merges", "--format=%H%x00%s", range, "--"]),
         {:ok, ids} <- patch_ids(dir, range) do
      {:ok,
       for line <- String.split(log, "\n", trim: true),
           [sha, subject] <- [String.split(line, "\0", parts: 2)] do
         %{sha: sha, subject: subject, patch_id: ids[sha]}
       end}
    end
  end

  @doc "The best common ancestor of revs `a` and `b`."
  @spec merge_base(String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, %{status: integer(), out: String.t()}}
  def merge_base(dir, a, b) do
    with {:ok, out} <- git(dir, ["merge-base", a, b]), do: {:ok, String.trim(out)}
  end

  @doc "`sha`'s first parent, or the empty tree for a root commit, so it can be diffed against."
  @spec parent(String.t(), String.t()) :: String.t()
  def parent(dir, sha) do
    case git(dir, ["rev-parse", "--verify", "-q", sha <> "^"]) do
      {:ok, out} -> String.trim(out)
      {:error, _} -> @empty_tree
    end
  end

  defp parse([], acc), do: Enum.reverse(acc)

  defp parse([<<kind, _::binary>>, from, path | rest], acc) when kind in [?R, ?C],
    do: parse(rest, [%{status: <<kind>>, path: path, from: from} | acc])

  defp parse([<<kind, _::binary>>, path | rest], acc),
    do: parse(rest, [%{status: <<kind>>, path: path, from: nil} | acc])

  # sha => patch-id, one pass over the whole range
  defp patch_ids(dir, range) do
    # the user's format.pretty or color.ui would hide the "commit SHA" lines patch-id reads
    script =
      ~s(git log -p --pretty=medium --no-color --no-ext-diff --reverse --no-merges "$1" -- | git patch-id --stable)

    case System.cmd("sh", ["-c", script, "sh", range],
           cd: dir,
           stderr_to_stdout: true,
           env: [{"GIT_EDITOR", "true"}, {"LC_ALL", "C"}]
         ) do
      {out, 0} ->
        {:ok,
         for line <- String.split(out, "\n", trim: true),
             [id, sha] <- [String.split(line, " ")],
             into: %{} do
           {sha, id}
         end}

      {out, status} ->
        {:error, %{status: status, out: out}}
    end
  end
end
