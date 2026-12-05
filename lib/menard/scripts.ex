defmodule Menard.Scripts do
  @moduledoc """
  What a shell command may not do where menard is: run a throwaway script in another language
  (python, perl, ruby or node), directly or through `npx` or `mise exec --`, or read a write's or a
  run's reply through a filter. Reads of code (grep, sed) and a project's own tools run.

  It is said twice. Up front, at the start of the session, as what is so here (`upfront/1`): a rule
  the agent meets only in a refusal costs the call that was refused, each time. And in the refusal
  (`refused/3`), which is what holds when the first was not read. There is no setting: a ban that
  was off by default was a ban no session met.
  """

  # where a command starts: the line's, after a separator, inside $( ), after a shell keyword
  @starts ~S"(?:^|[;&|(\n`]|\$\(|\b(?:do|then|else)\s)\s*"
  # a command's first word, after the assignments and the wrappers in front of it
  @wrapped ~S"(?:\w+=\S*\s+)*(?:(?:timeout\s+(?:-\S+\s+)*\S+|nohup|env|nice(?:\s+-n\s*\S+)?|time|command|exec|npx(?:\s+-\S+)*|mise\s+(?:exec|x)(?:\s+(?!--(?:\s|$))[^\s;&|]+)*?\s+--)\s+(?:\w+=\S*\s+)*)*"
  @runs Regex.compile!(@starts <> @wrapped <> ~S"(?:\S*/)?(python3?(?:\.\d+)?|perl|ruby|node)(?=\s|$)")
  @heredoc ~r/<<-?\s*(['"]?)(\w+)\1[^\n]*\n.*?\n\s*\2(?=\n|$)/s

  @wrappers ~w(nohup env exec time command)

  @filters ~S"(?:jq|head|tail|cut|grep|rg|sed|awk|wc)"
  # a pipe into a filter, past any `cat`, which passes the reply whole and drops nothing
  @pipe ~S"\|\s*(?:cat\s*\|\s*)*"

  # a read's reply has nothing a filter hides that its writer did not choose to hide: only a write's
  # (its stages) and a run's (its failures) must be read whole
  @read ~S"(?!(?:--\S+\s+)*(?:outline|find|\w+\s+(?:get|list|refs|diff))\b)"

  @filtered Regex.compile!(
              ~S"(?:^|[;&|(]\s*|\b(?:do|then|else)\s+|\bxargs(?:\s+-\S+)*\s+)" <>
                @wrapped <>
                ~S"(?:\S*\/)?menard\s(?:" <>
                @read <>
                ~S"[^|;&\n>]*" <>
                @pipe <>
                @filters <> ~S"\b|[^|;&\n>]*(?:(?<!2)>|&>)\s*\/dev\/null)",
              "m"
            )

  # menard asked its help: text for whoever reads it, with no reply a filter could drop a part of
  @help ~S"menard\s+(?:help\b|[^|;&\n>]*?(?<=\s)(?:--help|-h)\b)[^|;&\n>]*"
  @helped Regex.compile!(@help <> ~S"(?:" <> @pipe <> @filters <> ~S"\b[^|;&()<>\n]*)+")

  # the same, the filters ending the command line, one line: what runs bare in their place
  @unfiltered Regex.compile!(
                ~S"\A(?<bare>(?:.*?(?:[;&|(]\s*|\b(?:do|then|else)\s+|\bxargs(?:\s+-\S+)*\s+))??" <>
                  @wrapped <>
                  ~S"(?:\S*\/)?menard\s" <>
                  @read <>
                  ~S"[^|;&\n>]*?)(?:\s*" <>
                  @pipe <>
                  @filters <>
                  ~S"\b[^|;&()<>\n]*)+(?<rest>(?:\s*;|[ \t]*\n)(?!\s*(?:;|done|fi|esac|\)|\}))(?s:.*))?\s*\z"
              )

  # a build or a test run started past menard: `mise run build|test`, `zig build` (a bare one, or
  # its `test` step), `zig test`. `zig build run` and other steps are the project's own
  # a flag's value is let through only where it is known (`--summary all`, `-j4`): `-Dx run` is
  # a step, not a value
  # `-h`/`--help` is no build: text for whoever reads it
  @zig_flags ~S"(?:\s+(?:--summary\s+\w+|-j\s*\d+|-(?!(?:h|-help)(?:[\s;&|)>]|$))\S+))*"
  @built Regex.compile!(
           @starts <>
             @wrapped <>
             ~S"(?<run>mise\s+run\s+(?:build|test)(?=\s|$|[;&|)])|zig\s+build" <>
             @zig_flags <>
             ~S"(?:\s+test)?" <>
             @zig_flags <> ~S"(?=\s*(?:$|[;&|)>\n]))|zig\s+test(?=\s|$))"
         )

  @doc """
  Why `command` is refused, or nil when it runs. `menard` is this menard's path; `root` is the
  directory the command runs in, where a program the project tracks is looked up. Reads (grep, sed)
  are not refused: agents read as much Elixir with menard as without it.
  """
  @spec refused(String.t(), String.t(), String.t() | nil) :: String.t() | nil
  def refused(command, menard, root \\ nil) do
    script = interpreter(command)

    cond do
      filtered?(command) ->
        filtered_why(command)

      built = built(command) ->
        why =
          if piped?(command),
            do: "a filter on it drops the summary",
            else: "its output is not the summary menard answers with"

        "`#{built}` runs the build or the tests around menard, and #{why}. " <>
          "Run `#{menard} run build` or `#{menard} run test`: one JSON line, read whole."

      why = waiting(command) ->
        why

      script && not (programs?(command, root) or harmless?(command)) ->
        "#{script} does not run here. " <> node_tools() <> in_the_shell(menard)

      true ->
        nil
    end
  end

  @doc """
  Why `command`, a poll of a run's files, does not run (a loop or a sleep beside the log dir, a
  result file, or the harness's background-task output), or nil. Said for the shell and for a Monitor.
  """
  @spec waiting(String.t()) :: String.t() | nil
  def waiting(command) do
    command = outside_heredocs(command)

    unquoted = String.replace(command, ~r/'[^']*'|"(?:[^"\\]|\\.)*"/, "''")

    if Regex.match?(~r/(?:^|[;&|(\s])(?:until|while|sleep)\s/, unquoted) do
      cond do
        Regex.match?(~r/menard-run|\.result\.json/, command) ->
          "a wait on a run's files does not run here. A run that was queued answers at once and " <>
            "babylon types its result into this pane: end your turn, it comes here. To block until a " <>
            "run is done, run it with `--wait`."

        Regex.match?(~r/\/tasks\/[\w.-]+\.output/, command) ->
          "a wait on a background task's output does not run here. The task is already running and " <>
            "its result comes into this conversation when it ends: end your turn."

        true ->
          nil
      end
    end
  end

  @doc """
  `command` without the filters its menard reply is piped into, where they end the line or a `;`
  or a line break follows them (the commands after it run as written, their own menard filters
  dropped too; a heredoc's body is left alone), or nil. A filter's dropping changes nothing but
  what is read. Where it would change what runs (an `&&` after the filter, a loop) it is refused.
  """
  @spec unfiltered(String.t()) :: String.t() | nil
  def unfiltered(command) do
    # a quoted string, or `2>&1`, is no separator: masked to as many bytes, so the match's length is
    # the original's
    masked = Regex.replace(~r/'[^']*'|"(?:[^"\\]|\\.)*"|2>&1/, command, &String.duplicate("_", byte_size(&1)))

    case Regex.run(@unfiltered, masked, capture: ["bare", "rest"], return: :index) do
      [{0, length} | unchained] when unchained == [] or hd(unchained) == {-1, 0} ->
        unless helped?(command, length), do: binary_part(command, 0, length) |> String.trim_trailing()

      [{0, length}, {start, size}] ->
        chained(command, length, start, size)

      nil ->
        nil
    end
  end

  @doc "What the agent is told of `command` run as `bare`, in one line."
  @spec unfiltered_note(String.t(), String.t()) :: String.t()
  def unfiltered_note(command, bare) do
    dropped =
      if String.starts_with?(command, bare),
        do:
          "`#{command |> binary_part(byte_size(bare), byte_size(command) - byte_size(bare)) |> String.trim()}` was dropped",
        else: "the filter on its reply was dropped, the commands after it kept"

    "Run as `#{bare}`: #{dropped}, menard's reply is read whole. A reply too big or " <>
      "too noisy to read whole is menard's to fix, not to cut."
  end

  @doc "What is so in every session, said at its start."
  @spec upfront(String.t()) :: String.t()
  def upfront(menard) do
    "Every Elixir file written, by an edit or a shell command, is formatted after with the " <>
      "project's own formatter, and what it changed is said: there is no separate format step. " <>
      "`edit` is for any file: Nix, shell (bash and zsh), Lua, Zig, TypeScript, JavaScript, JSON, " <>
      "TOML, YAML, GDScript, Python, Go, Rust and C# are parse-checked too, and, where a linter " <>
      "exists (Nix, bash, TypeScript, JavaScript, JSON, GDScript, Python, Zig), linted on the " <>
      "lines changed. " <>
      "There is no python, perl, ruby or node in this session: a command that starts with one is " <>
      "refused. " <>
      node_tools() <>
      instead(menard) <>
      "\nFor a module too big to read whole, when you want them: `#{menard} outline FILE` lists every " <>
      "function and its lines, `#{menard} clause get FILE NAME` reads one, `#{menard} find calls " <>
      "Mod.fun DIRS` says who calls it."
  end

  @doc """
  Why a subagent is not sent, or nil: one sent to find the calls of a function, which `find calls`
  answers in one call. A prompt that opens as a search (find, list, who, ...) for the references,
  usages or callers of a `Mod.fun`, and is no bigger job than that.
  """
  @spec delegated(String.t(), String.t()) :: String.t() | nil
  def delegated(prompt, menard) when byte_size(prompt) < 2_000 do
    # the prompt opens as a search: a brief that only mentions callers is some other job
    asks? =
      String.match?(prompt, ~r/\A\s*(please\s+)?(search|find|list|grep|locate|look\s+for|show|who|what)\b/i) and
        String.match?(prompt, ~r/\b(references?|usages?|uses of|callers?|call sites?|calls? (to|it|of))\b/i)

    target =
      ~r/\b((?:[A-Z]\w*\.)+[a-z_]\w*[?!]?)/
      |> Regex.scan(prompt, capture: :all_but_first)
      |> List.flatten()
      |> Enum.max_by(&String.length/1, fn -> nil end)

    # a brief that names `find calls` itself already knows the tool: a build with a search in it
    knows? = String.contains?(prompt, "find calls")

    # work asked for beside the search: the callers are what it changes, not what it is sent to list
    more? =
      String.match?(
        prompt,
        ~r/\b(implement|refactor|fix|update|change|rewrite|rename|remove|delete|migrate|add|write|research|summari[sz]e)\b/i
      )

    if asks? and target != nil and not knows? and not more? do
      "a subagent to find the calls of #{target}: #{menard} find calls #{target} lib test answers it in one " <>
        "call (the `find` tool, kind calls): every call site, by the AST, strings, comments and names that " <>
        "only share its word left out."
    end
  end

  def delegated(_prompt, _menard), do: nil

  # the interpreter a command runs, by a word where a command starts: `grep python notes.md` runs none
  @doc "The interpreter `command` runs (python, perl, ruby, node) where a command starts, never in a heredoc, or nil."
  @spec interpreter(String.t()) :: String.t() | nil
  def interpreter(command) do
    # a quoted string is an argument: a commit message's line that starts `python3 -m …` ran nothing
    case Regex.run(
           @runs,
           command |> outside_heredocs() |> String.replace(~r/'[^']*'|"(?:[^"\\]|\\.)*"/, "''")
         ) do
      [_, script] -> script
      nil -> nil
    end
  end

  @doc "The harness's name for menard's `edit` tool."
  @spec edit_tool() :: String.t()
  def edit_tool, do: System.get_env("MENARD_TOOL_PREFIX", "mcp__plugin_menard_menard__") <> "edit"

  # -- reading code --------------------------------------------------------

  # the commands of a command line, split at `&&`, `||`, `;`, `|` and new lines outside quotes: a
  # path in quotes may hold a `;`
  defp commands(line), do: commands(line, "", nil, [])

  defp commands("", cur, _quote, acc), do: Enum.reverse([cur | acc])

  defp commands(<<q, rest::binary>>, cur, nil, acc) when q in [?', ?"],
    do: commands(rest, cur <> <<q>>, q, acc)

  defp commands(<<q, rest::binary>>, cur, q, acc), do: commands(rest, cur <> <<q>>, nil, acc)

  defp commands(<<c::utf8, rest::binary>>, cur, q, acc) when q != nil,
    do: commands(rest, cur <> <<c::utf8>>, q, acc)

  defp commands(<<op::binary-size(2), rest::binary>>, cur, nil, acc) when op in ["&&", "||"],
    do: commands(rest, "", nil, [cur | acc])

  defp commands(<<c, rest::binary>>, cur, nil, acc) when c in [?;, ?|, ?\n],
    do: commands(rest, "", nil, [cur | acc])

  defp commands(<<c::utf8, rest::binary>>, cur, nil, acc), do: commands(rest, cur <> <<c::utf8>>, nil, acc)
  # a byte that is no UTF-8: kept as it is, not a crash of the hook that reads the command
  defp commands(<<c, rest::binary>>, cur, q, acc), do: commands(rest, cur <> <<c>>, q, acc)

  defp words(segment) do
    OptionParser.split(segment)
  rescue
    _ -> []
  end

  # a heredoc's body is what a command reads, not a command: `cat > notes.md <<EOF … python … EOF`
  defp outside_heredocs(command), do: Regex.replace(@heredoc, command, "")

  # menard's reply through a filter. The reply is the answer, whole; a filter drops what its writer
  # did not think to ask for (an edit's `stages`, the formatter's changes to it), and a rule that
  # said "read it whole" was broken by the agent that wrote it, ten times in a session.
  defp filtered?(command) do
    # menard where a command starts (after a separator, or a loop's `do`, `then`, `xargs`, under
    # `timeout`, `time` or a wrapper, as the script ban reads them), its reply piped into a filter
    # or thrown away
    Regex.match?(@filtered, command |> commands_of() |> String.replace(@helped, "true"))
  end

  # a heredoc's body goes, the rest of its opening line stays: `menard edit - <<'EOF' | jq`
  defp commands_of(command) do
    ~r/<<-?\s*(['"]?)(\w+)\1([^\n]*)\n.*?\n\s*\2(?=\n|$)/s
    |> Regex.replace(command, "\\3")
    |> String.replace("2>&1", "")
    # a quoted string is an argument, not a command: `mix run -e '… "bin/menard x | head" …'`
    |> String.replace(~r/'[^']*'|"(?:[^"\\]|\\.)*"/, "''")
  end

  defp built(command) do
    case Regex.run(@built, command |> commands_of() |> String.replace(@heredoc, ""), capture: ["run"]) do
      [run] -> run
      nil -> nil
    end
  end

  # the build's own stage is piped on: a single `|` after it, before the next separator
  defp piped?(command) do
    text = command |> commands_of() |> String.replace(@heredoc, "")

    case Regex.run(@built, text, return: :index) do
      [{start, length} | _] ->
        text
        |> binary_part(start + length, byte_size(text) - start - length)
        |> then(&Regex.match?(~r/\A[^;&|\n]*\|(?!\|)/, &1))

      nil ->
        false
    end
  end

  # which it saw: the reply sent to /dev/null, or through a filter
  defp filtered_why(command) do
    seen =
      if Regex.match?(~r/menard\s[^|;&\n>]*(?:(?<!2)>|&>)\s*\/dev\/null/, commands_of(command)),
        do: "menard's reply was sent to /dev/null, and the reply is the answer",
        else: "menard's reply is read whole, not through a filter"

    seen <>
      ": what a filter drops is what you did not think to ask for (an edit's `stages`, a failure " <>
      "past the first). Run it bare. A reply too big or too noisy to read whole is menard's to fix, " <>
      "not to cut."
  end

  # Every interpreter the command runs runs a program git tracks in the project (eval/run.py): that
  # is the project's own tool, not a script. Inline code (-c, -e, -m, a heredoc on stdin) and a file
  # git does not track (one the agent just wrote) are scripts. `cd DIR &&` before one is followed.
  # every interpreter it runs asked its version or help: no script (`node --version`). A module
  # run stays a script: `python3 -m json.tool` is jq's here
  defp harmless?(command) do
    runs =
      for segment <- command |> outside_heredocs() |> commands(),
          [first | args] <- [unwrapped(words(segment))],
          interpreter?(first),
          do: args

    runs != [] and Enum.all?(runs, &(&1 in [["--version"], ["-V"], ["-v"], ["--help"]]))
  end

  defp programs?(_command, nil), do: false

  defp programs?(command, root) do
    runs =
      command
      |> outside_heredocs()
      |> commands()
      |> Enum.map_reduce(root, fn segment, base ->
        case unwrapped(words(segment)) do
          ["cd", dir | _] -> {nil, Path.expand(dir, base)}
          [first | args] -> {if(interpreter?(first), do: {base, args}), base}
          [] -> {nil, base}
        end
      end)
      |> elem(0)
      |> Enum.reject(&is_nil/1)

    runs != [] and Enum.all?(runs, fn {base, args} -> tracked?(program(args), base) end)
  end

  defp unwrapped(["timeout" | rest]),
    do: rest |> Enum.drop_while(&String.starts_with?(&1, "-")) |> Enum.drop(1) |> unwrapped()

  defp unwrapped(["npx" | rest]), do: rest |> Enum.drop_while(&String.starts_with?(&1, "-")) |> unwrapped()

  defp unwrapped(["mise", sub | rest] = words) when sub in ["exec", "x"] do
    case Enum.drop_while(rest, &(&1 != "--")) do
      ["--" | command] -> unwrapped(command)
      [] -> words
    end
  end

  defp unwrapped([word | rest] = words) do
    if String.match?(word, ~r/^\w+=/) or word in @wrappers, do: unwrapped(rest), else: words
  end

  defp unwrapped([]), do: []

  defp interpreter?(word), do: String.match?(Path.basename(word), ~r/^(python3?(\.\d+)?|perl|ruby|node)$/)

  # the file it runs, or nil for code given inline
  defp program(args) do
    case Enum.drop_while(args, &(String.starts_with?(&1, "-") and &1 not in ~w(- -c -e -m))) do
      [file | _] when file not in ~w(- -c -e -m) -> file
      _ -> nil
    end
  end

  defp tracked?(nil, _base), do: false

  defp tracked?(file, base) do
    File.regular?(Path.expand(file, base)) and
      match?(
        {_, 0},
        System.cmd("git", ["-C", base, "ls-files", "--error-unmatch", "--", file], stderr_to_stdout: true)
      )
  end

  # the same, to an agent refused in the shell: the shell's edit, then the tool
  defp in_the_shell(menard) do
    """
    Text is replaced, in one file or many, in one call, with \
    `#{menard} edit --then compile - <<'EOF'`: each file's path on a line, then its \
    `<<<<<<< SEARCH`, `=======`, `>>>>>>> REPLACE` blocks, every SEARCH found exactly once or \
    nothing written, an empty one for a new file. A relative path is from the shell's directory. \
    `--then compile` checks it builds, credo's findings on the lines changed beside it; \
    `--then test`, on the last edit of a change, runs the tests of what it changed.
      #{menard} edit --then compile - <<'EOF'
      lib/a.ex
      <<<<<<< SEARCH
      the text to find
      =======
      the text to put there
      >>>>>>> REPLACE
      EOF
    The same edit is menard's `edit` tool (`#{edit_tool()}`, `edits: [{file, old, new}]` and \
    `then`). #{shells()}\
    """
  end

  defp node_tools do
    "The ban is for throwaway scripts in another language; a project's own tool, whatever it is " <>
      "written in (`npm`, `npx`, `mise exec -- <tool>`, or its mix or mise task), is not one, and runs. "
  end

  defp shells do
    "What is no edit is the shell's: a wait or a loop in the shell itself " <>
      "(`until ! pgrep -f X >/dev/null; do sleep 2; done`), JSON with `jq`; past that, Elixir: " <>
      "`elixir -e '…'`, or `mix run -e '…'` for the project's own code. A queued run's result is " <>
      "typed into the pane when it ends: end your turn, and never poll its files."
  end

  defp instead(menard) do
    """
    Text is replaced, in one file or many, in one call, with menard's `edit` tool (`#{edit_tool()}`): \
    `edits` is a list of `{file, old, new}`, every `old` found exactly once or nothing written, and \
    an empty `old` makes a new file. A relative `file` is from the shell's directory. \
    `then: "compile"` checks it builds, credo's findings on the lines changed beside it; \
    `then: "test"`, on the last edit of a change, runs the tests of what it changed (mid-change, \
    tests red for the change not yet made).
      {"edits": [{"file": "lib/a.ex", "old": "the text to find", "new": "the text to put there"},
                 {"file": "lib/b.ex", "old": "…", "new": "…"}],
       "then": "compile"}
    From the shell, the same edit is \
    `#{menard} edit --then compile - <<'EOF'`: each file's path on a line, then its \
    `<<<<<<< SEARCH`, `=======`, `>>>>>>> REPLACE` blocks. #{shells()}\
    """
  end

  # the commands after a `;` or a line break: their own filters dropped too, the separator kept as
  # written. A heredoc's body is text, not commands: it is left alone. A help in front stays as
  # written, its filter with it, and only the rest is a change.
  defp chained(command, length, start, size) do
    after_it = binary_part(command, start, size)
    [separator, commands] = Regex.run(~r/\A(\s*;?\s*)(.*)\z/s, after_it, capture: :all_but_first)
    bare = if Regex.match?(@heredoc, command), do: nil, else: unfiltered(commands)
    rest = if bare, do: separator <> bare, else: after_it

    cond do
      not helped?(command, length) -> (command |> binary_part(0, length) |> String.trim_trailing()) <> rest
      bare -> binary_part(command, 0, start) <> rest
      true -> nil
    end
  end

  defp helped?(command, length) do
    bare = command |> binary_part(0, length) |> String.replace("2>&1", "")
    Regex.match?(~r/#{@help}\z/, bare)
  end
end
