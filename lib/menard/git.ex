defmodule Menard.Git do
  @moduledoc """
  The one place menard runs `git` for a verb: a failure is a tagged tuple, never a raise, so a
  verb's `with` stays short. Editors are turned off and the locale fixed, so no call waits on a
  prompt and its output reads the same everywhere.
  """

  @type change :: %{status: String.t(), path: String.t(), from: String.t() | nil}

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

  defp parse([], acc), do: Enum.reverse(acc)

  defp parse([<<kind, _::binary>>, from, path | rest], acc) when kind in [?R, ?C],
    do: parse(rest, [%{status: <<kind>>, path: path, from: from} | acc])

  defp parse([<<kind, _::binary>>, path | rest], acc),
    do: parse(rest, [%{status: <<kind>>, path: path, from: nil} | acc])
end
