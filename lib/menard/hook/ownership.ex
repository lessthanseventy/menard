defmodule Menard.Hook.Ownership do
  @moduledoc """
  Whose write a file is after a shell command: which files newer than the command's mark are the
  command's own, and which another session's or menard's.
  """

  alias Menard.Hook.Project

  @prune ~w(_build deps .git node_modules zig-pkg .zig-cache)

  # a command that is menard's own write: its reply said what it found on these files, and the same
  # lint a second time, beside it, says nothing. With a `--then`, its reply has the compiler's and
  # credo's word on its Elixir too. With `--no-format`, its Elixir is to stay as written.
  @doc "`files` without those a menard command's own reply already covered."
  @spec not_menards([String.t()], map()) :: [String.t()]
  def not_menards(files, hook) do
    command = hook.input["command"] || ""

    cond do
      command =~ ~r/(^|[\s\/;&|])menard\s+\w+\s[^\n]*--(then|no-format)\s/ ->
        Enum.reject(files, &(Menard.Lang.known?(&1) or Project.elixir?(&1)))

      command =~ ~r/\A\s*(\S*\/)?menard\s/ ->
        Enum.reject(files, &Menard.Lang.known?/1)

      true ->
        files
    end
  end

  # The Elixir files under `dir` newer than the mark, and those of the languages `Menard.Lang` has a
  # row for by name (a script with no extension is no `find` away), builds, deps and git's own skipped.
  # `find`, for its clock: a stat here is whole seconds, and a command writes within its mark's own.
  @doc "The files under `dir` newer than `mark` that are Elixir or of a language `Menard.Lang` knows, sorted."
  @spec newer(String.t(), String.t()) :: [String.t()]
  def newer(dir, mark) do
    prune = @prune |> Enum.flat_map(&["-o", "-name", &1]) |> tl()
    # and a file with no extension: a script that is a row's by its shebang (Menard.Lang)
    names = ["(", "-name", "*.ex", "-o", "-name", "*.exs", "-o", "!", "-name", "*.*"]
    names = names ++ Enum.flat_map(Menard.Lang.extensions(), &["-o", "-name", "*" <> &1]) ++ [")"]
    args = [dir, "("] ++ prune ++ [")", "-prune", "-o", "-type", "f"] ++ names ++ ["-newer", mark, "-print0"]

    case System.cmd("find", args, stderr_to_stdout: false) do
      {out, _status} -> out |> String.split(<<0>>, trim: true) |> Enum.sort()
    end
  end

  # A mark says when a file was written, not who wrote it: a session standing in a folder of repos,
  # or in a checkout with worktrees under it, saw every other session's writes of that moment as
  # its own command's, and formatted them. A file in a repo below the session's directory is the
  # command's only where the command names that repo.
  @doc "`files` without those in a repo below the session's directory that the command does not name."
  @spec not_anothers([String.t()], map()) :: [String.t()]
  def not_anothers(files, hook) do
    root = Path.expand(hook.root)
    command = hook.input["command"] || ""

    Enum.filter(files, fn file ->
      case repo_below(Path.dirname(file), root) do
        nil -> true
        repo -> names?(command, repo, root, hook.home)
      end
    end)
  end

  defp repo_below(dir, root) do
    cond do
      dir == root or dir == Path.dirname(dir) -> nil
      File.exists?(Path.join(dir, ".git")) -> dir
      true -> repo_below(Path.dirname(dir), root)
    end
  end

  defp names?(command, repo, root, home) do
    spellings = [repo, Path.relative_to(repo, root), "~/" <> Path.relative_to(repo, home || "/")]

    Enum.any?(spellings, fn path ->
      Regex.match?(~r/(?<![\w.\/~-])#{Regex.escape(path)}(?![\w.-])/, command)
    end)
  end
end
