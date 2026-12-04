defmodule Menard.Hook.Fetched do
  @moduledoc """
  Which files a shell command only fetched: downloaded, copied or unpacked, so vendored input that
  formatting would rewrite and linting would report line by line.
  """

  @doc """
  `files` without those `command` fetched.

  The command is cut at `&&`, `||`, `;` and newlines (heredoc bodies and quoted text set aside), and a
  chunk fetches when a pipeline stage starts with `curl`, `wget`, `scp`, `rsync`, `cp`, `git show`,
  `git archive`, a `cat` of a file into another, or unpacks (`tar x`, `unzip`, `gunzip`, `7z`). A
  fetching chunk covers a file it names, one under a directory it names, or one a `$var` path in it
  can match; an unpack names no file and covers all. A later chunk that writes the file (`sed -i`,
  `tee`, `shfmt`, a redirect into it) makes it the agent's own again; one that only reads it does not.
  """
  @spec reject([String.t()], String.t(), String.t()) :: [String.t()]
  def reject(files, command, root) do
    chunks =
      command
      |> set_aside()
      |> String.split(~r/&&|\|\||;|\n/, trim: true)
      |> Enum.map(&String.trim/1)

    {fetching, others} = Enum.split_with(chunks, &(kind(&1) != nil))

    Enum.reject(files, fn file ->
      path = Path.expand(file, root)
      name = Path.basename(file)

      covered?(fetching, path, name, root) and not Enum.any?(others, &writes?(&1, name))
    end)
  end

  @doc """
  Each pipeline stage of `command` from its command word on, cut as `reject/3` cuts it: heredoc
  bodies and quoted text set aside.
  """
  @spec stages(String.t()) :: [String.t()]
  def stages(command) do
    command
    |> set_aside()
    |> String.split(~r/&&|\|\||;|\n|\|/, trim: true)
    |> Enum.map(&command_of/1)
  end

  # A heredoc's body and a quoted string's separators are text, not commands
  defp set_aside(command) do
    command
    |> then(&Regex.replace(~r/(<<-?\s*(['"]?)(\w+)\2[^\n]*)\n.*?\n\s*\3\s*(?:\n|$)/s, &1, "\\1\n"))
    |> then(
      &Regex.replace(~r/'[^']*'|"(?:[^"\\]|\\.)*"/, &1, fn quoted ->
        String.replace(quoted, ~r/[&|;\n<>]/, "_")
      end)
    )
  end

  defp kind(chunk) do
    stages = for stage <- String.split(chunk, "|"), do: command_of(stage)

    cond do
      Enum.any?(stages, &(&1 =~ ~r/^(?:tar\s+-?[a-zA-Z]*x|unzip\b|gunzip\b|7z\b)/)) -> :unpack
      Enum.any?(stages, &(&1 =~ ~r/^(?:curl|wget|scp|rsync|cp)\b|^git\s+(?:show|archive)\b/)) -> :fetch
      Enum.any?(stages, &(&1 =~ ~r/^cat\s+[^\s<>|-][^<>|]*>/)) -> :fetch
      true -> nil
    end
  end

  # the stage from its command word on, past a loop's `do`, an env assignment or `sudo`
  defp command_of(stage) do
    Regex.replace(~r/^\s*(?:(?:do|then|else|elif|sudo|command|\{|\()\s+|\w+=\S*\s+)*/, stage, "")
  end

  defp covered?(fetching, path, name, root) do
    Enum.any?(fetching, fn chunk ->
      kind(chunk) == :unpack or String.contains?(chunk, name) or
        Enum.any?(String.split(chunk), &token_covers?(&1, path, root))
    end)
  end

  defp token_covers?(token, path, root) do
    token = token |> String.trim("\"") |> String.trim("'")

    cond do
      String.starts_with?(token, "-") or token =~ "://" ->
        false

      token =~ "$" ->
        parts = String.split(token, ~r/\$\{[^}]*\}|\$\w+/)
        literal? = Enum.join(parts) not in ["", "/"]
        literal? and Regex.match?(Regex.compile!(Enum.map_join(parts, ".*", &Regex.escape/1) <> "$"), path)

      true ->
        dir = Path.expand(token, root)
        File.dir?(dir) and String.starts_with?(path, dir <> "/")
    end
  end

  defp writes?(chunk, name) do
    String.contains?(chunk, name) and
      (chunk =~ ~r/\bsed\s+(?:-\S*i|--in-place)|\bshfmt\b|\btee\b/ or
         chunk =~ ~r/>>?\s*\S*#{Regex.escape(name)}/)
  end
end
