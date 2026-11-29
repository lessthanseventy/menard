defmodule Menard.Hook.Guards do
  @moduledoc """
  The Bash and Edit guards: refusing an Elixir write `edit` should make, rewriting a shell command,
  marking one in flight, and noting a run of Edits.
  """

  alias Menard.Hook.Session
  alias Menard.Piped
  alias Menard.Scripts

  # Edits one after another, a model call each, with `edit` called in none. Said at the third of a
  # run, when it is
  # what the agent is doing, and once a session: a note at the start of a session, on what it
  # might do, cost its tokens in every round that tried one and changed nothing.
  @run 3

  @prune ~w(_build deps .git node_modules zig-pkg .zig-cache)

  # a test run and its pipe, run through `menard run` in their place: the call goes on, as that
  @doc "Rewrites a test run and its pipe to `menard run`, else `:quiet`."
  @spec piped(:quiet, map()) :: Menard.Hook.answer()
  def piped(:quiet, hook) do
    case Piped.rewritten(hook.input["command"] || "", Session.menard(hook)) do
      command when is_binary(command) -> rewritten(hook, command, nil)
      nil -> :quiet
    end
  end

  # Auto mode reviewed the command as written and gives no verdict on one a hook changed, in words
  # that send the agent to its user: the call is lost either way, so the refusal is menard's own
  # and names what to run.
  @doc "The call's answer when its command is to run as `command`: a rewrite, or a refusal in auto mode."
  @spec rewritten(map(), String.t(), String.t() | nil) :: Menard.Hook.answer()
  def rewritten(%{mode: "auto"} = hook, command, note) do
    why =
      note ||
        "Run as `#{command}`: a test run is `menard run`'s, its answer read whole, not a filter's cut of mix's."

    {:deny, Session.told(hook, why)}
  end

  def rewritten(hook, command, nil), do: {:rewrite, Map.put(hook.input, "command", command)}
  def rewritten(hook, command, note), do: {:rewrite, Map.put(hook.input, "command", command), note}

  @doc "Marks the shell command in flight and forgets the run of Edits."
  @spec marked(map()) :: :quiet
  def marked(hook) do
    # written, not touched: File.touch! sets whole seconds, which dates the mark before files written
    # earlier in its own second, and they read as the command's
    File.write!(Session.mark(hook), "")
    # a command between two Edits: they are no run of Edits
    File.rm(Session.session_file(hook, "edits"))
    :quiet
  end

  @doc "`answer`, with a note on `edit` added at the third Edit in a row."
  @spec in_a_run(Menard.Hook.answer(), map()) :: Menard.Hook.answer()
  def in_a_run(answer, %{tool: tool} = hook) when tool in ["Edit", "MultiEdit"] do
    count = Session.session_file(hook, "edits")
    noted = Session.session_file(hook, "batched")
    File.write!(count, ".", [:append])

    if File.stat!(count).size == @run and not File.exists?(noted) do
      File.write!(noted, "")
      note(answer, run_note(hook))
    else
      answer
    end
  end

  def in_a_run(answer, _hook), do: answer

  # the file's path from the session's directory when `edit` would take it, else nil
  @doc "The file's path from the session's directory when `edit` would take it, else nil."
  @spec editable(map(), term()) :: String.t() | nil
  def editable(hook, file) when is_binary(file) do
    with true <- Path.extname(file) in [".ex", ".exs"],
         {:ok, path} <- Menard.Verbs.resolve(file, %{root: hook.root, home: hook.home}),
         rel = Path.relative_to(path, Path.expand(hook.root)),
         false <- Enum.any?(Path.split(rel), &(&1 in @prune)),
         true <- parses?(hook, path) do
      rel
    else
      _ -> nil
    end
  end

  def editable(_hook, _file), do: nil

  @doc "The refusal text sending a write of `rel` by `tool` to menard's `edit`."
  @spec by_edit(map(), String.t(), String.t()) :: String.t()
  def by_edit(hook, tool, rel) do
    "This is menard's answer, not an error: nothing was written. #{rel} is Elixir, written with " <>
      "menard's `edit` (`#{Scripts.edit_tool()}`; a deferred tool is " <>
      "loaded with ToolSearch first), not #{tool}: `edits: [{file, old, new}]` in one call, each " <>
      "`old` found exactly once, an empty `old` for a new file, and `then: \"compile\"` checks it " <>
      "builds. From the shell: `#{Session.menard(hook)} edit --then compile -`, each file's path on a line, " <>
      "then its `<<<<<<< SEARCH`, `=======`, `>>>>>>> REPLACE` blocks."
  end

  defp note(:quiet, note), do: {:context, note <> "\n"}
  defp note({kind, text}, note), do: {kind, text <> note <> "\n"}

  defp run_note(hook) do
    """
    That is #{@run} Edits in a row, a call each. menard's `edit` makes several replacements in one \\
    call, in one file or many, of any language, all written or none, and `--then test` runs the tests of what it changed after:
      #{Session.menard(hook)} edit --then test - <<'EOF'
      lib/a.ex
      <<<<<<< SEARCH
      the text to find
      =======
      the text to put there
      >>>>>>> REPLACE
      lib/b.ex
      <<<<<<< SEARCH
      …
      EOF\\
    """
  end

  # An .ex that is no Elixir (an EEx template under priv/templates) is one `edit` refuses to write:
  # judged by what a Write would put there, else by the file as it stands
  defp parses?(%{tool: "Write", input: %{"content" => text}}, _path) when is_binary(text),
    do: elixir_text?(text)

  defp parses?(%{tool: "Write"}, _path), do: true

  defp parses?(_hook, path) do
    case File.read(path) do
      {:ok, text} -> elixir_text?(text)
      {:error, _} -> true
    end
  end

  defp elixir_text?(text), do: match?({:ok, _}, Menard.Source.parse(text))
end
