defmodule Menard.Hook do
  @moduledoc """
  What menard does when the harness says a tool ran: every Elixir file an edit or a shell command
  wrote is formatted with its own project's formatter, plugins included, and what the formatter
  changed goes back to the agent, so its next edit is written against the file as it is (`999999`
  becomes `999_999`, and the next Edit would miss). A file that does not
  parse is named, with the compiler's why. Credo, where the project lints with it, on the lines
  changed.

  `run/2` takes the harness's hook payload (Claude Code's, string keys) and answers `:quiet`,
  `{:context, text}` (for the agent, beside the tool's result), `{:problem, text}` (a file that
  could not be formatted), `{:deny, text}` (a command this session does not run,
  `Menard.Scripts`) or `{:rewrite, input}` (the tool's input, as it is to run: `Menard.Piped`),
  `{:rewrite, input, note}` with what the agent is told of it (`Menard.Scripts.unfiltered/1`).
  Both doors call it: the MCP tool `hook`, which a `mcp_tool` hook reaches
  in the server already running, and `menard hook`, for a harness that can only run a command.

  The session's state is files under the temp directory (`state_dir:` overrides it): what was read
  (`menard-read-*-SESSION`, each a hash of the file as read), and one `menard-format-SESSION-CALL` mark per shell command in flight.
  """

  alias Menard.Hook.Git
  alias Menard.Hook.Guards
  alias Menard.Hook.Ownership
  alias Menard.Hook.Pulse
  alias Menard.Hook.Reads
  alias Menard.Hook.Report
  alias Menard.Hook.Session
  alias Menard.Scripts

  @type answer ::
          :quiet
          | {:context, String.t()}
          | {:problem, String.t()}
          | {:deny, String.t()}
          | {:rewrite, map()}
          | {:rewrite, map(), String.t()}

  @doc """
  The hook for `payload`. `run:` is the run verb it formats and lints with (`Menard.Run.result/3`),
  `compile:` adds the compiler's warnings on the files written (else `MENARD_HOOK_COMPILE`).
  """
  @spec run(map(), keyword()) :: answer()
  def run(payload, opts \\ []) do
    hook = Map.merge(call(payload), settings(opts))
    answer = hook |> tool() |> Report.with_pending(hook)
    Pulse.note(hook, answer)
    answer
  end

  @doc "What goes back to the agent beside the tool's result, as the harness reads it from a hook."
  @spec context(String.t(), String.t() | nil) :: map()
  def context(text, event),
    do: %{hookSpecificOutput: %{hookEventName: event || "PostToolUse", additionalContext: text}}

  @doc "A call refused before it runs, as the harness reads it from a PreToolUse hook."
  @spec denial(String.t()) :: map()
  def denial(text) do
    %{
      hookSpecificOutput: %{
        hookEventName: "PreToolUse",
        permissionDecision: "deny",
        permissionDecisionReason: text
      }
    }
  end

  @doc """
  A call's input as it is to run in place of what was given, as the harness reads it; `note`, what
  the agent is told of it (Claude Code 2.1.293 shows a PreToolUse's `additionalContext` beside it).
  With no decision the harness holds the rewritten command to the user's permission rules.
  """
  @spec rewrite(map(), String.t() | nil) :: map()
  def rewrite(input, note \\ nil) do
    output = %{hookEventName: "PreToolUse", updatedInput: input}

    %{hookSpecificOutput: if(note, do: Map.put(output, :additionalContext, note), else: output)}
  end

  @doc """
  The directory session `session` stood in at its last call of a menard tool, as that call's
  PreToolUse said, or nil: none yet, or one gone since. The MCP server is started in the
  session's first directory and hears nothing of a `cd` after; this is how it follows the shell.
  """
  @spec session_dir(String.t(), String.t()) :: String.t() | nil
  def session_dir(session, state \\ System.tmp_dir!()) do
    case File.read(Session.cwd_path(state, Session.safe(session))) do
      {:ok, dir} -> if File.dir?(dir), do: dir
      {:error, _} -> nil
    end
  end

  # what the harness said of the call
  defp call(payload) do
    %{
      event: payload["hook_event_name"] || "",
      # a session's start: startup, resume, clear or compact
      source: payload["source"],
      tool: payload["tool_name"] || "",
      input: object(payload["tool_input"]),
      response: object(payload["tool_response"]),
      # as given: an MCP tool's is a list of content blocks, a failed command's output is in `error`
      reply: payload["tool_response"],
      error: payload["error"],
      root: nonempty(payload["cwd"]) || Menard.session_env("CLAUDE_PROJECT_DIR") || File.cwd!(),
      mode: payload["permission_mode"],
      # an empty one named every session's files in a glob (`menard-*#{""}*`)
      session: id(payload["session_id"]) || "none",
      # the subagent a call is from, where the harness names one: what it has read is its own
      agent: id(payload["agent_id"]) || "",
      call: id(payload["tool_use_id"]) || "none"
    }
  end

  defp id(given), do: nonempty(Session.safe(given || ""))

  # a tool's input and response are objects; one that is not (a harness's placeholder, a tool
  # answering with a list) is read as none
  defp object(%{} = value), do: value
  defp object(_other), do: %{}

  defp settings(opts) do
    %{
      state: opts[:state_dir] || System.tmp_dir!(),
      home: opts[:home] || System.user_home(),
      env_file: Keyword.get(opts, :env_file, Menard.session_env("CLAUDE_ENV_FILE")),
      run: opts[:run] || (&Menard.Run.result/3),
      pulse: opts[:pulse_dir] || Pulse.dir(),
      # under the hooks server, whose process outlives the call: credo off the call's path
      async: opts[:async] == true,
      compile: Keyword.get(opts, :compile, Menard.session_env("MENARD_HOOK_COMPILE") not in [nil, ""])
    }
  end

  defp tool(%{tool: "mcp__" <> _ = tool, event: "PreToolUse"} = hook) do
    if tool =~ "menard__", do: File.write!(Session.cwd_path(hook.state, hook.session), hook.root)
    :quiet
  end

  # A write through menard's own tools: menard wrote and formatted the file itself, so there is
  # nothing to format; what it wrote is known, as a Read's is. Reads write nothing.
  defp tool(%{tool: "mcp__" <> _ = tool} = hook) do
    noun = tool |> String.split("__") |> List.last()

    if tool =~ "menard__" and noun not in ~w(outline find run hook) and
         hook.input["verb"] not in ~w(get list refs) do
      files = [hook.input["file"], hook.input["to"] | List.wrap(hook.input["files"])]
      edits = for %{"file" => file} <- List.wrap(hook.input["edits"]), do: file
      Reads.known(hook, files ++ edits)
      if hook.input["then"] in [nil, ""], do: Report.linted(hook, files ++ edits), else: :quiet
    else
      :quiet
    end
  end

  # A shell command: a mark before it, and after it every Elixir file newer than the mark. One mark
  # per call: per session, a second call in flight moved the first one's mark past the files it had
  # written, and they went unformatted.
  # what is so in this session, said before its first call (`Menard.Scripts`); a resumed session has
  # it from its start, a compacted one may have lost it
  # its marks gone with its end (see SessionEnd), a resumed session is still one told at its start
  defp tool(%{event: "SessionStart", source: "resume"} = hook) do
    File.write!(Session.told_path(hook), "")
    on_path(hook)
    :quiet
  end

  # A session's marks go with it. The sweep is for a session that never ended
  defp tool(%{event: "SessionEnd"} = hook) do
    Enum.each(Path.wildcard(Path.join(hook.state, "menard-*#{hook.session}*")), &File.rm/1)
    Pulse.forget(hook.pulse, hook.session)
    :quiet
  end

  # a subagent starts with none of the session's context: what its session was told, it is told
  defp tool(%{event: "SubagentStart"} = hook), do: {:context, Session.upfront(hook)}

  defp tool(%{event: "SessionStart"} = hook) do
    # compacted, what was read is out of the context: a Read of it is no reread
    if hook.source == "compact",
      do: Enum.each(Path.wildcard(Path.join(hook.state, "menard-read-*-#{hook.session}")), &File.rm/1)

    Session.sweep(hook.state)
    File.write!(Session.told_path(hook), "")
    on_path(hook)

    {:context, Session.upfront(hook)}
  end

  # A module read whole again unchanged: answered that nothing changed since the read. Changed, a
  # part of one, a file that is not Elixir: read.
  defp tool(%{tool: "Read", event: "PreToolUse"} = hook) do
    file = hook.input["file_path"]

    with true <- Reads.whole?(hook.input) and Reads.elixir_file?(file),
         {:ok, seen} <- File.read(Session.read_path(hook, file)),
         {:ok, now} <- File.read(file) do
      Reads.reread(hook, file, seen, Reads.digest(now))
    else
      _ -> :quiet
    end
  end

  defp tool(%{tool: "Read"} = hook) do
    file = hook.input["file_path"]

    if Reads.whole?(hook.input) and Reads.elixir_file?(file) do
      with {:ok, text} <- File.read(file), do: File.write!(Session.read_path(hook, file), Reads.digest(text))
    end

    :quiet
  end

  defp tool(%{tool: tool, event: "PreToolUse"} = hook) when tool in ["Agent", "Task"] do
    case Scripts.delegated(hook.input["prompt"] || "", Session.menard(hook)) do
      nil -> :quiet
      why -> {:deny, Session.told(hook, why)}
    end
  end

  # An Elixir file `edit` can take is `edit`'s: it parse-checks, formats and batches. One it refuses
  # (`Menard.Verbs.resolve/2`), or one in a build or a dep, is left to the harness's own tool.
  defp tool(%{tool: tool, event: "PreToolUse"} = hook) when tool in ["Edit", "MultiEdit", "Write"] do
    case Guards.editable(hook, hook.input["file_path"]) do
      nil -> :quiet
      rel -> {:deny, Session.told(hook, Guards.by_edit(hook, tool, rel))}
    end
  end

  defp tool(%{tool: "Bash", event: "PreToolUse"} = hook) do
    command = hook.input["command"] || ""
    bare = Scripts.unfiltered(command)

    case Scripts.refused(bare || command, Session.menard(hook), hook.root) do
      nil when is_binary(bare) ->
        Guards.marked(hook)
        Guards.rewritten(hook, bare, Scripts.unfiltered_note(command, bare))

      nil ->
        hook |> Guards.marked() |> Guards.piped(hook)

      why ->
        {:deny, Session.told(hook, why)}
    end
  end

  defp tool(%{tool: "Bash"} = hook) do
    mark = Session.mark(hook)

    if File.exists?(mark) do
      # a session standing in ~ or /: every file the user has, stat'ed after every command
      files = if Path.expand(hook.root) in [hook.home, "/"], do: [], else: Ownership.newer(hook.root, mark)
      File.rm(mark)

      files
      |> authored_only(hook.input["command"] || "")
      |> Ownership.not_anothers(hook)
      |> Git.not_ignored(hook.root)
      |> Ownership.not_menards(hook)
      |> Report.written(hook, &Git.not_held/2)
    else
      :quiet
    end
  end

  defp tool(hook) do
    file = hook.response["filePath"] || hook.input["file_path"]
    answer = Report.written(List.wrap(file), hook, fn files, _dir -> files end)
    Reads.known(hook, List.wrap(file))
    Guards.in_a_run(answer, hook)
  end

  # A download, a copy, a `git show` or an unpack leaves vendored text: formatting it rewrites what
  # was meant to stay as fetched, and linting it reports every line. Only a heredoc or a
  # cat/printf/echo/tee redirect is the agent's own writing.
  defp authored_only(files, command) do
    if command =~ ~r/<<-?\s*['"]?\w|\b(?:cat|printf|echo)\b[^|;&\n]*>>?\s*[^\s&>]|\btee\b/ do
      files
    else
      Enum.reject(files, &Menard.Lang.known?/1)
    end
  end

  # menard's bin/ on the session's PATH, through the env file the harness gives a SessionStart hook:
  # named by its absolute path, the agent types that path on every call. Put there, every text names
  # it `menard`
  defp on_path(hook) do
    line = ~s(export PATH="#{Path.dirname(Menard.bin())}:$PATH")

    with env when is_binary(env) <- hook.env_file,
         :ok <- File.write(env, Enum.map(others(env, line) ++ [line], &(&1 <> "\n"))) do
      File.write!(Session.path_mark(hook), "")
    end
  end

  # The env file's lines that are not menard's: a session resumed starts again, and each start's
  # line, an updated plugin's older versions among them, stayed on the PATH
  defp others(env, line) do
    case File.read(env) do
      {:ok, text} ->
        text
        |> String.split("\n", trim: true)
        |> Enum.reject(&(&1 == line or &1 =~ ~r{^export PATH="[^"]*/menard/menard/[^/"]+/bin:\$PATH"$}))

      {:error, _} ->
        []
    end
  end

  defp nonempty(text), do: if(text not in [nil, ""], do: text)
end
