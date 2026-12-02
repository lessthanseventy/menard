defmodule Menard.Hook.Fetched do
  @moduledoc """
  Which files a shell command only fetched: downloaded, copied or unpacked, so vendored input that
  formatting would rewrite and linting would report line by line.
  """

  @fetch ~r/\b(?:curl|wget|scp|rsync|cp|git\s+(?:show|archive))\b|\bcat\s+[^\s<>|&][^<>]*>/
  @unpack ~r/\b(?:tar|unzip|gunzip|7z)\b/

  @doc """
  `files` without those `command` fetched. The command is cut at `&&`, `||`, `;` and newlines, a
  pipeline kept whole; a file is fetched when a fetching chunk names it and no other chunk does (a
  `sed -i` after a `cp` is the agent's edit), and an unpacking chunk names no file, so it takes every
  file no other chunk names.
  """
  @spec reject([String.t()], String.t()) :: [String.t()]
  def reject(files, command) do
    chunks = String.split(command, ~r/&&|\|\||;|\n/)
    {fetching, others} = Enum.split_with(chunks, &(&1 =~ @fetch or &1 =~ @unpack))
    unpacking? = Enum.any?(fetching, &(&1 =~ @unpack))

    Enum.reject(files, fn file ->
      name = Path.basename(file)

      not Enum.any?(others, &String.contains?(&1, name)) and
        (unpacking? or Enum.any?(fetching, &String.contains?(&1, name)))
    end)
  end
end
