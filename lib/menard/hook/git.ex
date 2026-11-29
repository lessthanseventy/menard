defmodule Menard.Hook.Git do
  @moduledoc """
  Git plumbing of the hook: which written files git ignores, and which it already holds.
  """

  alias Menard.Hook.Project

  # what git ignores is no one's edit: menard's own test run writes fixtures under tmp/, broken on
  # purpose, and each was named as a file the agent wrote and could not format. Asked of each file's
  # own project, not the session's cwd: a suite run from another directory writes into its own repo
  @doc "`files` without those git ignores, asked of each file's own repo and the repos around it up to `root`."
  @spec not_ignored([String.t()], String.t()) :: [String.t()]
  def not_ignored(files, root) do
    ignored =
      files
      |> Enum.group_by(&(Project.project(&1) || Path.dirname(&1)))
      # real, as git's --show-toplevel is: else a repo under /var/folders never reached /private/var/…
      |> Enum.flat_map(fn {dir, group} -> ignored_in(dir, group, Menard.Verbs.real_path(root)) end)
      |> MapSet.new()

    Enum.reject(files, &MapSet.member?(ignored, &1))
  end

  # What git wrote (a checkout, a reset, a new worktree, a popped stash) is content its repo already
  # holds: no one's edit, and none to format. Read off the command, `cd D && git …` is not an
  # edit of every file git checked out, and `git … && sed …` does not hide the sed's. An edit makes
  # new content; one staged in the same command is left as it was staged.
  @doc "`files` whose content is not already an object in the repo at `dir`; all of them where there is no repo."
  @spec not_held([String.t()], String.t()) :: [String.t()]
  def not_held(files, dir) do
    with {hashes, 0} <- git(dir, ["hash-object", "--stdin-paths"], Enum.join(files, "\n")),
         {held, 0} <- git(dir, ["cat-file", "--batch-check"], hashes),
         held = String.split(held, "\n", trim: true),
         true <- length(held) == length(files) do
      for {file, line} <- Enum.zip(files, held), String.ends_with?(line, " missing"), do: file
    else
      # nothing to go by (no repo): format them all
      _ -> files
    end
  end

  # git with `input` on its stdin, which System.cmd cannot give: through a file and sh's redirect
  defp git(dir, args, input) do
    path = Path.join(System.tmp_dir!(), "menard-hook-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.write!(path, input)
    # sh, not bash: no "${@:3}"
    script = ~s(dir=$1; input=$2; shift 2; exec git -C "$dir" "$@" <"$input")

    try do
      System.cmd("sh", ["-c", script, "sh", dir, path | args])
    after
      File.rm(path)
    end
  end

  # its own repo's ignores, and those of every repo around it up to the session's directory: a
  # test's fixture is a repo of its own, under a tmp/ that only the repo around it ignores
  defp ignored_in(dir, files, root) do
    # -z: without it git prints a path with a non-ASCII byte quoted and escaped, which matches nothing
    with {out, status} when status in [0, 1] <-
           git(dir, ["check-ignore", "-z", "--stdin"], Enum.join(files, <<0>>)),
         {top, 0} <- git(dir, ["rev-parse", "--show-toplevel"], "") do
      ignored = String.split(out, <<0>>, trim: true)
      top = String.trim_trailing(top, "\n")
      ignored ++ ignored_around(top, files -- ignored, root)
    else
      _no_repo -> []
    end
  end

  defp ignored_around(_top, [], _root), do: []

  # a linked worktree (its `.git` a file) is a checkout the agent works in, which the checkout it
  # hangs from ignores wholesale (`.worktrees/`): that ignore is no verdict on its files
  defp ignored_around(top, files, root) do
    parent = Path.dirname(top)

    if File.dir?(Path.join(top, ".git")) and (parent == root or String.starts_with?(parent, root <> "/")),
      do: ignored_in(parent, files, root),
      else: []
  end
end
