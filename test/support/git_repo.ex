defmodule Menard.Test.GitRepo do
  @moduledoc false
  # Fixture repos for the git verbs. Every call carries its own config and shuts out the user's
  # (merge.ff=only and pull.rebase=true here must not reach a test), so a repo behaves the same on
  # any machine.

  @env [
    {"GIT_CONFIG_GLOBAL", "/dev/null"},
    {"GIT_CONFIG_SYSTEM", "/dev/null"},
    {"GIT_AUTHOR_NAME", "Test"},
    {"GIT_AUTHOR_EMAIL", "test@example.com"},
    {"GIT_COMMITTER_NAME", "Test"},
    {"GIT_COMMITTER_EMAIL", "test@example.com"}
  ]

  # a repo `repo` under `dir`, on `main`, with no commit
  def new(dir) do
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    git!(repo, ["init", "-q", "-b", "main"])

    for {k, v} <- [{"commit.gpgsign", "false"}, {"merge.ff", "true"}, {"pull.rebase", "false"}],
        do: git!(repo, ["config", k, v])

    repo
  end

  # writes each path (a nil text deletes it), commits all, answers the sha
  def commit(repo, files, msg) do
    for {path, text} <- files do
      full = Path.join(repo, path)

      if text do
        File.mkdir_p!(Path.dirname(full))
        File.write!(full, text)
      else
        File.rm!(full)
      end
    end

    git!(repo, ["add", "-A"])
    git!(repo, ["commit", "-q", "-m", msg])
    git!(repo, ["rev-parse", "HEAD"])
  end

  def branch(repo, name), do: git!(repo, ["branch", name]) && name

  def checkout(repo, name), do: git!(repo, ["checkout", "-q", name]) && name

  # a worktree of `branch` beside the repo (the branch is made from HEAD when it is new), its path
  def worktree_add(repo, branch) do
    path = repo <> "-" <> String.replace(branch, "/", "-")

    args =
      case Menard.Git.git(repo, ["rev-parse", "--verify", "-q", "refs/heads/" <> branch], env: @env) do
        {:ok, _} -> ["worktree", "add", "-q", path, branch]
        {:error, _} -> ["worktree", "add", "-q", "-b", branch, path]
      end

    git!(repo, args)
    path
  end

  # `git ARGS` in `dir` as Menard.Git.git/3 answers it: a conflicted rebase is an `:error` to look at
  def try_git(dir, args), do: Menard.Git.git(dir, args, env: @env)

  # the output of `git ARGS` in `dir`, trimmed; a failure raises
  def git!(dir, args) do
    case Menard.Git.git(dir, args, env: @env) do
      {:ok, out} -> String.trim(out)
      {:error, %{out: out}} -> raise "git #{Enum.join(args, " ")}: #{out}"
    end
  end
end
