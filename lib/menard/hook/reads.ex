defmodule Menard.Hook.Reads do
  @moduledoc """
  Read dedup: what a session has read of an Elixir file, and the answer to a Read of it unchanged.
  """

  alias Menard.Hook.Session

  # Unchanged since it was read: what was read is what it holds. Changed, it is read: answered with
  # the diff, the agent often reads it at once anyway (`cat`), and the diff, the file and a turn are
  # all paid
  @doc "Refuses a Read of `file` whose digest `now` is the one `seen`, else `:quiet`."
  @spec reread(map(), String.t(), binary(), binary()) :: Menard.Hook.answer()
  def reread(hook, file, seen, now) do
    rel = Path.relative_to(file, hook.root)

    if seen == now,
      do:
        {:deny,
         Session.told(
           hook,
           "This is the Read's answer, not an error: #{rel} is unchanged since you read it, so what you " <>
             "read is what it holds, and a Read again answers the same. One function of it: " <>
             "#{Session.menard(hook)} clause get #{rel} NAME; every function's lines: #{Session.menard(hook)} outline #{rel}."
         )},
      else: :quiet
  end

  @doc "Whether a Read's input takes the whole file."
  @spec whole?(map()) :: boolean()
  def whole?(input), do: input["offset"] == nil and input["limit"] == nil

  # a Read's file: the hook's own elixir?/1 takes a project's relative path
  @doc "Whether `file` is a path to an Elixir module or template."
  @spec elixir_file?(term()) :: boolean()
  def elixir_file?(file), do: is_binary(file) and Path.extname(file) in [".ex", ".exs", ".heex"]

  # What the agent wrote, and what the formatter did after it (the write's report told it), it knows:
  # a module's read snapshot follows its own writes, and a read again is no news
  # Only a file it has read: one written and never read has no read to follow, and a Read of it
  # refused as "unchanged since you read it" left the harness's Edit, which wants that Read, no way in
  @doc "Brings the read snapshot of each of `files` the agent has read up to what is on disk."
  @spec known(map(), [term()]) :: [term()]
  def known(hook, files) do
    for file <- files,
        is_binary(file),
        path = Path.expand(file, hook.root),
        elixir_file?(path),
        File.exists?(Session.read_path(hook, path)) do
      with {:ok, text} <- File.read(path), do: File.write!(Session.read_path(hook, path), digest(text))
    end
  end

  @doc "The digest a read snapshot keeps of `text`."
  @spec digest(binary()) :: binary()
  def digest(text), do: :crypto.hash(:sha256, text)
end
