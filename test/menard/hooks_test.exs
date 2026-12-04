defmodule Menard.HooksTest do
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)

  defp written_by_a_tool(file, dir) do
    payload = %{
      "hook_event_name" => "PostToolUse",
      "tool_name" => "Edit",
      "session_id" => "s#{System.unique_integer([:positive])}",
      "tool_use_id" => "c",
      "cwd" => dir,
      "tool_input" => %{"file_path" => file},
      "tool_response" => %{"filePath" => file}
    }

    Menard.Hook.run(payload, state_dir: dir)
  end

  @tag :tmp_dir
  test "a file of a fetched Hex package is left as its author formatted it", %{tmp_dir: dir} do
    host(dir)
    File.write!(Path.join(dir, "hex_metadata.config"), "{<<\"name\">>,<<\"host\">>}.\n")
    file = Path.join(dir, "lib/m.ex")
    theirs = "defmodule M do\n  def   f(x), do: x\nend\n"
    File.write!(file, theirs)

    assert written_by_a_tool(file, dir) == :quiet
    assert File.read!(file) == theirs
  end

  # a Bash call as the hook sees it, around `run` writing what it writes
  defp shell_command(dir, command, run) do
    # its own repo: this one ignores tmp/, and the hook skips what git ignores
    {_, 0} = System.cmd("git", ["init", "-q"], cd: dir)
    File.write!(Path.join(dir, "mix.exs"), "")

    payload = fn event ->
      %{
        "hook_event_name" => event,
        "tool_name" => "Bash",
        "session_id" => "s#{:erlang.phash2(dir)}",
        "tool_use_id" => "c",
        "cwd" => dir,
        "tool_input" => %{"command" => command},
        "tool_response" => %{}
      }
    end

    Menard.Hook.run(payload.("PreToolUse"), state_dir: dir)
    # dated before `run`'s write, or `find -newer` says nothing was written after it
    for mark <- Path.wildcard(Path.join(dir, "menard-format-*")),
        do: File.touch!(mark, System.os_time(:second) - 10)

    run.()
    Menard.Hook.run(payload.("PostToolUse"), state_dir: dir)
  end

  defp after_shell(dir, command, stdout) do
    payload = %{
      "hook_event_name" => "PostToolUse",
      "tool_name" => "Bash",
      "session_id" => "s#{:erlang.phash2(dir)}",
      "tool_use_id" => "c",
      "cwd" => dir,
      "tool_input" => %{"command" => command},
      "tool_response" => %{"stdout" => stdout}
    }

    Menard.Hook.run(payload, state_dir: dir)
  end

  @tag :tmp_dir
  test "a git rebase that stopped on conflicts is told the verbs that resolve them", %{tmp_dir: dir} do
    out = "CONFLICT (content): Merge conflict in lib/m.ex\nerror: could not apply abc123... mine\n"

    assert {:context, note} = after_shell(dir, "cd x && git -C y rebase main", out)
    assert note =~ "menard git conflicts"
    assert note =~ "menard git resolve FILE N=ours|theirs|both"
  end

  @tag :tmp_dir
  test "a rebase that failed on conflicts (output in error) and a quoted -C path get the note", %{
    tmp_dir: dir
  } do
    payload = %{
      "hook_event_name" => "PostToolUseFailure",
      "tool_name" => "Bash",
      "session_id" => "s#{:erlang.phash2(dir)}",
      "tool_use_id" => "c",
      "cwd" => dir,
      "tool_input" => %{"command" => ~s(git -C "my dir" rebase main)},
      "error" => "Exit code 1\nCONFLICT (content): Merge conflict in a\n"
    }

    assert {:context, note} = Menard.Hook.run(payload, state_dir: dir)
    assert note =~ "menard git conflicts"
  end

  @tag :tmp_dir
  test "a git rebase that succeeded, or a quoted one, gets no conflicts note", %{tmp_dir: dir} do
    assert after_shell(dir, "git rebase main", "Successfully rebased and updated refs/heads/x.\n") == :quiet
    assert after_shell(dir, "echo 'git rebase'", "CONFLICT (content): Merge conflict in a\n") == :quiet

    assert after_shell(dir, "git merge-tree --write-tree a b", "CONFLICT (content): Merge conflict in a\n") ==
             :quiet
  end

  @tag :tmp_dir
  test "a Monitor that waits on a run's files is refused: the result comes to the pane", %{tmp_dir: dir} do
    monitor = fn command ->
      Menard.Hook.run(
        %{
          "hook_event_name" => "PreToolUse",
          "tool_name" => "Monitor",
          "session_id" => "m",
          "tool_use_id" => "c",
          "cwd" => dir,
          "tool_input" => %{"command" => command},
          "tool_response" => %{}
        },
        state_dir: dir
      )
    end

    assert {:deny, text} = monitor.("until grep -q ok /tmp/claude-1/x/tasks/b1.output; do sleep 2; done")
    assert text =~ "end your turn"
    assert monitor.("tail -f /var/log/syslog") == :quiet
  end

  @tag :tmp_dir
  test "a shell script a shell command wrote is checked as a write tool's is", %{tmp_dir: dir} do
    file = Path.join(dir, "a.sh")

    assert {:problem, text} = shell_command(dir, "cat > a.sh", fn -> File.write!(file, "if true; then\n") end)
    assert text =~ "a.sh was written but not parseable"
  end

  @tag :tmp_dir
  test "a script a download, a copy or an unpack left is not authored, so not linted or formatted", %{
    tmp_dir: dir
  } do
    file = Path.join(dir, "a.sh")
    bad = "#!/bin/bash\nif true; then\n      echo $1\nfi\n"

    for command <- [
          "curl -o a.sh https://x.test/a.sh",
          "cp ../a.sh a.sh",
          "git show HEAD:a.sh > a.sh",
          "tar xf a.tar"
        ] do
      assert :quiet = shell_command(dir, command, fn -> File.write!(file, bad) end)
      assert File.read!(file) == bad
    end
  end

  @tag :tmp_dir
  test "a script the agent wrote or edited in place is still checked", %{tmp_dir: dir} do
    file = Path.join(dir, "a.sh")
    run = fn -> File.write!(file, "if true; then\n") end

    for command <- [
          "cat > a.sh <<'EOF'\nx\nEOF",
          "printf 'if true' >> a.sh",
          "sed -i s/a/b/ a.sh",
          "cp ../a.sh a.sh && sed -i s/a/b/ a.sh"
        ] do
      assert {:problem, _} = shell_command(dir, command, run)
    end
  end

  @tag :tmp_dir
  test "a fetch is judged per file: a pipe into tee, a cat copy, an unrelated write beside it", %{
    tmp_dir: dir
  } do
    file = Path.join(dir, "a.sh")
    bad = "#!/bin/bash\nif true; then\n      echo $1\nfi\n"

    for command <- [
          "curl -sL https://x.test/a.sh | tee a.sh",
          "cat ../upstream/a.sh > a.sh",
          "curl -o a.sh https://x.test/a.sh && echo done > log.txt"
        ] do
      assert :quiet = shell_command(dir, command, fn -> File.write!(file, bad) end)
      assert File.read!(file) == bad
    end
  end

  @tag :tmp_dir
  test "a script the agent writes is checked though its text names a fetch", %{tmp_dir: dir} do
    file = Path.join(dir, "a.sh")
    run = fn -> File.write!(file, "if true; then\n") end

    for command <- [
          "echo 'tar xzf \"$1\"' > a.sh",
          "printf '#!/bin/sh\\ncurl -sO \"$1\"\\n' > a.sh",
          "cat > a.sh <<'EOF'\ncurl -sO x\nEOF",
          "printf 'if true' > a.sh && tar czf d.tgz a.sh"
        ] do
      assert {:problem, _} = shell_command(dir, command, run)
    end
  end

  @tag :tmp_dir
  test "a fetch into a directory, in a loop or read after, covers the files it left", %{tmp_dir: dir} do
    file = Path.join(dir, "reference/a.sh")
    bad = "#!/bin/bash\nif true; then\n      echo $1\nfi\n"

    run = fn ->
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, bad)
    end

    for command <- [
          "for f in a b c; do curl -sO \"$BASE/$f.sh\"; done",
          "cp -r ../upstream reference",
          "rsync -a src/ reference/",
          "curl -o reference/a.sh https://x.test/a.sh && head reference/a.sh"
        ] do
      assert :quiet = shell_command(dir, command, run)
      assert File.read!(file) == bad
    end
  end

  @tag :tmp_dir
  test "a script with no extension a shell command wrote is checked by its shebang", %{tmp_dir: dir} do
    # `newer/2` went by name alone, so `cat > bin/tool` with a bash shebang went unchecked
    File.mkdir_p!(Path.join(dir, "bin"))
    file = Path.join(dir, "bin/tool")
    run = fn -> File.write!(file, "#!/usr/bin/env bash\nif true; then\n") end

    assert {:problem, text} = shell_command(dir, "cat > bin/tool", run)
    assert text =~ "bin/tool was written but not parseable"
  end

  @tag :tmp_dir
  test "a script under a package manager's fetched sources is not the agent's write", %{tmp_dir: dir} do
    file = Path.join(dir, "zig-pkg/dep/run.sh")

    run = fn ->
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "if true; then\n")
    end

    assert :quiet = shell_command(dir, "zig build", run)
  end

  @tag :tmp_dir
  test "menard's own command is not linted over: its reply said it", %{tmp_dir: dir} do
    file = Path.join(dir, "a.sh")

    assert :quiet = shell_command(dir, "menard edit -", fn -> File.write!(file, "if true; then\n") end)
  end

  @tag :tmp_dir
  test "a shell script a write tool wrote that does not parse is named", %{tmp_dir: dir} do
    file = Path.join(dir, "a.sh")
    File.write!(file, "if true; then\n")

    assert {:problem, text} = written_by_a_tool(file, dir)
    assert text =~ "a.sh was written but not parseable"
  end

  @tag :tmp_dir
  test "a shell script a write tool wrote is formatted, and linted on the lines changed", %{tmp_dir: dir} do
    file = Path.join(dir, "a.sh")

    for args <- [~w(init -q), ~w(-c user.name=t -c user.email=t@t commit -q --allow-empty -m one)],
        do: {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)

    File.write!(file, "#!/bin/bash\nif true; then\n      echo $1\nfi\n")

    assert {:context, text} = written_by_a_tool(file, dir)
    assert text =~ "a.sh was reformatted"
    assert text =~ "lint, on lines you changed"
    assert text =~ "a.sh:3 shellcheck: SC2086"
    assert File.read!(file) == "#!/bin/bash\nif true; then\n\techo $1\nfi\n"
  end

  @tag :tmp_dir
  test "the format write-back leaves the old file's bytes alone", %{tmp_dir: dir} do
    file = Path.join(dir, "a.sh")
    old = Path.join(dir, "old.sh")
    File.write!(file, "#!/bin/bash\nif true; then\n      echo hi\nfi\n")
    :ok = :file.make_link(String.to_charlist(file), String.to_charlist(old))

    assert {:context, _} = written_by_a_tool(file, dir)
    assert File.read!(file) == "#!/bin/bash\nif true; then\n\techo hi\nfi\n"
    assert File.read!(old) == "#!/bin/bash\nif true; then\n      echo hi\nfi\n"
  end

  # `sh` is dash on Debian/Ubuntu, and a bash script parsed by dash dies with exit 2 — which a
  # PreToolUse hook reads as "block", so every Edit/Write on every file was refused there.
  test "a call of menard's MCP tools has a PreToolUse hook, which tells the server where the session stands" do
    hooks = @root |> Path.join("hooks/hooks.json") |> File.read!() |> JSON.decode!()
    matchers = for %{"matcher" => m} <- hooks["hooks"]["PreToolUse"], do: Regex.compile!("^(?:#{m})$")

    assert Enum.any?(matchers, &Regex.match?(&1, "mcp__plugin_menard_menard__edit"))
    refute Enum.any?(matchers, &Regex.match?(&1, "mcp__plugin_menard_menard-hooks__hook"))

    for tool <- ["Edit", "MultiEdit", "Write"], do: assert(Enum.any?(matchers, &Regex.match?(&1, tool)))
  end

  @tag :tmp_dir
  test "a built-in Edit or Write of an Elixir file edit takes is refused for edit; any other is the harness's",
       %{tmp_dir: dir} do
    home = Path.join(dir, "home")
    here = Path.join(home, "projects/here")
    there = Path.join(home, "projects/there")
    dotted = Path.join(home, ".claude/plugin")
    for repo <- [there, dotted], do: File.mkdir_p!(Path.join(repo, ".git"))
    File.mkdir_p!(here)

    pre = fn tool, file ->
      Menard.Hook.run(
        %{
          "hook_event_name" => "PreToolUse",
          "tool_name" => tool,
          "session_id" => "e#{System.unique_integer([:positive])}",
          "cwd" => here,
          "tool_input" => %{"file_path" => file}
        },
        state_dir: dir,
        home: home
      )
    end

    for tool <- ["Edit", "MultiEdit", "Write"], file <- ["lib/a.ex", Path.join(here, "test/a_test.exs")] do
      assert {:deny, why} = pre.(tool, file)
      assert why =~ "is Elixir, written with menard's `edit`"
      # shown under a "hook error" label, the refusal would be taken for a failure and retried
      assert why =~ "This is menard's answer, not an error"
      assert why =~ "not #{tool}"
    end

    # a sibling checkout is edit's too
    assert {:deny, why} = pre.("Edit", Path.join(there, "lib/b.ex"))
    assert why =~ "projects/there/lib/b.ex is Elixir"

    left =
      ["README.md", "deps/x/lib/x.ex", "_build/dev/a.ex"] ++
        [Path.join(dotted, "a.ex"), Path.join(home, "notes/a.ex"), Path.join(there, ".git/a.ex")]

    for file <- left, do: assert(pre.("Edit", file) == :quiet, "#{file} is not edit's to take")
  end

  @tag :tmp_dir
  test "an .ex file that is no Elixir, which edit refuses to write, is the harness's", %{tmp_dir: dir} do
    template = Path.join(dir, "priv/templates/mod.ex")
    File.mkdir_p!(Path.dirname(template))
    File.write!(template, "defmodule <%= @mod %> do\nend\n")

    pre = fn tool, input ->
      Menard.Hook.run(
        %{
          "hook_event_name" => "PreToolUse",
          "tool_name" => tool,
          "session_id" => "t#{System.unique_integer([:positive])}",
          "cwd" => dir,
          "tool_input" => input
        },
        state_dir: dir,
        home: dir
      )
    end

    assert pre.("Edit", %{"file_path" => template, "old_string" => "end", "new_string" => "end\n"}) == :quiet
    assert pre.("MultiEdit", %{"file_path" => template, "edits" => []}) == :quiet

    new = %{"file_path" => Path.join(dir, "priv/templates/new.ex")}
    assert pre.("Write", Map.put(new, "content", "defmodule <%= @mod %>.New do\nend\n")) == :quiet
    assert {:deny, _} = pre.("Write", Map.put(new, "content", "defmodule New do\nend\n"))
    # over the template, Elixir that parses is edit's again
    assert {:deny, _} = pre.("Write", %{"file_path" => template, "content" => "defmodule A do\nend\n"})
  end

  test "every hook command runs its script with the interpreter its shebang names" do
    hooks = @root |> Path.join("hooks/hooks.json") |> File.read!() |> JSON.decode!()

    for {_event, groups} <- hooks["hooks"], %{"hooks" => list} <- groups, %{"command" => cmd} <- list do
      [interpreter | _] = String.split(cmd, " ")

      script =
        cmd
        |> String.replace("${CLAUDE_PLUGIN_ROOT}", @root)
        |> then(&Regex.run(~r/"([^"]+)"/, &1))
        |> List.last()

      wants = script |> File.read!() |> String.split("\n") |> hd() |> String.split(~r{[ /]}) |> List.last()

      assert interpreter == wants, "#{cmd} runs under #{interpreter}, script wants #{wants}"
    end
  end

  @tag :tmp_dir
  test "shell-edits names a module a Bash command changed, and stays quiet otherwise", %{tmp_dir: dir} do
    module = Path.join(dir, "lib/a.ex")
    File.mkdir_p!(Path.dirname(module))
    File.write!(module, "defmodule A do\nend\n")
    session = "s#{System.unique_integer([:positive])}"

    hook = fn event, cmd ->
      input = Path.join(dir, "payload.json")

      File.write!(
        input,
        JSON.encode!(%{
          hook_event_name: event,
          session_id: session,
          cwd: dir,
          tool_name: "Bash",
          tool_input: %{command: cmd}
        })
      )

      System.cmd("bash", ["-c", "bash #{@root}/pi/hooks/shell-edits.sh < #{input}"],
        env: [{"TMPDIR", dir}],
        stderr_to_stdout: true
      )
    end

    # the hook's mark, dated back: a write after it is newer without waiting out find's second
    backdate_mark = fn ->
      File.touch!(Path.join(dir, "menard-shell-edits-#{session}"), System.os_time(:second) - 10)
    end

    # a command that changes a module
    {_, 0} = hook.("PreToolUse", "sed -i s/A/B/ lib/a.ex")
    backdate_mark.()
    File.write!(module, "defmodule B do\nend\n")
    assert {out, 2} = hook.("PostToolUse", "sed -i s/A/B/ lib/a.ex")
    assert out =~ "lib/a.ex"
    assert out =~ "run"

    # one that changes nothing
    {_, 0} = hook.("PreToolUse", "ls")
    assert {_, 0} = hook.("PostToolUse", "ls")

    # menard's own door, and the formatter, rewrite modules by design
    {_, 0} = hook.("PreToolUse", "mix format")
    backdate_mark.()
    File.write!(module, "defmodule C do\nend\n")
    assert {_, 0} = hook.("PostToolUse", "mix format")

    # a path with a space in it is one path
    spaced = Path.join(dir, "lib/my dir/d.ex")
    File.mkdir_p!(Path.dirname(spaced))
    {_, 0} = hook.("PreToolUse", "sed -i s/D/E/ 'lib/my dir/d.ex'")
    backdate_mark.()
    File.write!(spaced, "defmodule E do\nend\n")
    assert {out, 2} = hook.("PostToolUse", "sed -i s/D/E/ 'lib/my dir/d.ex'")
    assert out =~ "lib/my dir/d.ex"
  end

  @tag :tmp_dir
  test "read-hint points a whole-file Read of a big module at outline, and passes the rest", %{tmp_dir: dir} do
    big = Path.join(dir, "big.ex")
    File.write!(big, "defmodule Big do\n" <> String.duplicate("  def f, do: 1\n", 400) <> "end\n")
    small = Path.join(dir, "small.ex")
    File.write!(small, "defmodule Small do\nend\n")

    read = fn input ->
      path = Path.join(dir, "payload.json")
      File.write!(path, JSON.encode!(%{hook_event_name: "PostToolUse", tool_name: "Read", tool_input: input}))
      System.cmd("bash", ["-c", "bash #{@root}/pi/hooks/read-hint.sh < #{path}"], stderr_to_stdout: true)
    end

    assert {out, 2} = read.(%{file_path: big})
    assert out =~ "outline"
    assert {_, 0} = read.(%{file_path: big, offset: 10, limit: 40})
    assert {_, 0} = read.(%{file_path: small})
  end

  test "the format hook hears a failed shell command too: PostToolUse does not run when the tool fails" do
    # a shell command that edits a module and then runs a failing test (the usual edit-then-test)
    # fires PostToolUseFailure, not PostToolUse, so a hook on the latter never hears of the edit
    hooks = @root |> Path.join("hooks/hooks.json") |> File.read!() |> JSON.decode!()

    # a matcher is a set of tools, `Bash|Agent|Task`
    scripts = fn event, on ->
      for %{"matcher" => matcher, "hooks" => list} <- hooks["hooks"][event] || [],
          on in String.split(matcher, "|"),
          %{"type" => "mcp_tool", "tool" => tool} <- list,
          do: tool
    end

    # a subagent sent to search is asked about before it starts (Scripts.delegated/2)
    assert "hook" in scripts.("PreToolUse", "Agent")

    for event <- ["PreToolUse", "PostToolUse", "PostToolUseFailure"],
        do:
          assert(
            "hook" in scripts.(event, "Bash"),
            "#{event} on Bash does not call the hook tool"
          )
  end

  @tag :tmp_dir
  test "format-report formats what an Edit wrote and tells the agent what the formatter changed", %{
    tmp_dir: dir
  } do
    # `999999` becomes `999_999`, and the next Edit, written against the agent's own read, would miss
    host(dir)
    file = Path.join(dir, "lib/n.ex")
    File.write!(file, "defmodule N do\n  def big, do: 999999\nend\n")

    {out, 0} =
      report(%{hook_event_name: "PostToolUse", tool_name: "Edit", tool_input: %{file_path: file}}, dir)

    assert File.read!(file) =~ "999_999"
    context = JSON.decode!(out)["hookSpecificOutput"]["additionalContext"]
    assert context =~ "-  def big, do: 999999"
    assert context =~ "+  def big, do: 999_999"
  end

  @tag :tmp_dir
  test "format-report's diff keeps a line that starts with --, and says when it is cut short", %{tmp_dir: dir} do
    host(dir)
    file = Path.join(dir, "lib/n.ex")
    edit = %{hook_event_name: "PostToolUse", tool_name: "Edit", tool_input: %{file_path: file}}

    # a removed `-- [1]` reads `--- [1]` in the diff, which the header filter took for a header
    File.write!(file, "defmodule N do\n  def f(x) do\n    x\n-- [1]\n  end\nend\n")
    {out, 0} = report(edit, dir)
    assert JSON.decode!(out)["hookSpecificOutput"]["additionalContext"] =~ "--- [1]\n"

    defs = Enum.map_join(1..30, "\n", &"  def f#{&1}, do: 999999")
    File.write!(file, "defmodule N do\n#{defs}\nend\n")
    {out, 0} = report(edit, dir)
    context = JSON.decode!(out)["hookSpecificOutput"]["additionalContext"]
    assert context =~ "def f1, do: 999_999"
    assert context =~ ~r/… \d+ more lines of the diff/
  end

  @tag :tmp_dir
  test "format-report keeps what it reformatted when another file in the call does not parse", %{tmp_dir: dir} do
    # the refusal carried only the broken file, and the next Edit on the other was written against a
    # stale read
    host(dir)

    bash = %{
      tool_name: "Bash",
      session_id: "t#{System.unique_integer([:positive])}",
      tool_input: %{command: "sed"}
    }

    {_, 0} = report(Map.put(bash, :hook_event_name, "PreToolUse"), dir)
    backdate_format_mark(bash, dir)
    File.write!(Path.join(dir, "lib/bad.ex"), "defmodule Bad do\n  def f(x, do: x\nend\n")
    File.write!(Path.join(dir, "lib/ok.ex"), "defmodule Ok do\n  def big, do: 999999\nend\n")

    {out, 2} = report(Map.put(bash, :hook_event_name, "PostToolUse"), dir)
    assert out =~ "lib/bad.ex was written but"
    assert out =~ "+  def big, do: 999_999"
  end

  @tag :tmp_dir
  test "format-report names a file that does not parse, with the compiler's why", %{tmp_dir: dir} do
    host(dir)
    file = Path.join(dir, "lib/bad.ex")
    File.write!(file, "defmodule Bad do\n  def f(x, do: x\nend\n")

    {out, 2} =
      report(%{hook_event_name: "PostToolUse", tool_name: "Write", tool_input: %{file_path: file}}, dir)

    assert out =~ "lib/bad.ex was written but"
    assert out =~ "unclosed delimiter"
  end

  @tag :tmp_dir
  test "format-report formats every file a shell command changed, a failed command too", %{tmp_dir: dir} do
    # PostToolUse does not run when the tool fails, so the hook sits on PostToolUseFailure too; and
    # mix inside the file loop read its stdin, which was the rest of the list: one of six formatted
    host(dir)

    bash = %{
      tool_name: "Bash",
      session_id: "t#{System.unique_integer([:positive])}",
      tool_input: %{command: "sed"}
    }

    {_, 0} = report(Map.put(bash, :hook_event_name, "PreToolUse"), dir)
    backdate_format_mark(bash, dir)

    files = for n <- 1..3, do: Path.join(dir, "lib/m#{n}.ex")

    for {f, n} <- Enum.with_index(files, 1),
        do: File.write!(f, "defmodule M#{n} do\n  def   f(x), do: x\nend\n")

    {_, 0} = report(Map.put(bash, :hook_event_name, "PostToolUseFailure"), dir)
    for f <- files, do: assert(File.read!(f) =~ "  def f(x), do: x\n")
  end

  @tag :tmp_dir
  test "format-report keeps each shell command's own mark: a second call in flight does not move it", %{
    tmp_dir: dir
  } do
    host(dir)
    session = "t#{System.unique_integer([:positive])}"

    call = fn id ->
      %{tool_name: "Bash", session_id: session, tool_use_id: id, tool_input: %{command: "sed"}}
    end

    {_, 0} = report(Map.put(call.("a"), :hook_event_name, "PreToolUse"), dir)
    backdate_format_mark(call.("a"), dir)
    file = Path.join(dir, "lib/m.ex")
    File.write!(file, "defmodule M do\n  def   f(x), do: x\nend\n")
    File.touch!(file, System.os_time(:second) - 5)
    # call b starts after a wrote the file, before a ends
    {_, 0} = report(Map.put(call.("b"), :hook_event_name, "PreToolUse"), dir)

    {_, 0} = report(Map.put(call.("a"), :hook_event_name, "PostToolUse"), dir)
    assert File.read!(file) =~ "  def f(x), do: x\n"
  end

  @tag :tmp_dir
  test "a payload whose input or response is no object is answered, not a crash", %{tmp_dir: dir} do
    for event <- ["PreToolUse", "PostToolUse"], tool <- ["Read", "Bash", "Write"] do
      payload = %{
        "hook_event_name" => event,
        "tool_name" => tool,
        "session_id" => "odd",
        "cwd" => dir,
        "tool_input" => "text",
        "tool_response" => ["a list"]
      }

      assert Menard.Hook.run(payload, state_dir: dir) == :quiet
    end
  end

  @tag :tmp_dir
  test "a session standing in the user's home is not walked for what a shell command wrote", %{tmp_dir: dir} do
    # every file under ~ stat'ed after every Bash call; a project is where a session formats
    host(dir)
    file = Path.join(dir, "lib/m.ex")

    call = %{
      "tool_name" => "Bash",
      "session_id" => "home",
      "cwd" => dir,
      "tool_input" => %{"command" => "sed"}
    }

    hook = &Menard.Hook.run(Map.put(call, "hook_event_name", &1), state_dir: dir, home: &2)

    for {home, formatted?} <- [{dir, false}, {"/elsewhere", true}] do
      hook.("PreToolUse", home)
      backdate_format_mark(%{session_id: "home"}, dir)
      File.write!(file, "defmodule M do\n  def   f(x), do: x\nend\n")
      hook.("PostToolUse", home)
      assert File.read!(file) =~ "  def f(x), do: x\n" == formatted?
    end
  end

  @tag :tmp_dir
  test "format-report starts menard once per project for a shell command's files", %{
    tmp_dir: dir
  } do
    # one start per file (format 0.46s, credo 1.2s): a checkout of 100 files took ~170s, past the
    # hook's 60s, and the agent heard nothing
    host(dir)

    counting = counting()

    bash = fn cmd ->
      %{tool_name: "Bash", session_id: "t#{System.unique_integer([:positive])}", tool_input: %{command: cmd}}
    end

    call = bash.("sed")
    {_, 0} = report(Map.put(call, :hook_event_name, "PreToolUse"), dir, counting)
    backdate_format_mark(call, dir)
    files = for n <- 1..3, do: Path.join(dir, "lib/m#{n}.ex")

    for {f, n} <- Enum.with_index(files, 1),
        do: File.write!(f, "defmodule M#{n} do\n  def   f(x), do: x\nend\n")

    {out, 0} = report(Map.put(call, :hook_event_name, "PostToolUse"), dir, counting)
    for f <- files, do: assert(File.read!(f) =~ "  def f(x), do: x\n")
    assert out =~ "lib/m3.ex was reformatted"
    # the files the command wrote (the host's own mix.exs among them), in one call
    assert_received {:ran, "format", [_, _, _ | _]}
    refute_received {:ran, "format", _}
  end

  @tag :tmp_dir
  test "format-report leaves what git wrote alone, behind a cd or a -C: a worktree, a stash, a checkout",
       %{tmp_dir: dir} do
    # `cd DIR && git worktree add …` got past a check for a command that starts with git, and every
    # file git checked out was formatted: ~45 "Unknown dependency :phoenix" in a fixture with no deps
    host(dir)

    git = fn args ->
      {_, 0} = System.cmd("git", ["-C", dir, "-c", "user.name=t", "-c", "user.email=t@t" | args])
    end

    file = Path.join(dir, "lib/m.ex")
    unformatted = "defmodule M do\n  def   f(x), do: x\nend\n"
    File.write!(file, unformatted)
    git.(["add", "-A"])
    git.(["commit", "-qm", "m"])

    counting = counting()

    shell = fn cmd ->
      call = %{
        tool_name: "Bash",
        session_id: "t#{System.unique_integer([:positive])}",
        tool_input: %{command: cmd}
      }

      {_, 0} = report(Map.put(call, :hook_event_name, "PreToolUse"), dir, counting)
      backdate_format_mark(call, dir)
      {_, 0} = System.cmd("bash", ["-c", cmd], stderr_to_stdout: true)
      report(Map.put(call, :hook_event_name, "PostToolUse"), dir, counting)
    end

    assert {"", 0} = shell.("cd #{dir} && git worktree add -q #{dir}/wt")
    assert File.read!(Path.join(dir, "wt/lib/m.ex")) == unformatted

    File.write!(file, "defmodule M do\n  def   g(x), do: x\nend\n")
    git.(["stash", "-q"])
    assert {"", 0} = shell.("cd #{dir} && git stash pop -q")
    assert File.read!(file) =~ "def   g(x)"

    assert {"", 0} = shell.("git -C #{dir} checkout -q -- lib")
    assert File.read!(file) == unformatted
    refute_received {:ran, _, _}
  end

  @tag :tmp_dir
  test "format-report formats an edit a shell command made after a git command", %{tmp_dir: dir} do
    # the git in front made the whole command no one's edit, the sed after it included
    host(dir)
    file = Path.join(dir, "lib/m.ex")
    File.write!(file, "defmodule M do\n  def   f(x), do: x\nend\n")
    {_, 0} = System.cmd("git", ["-C", dir, "add", "-A"])

    # a suffix to -i is the one spelling GNU and BSD sed both take
    cmd = "git -C #{dir} checkout -q -b x && sed -i.orig 's/f(x)/g(x)/' #{file} && rm #{file}.orig"

    call = %{
      tool_name: "Bash",
      session_id: "t#{System.unique_integer([:positive])}",
      tool_input: %{command: cmd}
    }

    {_, 0} = report(Map.put(call, :hook_event_name, "PreToolUse"), dir)
    backdate_format_mark(call, dir)
    {_, 0} = System.cmd("bash", ["-c", cmd], stderr_to_stdout: true)
    {out, 0} = report(Map.put(call, :hook_event_name, "PostToolUse"), dir)
    assert out =~ "lib/m.ex was reformatted"
    assert File.read!(file) =~ "  def g(x), do: x\n"
  end

  @tag :tmp_dir
  test "under the hooks server credo is off the call's path: its notes come with the session's next answer",
       %{tmp_dir: dir} do
    # 2 s of CPU and up to 10 s of wall under load, paid at every write
    host(dir)
    File.write!(Path.join(dir, "mix.lock"), ~s(%{"credo": {:hex, :credo, "1.7.0"}}\n))

    linting = fn _dir, verb, _args ->
      case verb do
        "format" -> %{ok: true, failures: [], changed: []}
        "credo" -> %{ok: false, failures: [%{kind: "credo", at: "lib/m1.ex:1", message: "a nit"}]}
      end
    end

    session = "a#{System.unique_integer([:positive])}"

    payload = fn event, tool, input ->
      %{
        "hook_event_name" => event,
        "tool_name" => tool,
        "session_id" => session,
        "tool_use_id" => "t#{System.unique_integer([:positive])}",
        "cwd" => dir,
        "tool_input" => input
      }
    end

    file = Path.join(dir, "lib/m1.ex")
    File.write!(file, "defmodule M1 do\nend\n")
    edit = payload.("PostToolUse", "Write", %{"file_path" => file})
    answer = Menard.Hook.run(edit, state_dir: dir, run: linting, async: true)
    refute is_tuple(answer) and elem(answer, 1) =~ "a nit"

    # the next answer of the session carries it, once
    read = payload.("PostToolUse", "Read", %{"file_path" => Path.join(dir, "mix.exs")})

    later =
      Enum.find_value(1..40, fn _ ->
        case Menard.Hook.run(read, state_dir: dir, run: linting, async: true) do
          {:context, text} -> text
          :quiet -> Process.sleep(50) && nil
        end
      end)

    assert later =~ "credo, on lines you changed:\n  lib/m1.ex:1 a nit"
    assert Menard.Hook.run(read, state_dir: dir, run: linting, async: true) == :quiet

    # at the CLI door (no `async`), with the call, as before
    assert {:context, text} = Menard.Hook.run(edit, state_dir: dir, run: linting)
    assert text =~ "a nit"
  end

  @tag :tmp_dir
  test "an edit through menard's MCP tool is linted as a Write is", %{tmp_dir: dir} do
    host(dir)
    File.write!(Path.join(dir, "mix.lock"), ~s(%{"credo": {:hex, :credo, "1.7.0"}}\n))
    File.write!(Path.join(dir, "lib/m1.ex"), "defmodule M1 do\nend\n")
    test = self()

    linting = fn _dir, verb, args ->
      send(test, {:ran, verb, args})
      %{ok: false, failures: [%{kind: "credo", at: "lib/m1.ex:1", message: "a nit"}]}
    end

    call = %{
      "hook_event_name" => "PostToolUse",
      "tool_name" => "mcp__plugin_menard_menard__edit",
      "session_id" => "m#{System.unique_integer([:positive])}",
      "tool_use_id" => "c",
      "cwd" => dir,
      "tool_input" => %{"edits" => [%{"file" => "lib/m1.ex", "old" => "x", "new" => "y"}]}
    }

    assert {:context, text} = Menard.Hook.run(call, state_dir: dir, run: linting)
    assert text =~ "credo, on lines you changed:\n  lib/m1.ex:1 a nit"
    # menard formatted what it wrote: credo only
    assert_received {:ran, "credo", _}
    refute_received {:ran, "format", _}

    # with a `then`, the tool's own reply said it
    with_then = put_in(call, ["tool_input", "then"], "compile")
    assert :quiet = Menard.Hook.run(with_then, state_dir: dir, run: linting)
    refute_received {:ran, _, _}
  end

  @tag :tmp_dir
  test "menard's own edit with a then is not checked over: its reply said it", %{tmp_dir: dir} do
    file = Path.join(dir, "lib/a.ex")
    File.mkdir_p!(Path.dirname(file))
    write = fn -> File.write!(file, "defmodule A do\n") end

    assert {:problem, _} = shell_command(dir, "cat > lib/a.ex", write)

    assert :quiet =
             shell_command(dir, "cd #{dir} && #{Menard.bin()} edit --then compile - <<'EOF'", write)
  end

  @tag :tmp_dir
  test "menard's own edit with --no-format is not formatted after it", %{tmp_dir: dir} do
    file = Path.join(dir, "lib/a.ex")
    File.mkdir_p!(Path.dirname(file))
    wide = "defmodule A do\n  def   one, do: 1\nend\n"

    assert :quiet =
             shell_command(dir, "#{Menard.bin()} edit --no-format - <<'EOF'", fn ->
               File.write!(file, wide)
             end)

    assert File.read!(file) == wide
  end

  @tag :tmp_dir
  test "a take-up waits for the credo a hook left running, and does not purge under it", %{tmp_dir: dir} do
    host(dir)
    File.write!(Path.join(dir, "mix.lock"), ~s(%{"credo": {:hex, :credo, "1.7.0"}}\n))
    test = self()

    linting = fn _dir, verb, _args ->
      case verb do
        "format" ->
          %{ok: true, failures: [], changed: []}

        "credo" ->
          send(test, {:credo, self()})
          receive do: (:go -> %{ok: true, failures: []})
      end
    end

    file = Path.join(dir, "lib/m1.ex")
    File.write!(file, "defmodule M1 do\nend\n")

    edit = %{
      "hook_event_name" => "PostToolUse",
      "tool_name" => "Write",
      "session_id" => "s#{System.unique_integer([:positive])}",
      "tool_use_id" => "t1",
      "cwd" => dir,
      "tool_input" => %{"file_path" => file}
    }

    Menard.Hook.run(edit, state_dir: dir, run: linting, async: true)
    assert_receive {:credo, credo}, 5_000

    assert {:error, :busy} = Menard.Calls.alone(fn -> :took_up end, 100)

    send(credo, :go)
    assert {:ok, :took_up} = Menard.Calls.alone(fn -> :took_up end, 5_000)
  end

  @tag :tmp_dir
  test "format-report runs credo once over the files a call formatted, in a project that lints", %{
    tmp_dir: dir
  } do
    host(dir)
    File.write!(Path.join(dir, "mix.lock"), ~s(%{"credo": {:hex, :credo, "1.7.0"}}\n))

    test = self()

    linting = fn _dir, verb, args ->
      send(test, {:ran, verb, args})

      case verb do
        "format" -> %{ok: true, failures: [], changed: []}
        "credo" -> %{ok: false, failures: [%{kind: "credo", at: "lib/m2.ex:1", message: "a nit"}]}
      end
    end

    call = %{
      tool_name: "Bash",
      session_id: "t#{System.unique_integer([:positive])}",
      tool_input: %{command: "sed"}
    }

    {_, 0} = report(Map.put(call, :hook_event_name, "PreToolUse"), dir, linting)
    backdate_format_mark(call, dir)
    for n <- 1..2, do: File.write!(Path.join(dir, "lib/m#{n}.ex"), "defmodule M#{n} do\nend\n")

    {out, 0} = report(Map.put(call, :hook_event_name, "PostToolUse"), dir, linting)
    assert JSON.decode!(out)["hookSpecificOutput"]["additionalContext"] =~ "  lib/m2.ex:1 a nit"

    assert_received {:ran, "credo", ["--changed", "lib/m1.ex", "lib/m2.ex" | _] = args}
    refute "--strict" in args
    refute_received {:ran, "credo", _}

    # a project that gates with `credo --strict` is linted so at the write too: a check only strict
    # runs (AliasUsage) passed every edit, and failed the gate
    File.write!(
      Path.join(dir, "mix.exs"),
      File.read!(Path.join(dir, "mix.exs")) <> "# precommit: credo --strict\n"
    )

    call = %{call | session_id: "t#{System.unique_integer([:positive])}"}
    {_, 0} = report(Map.put(call, :hook_event_name, "PreToolUse"), dir, linting)
    backdate_format_mark(call, dir)
    File.write!(Path.join(dir, "lib/m3.ex"), "defmodule M3 do\nend\n")
    {_, 0} = report(Map.put(call, :hook_event_name, "PostToolUse"), dir, linting)
    assert_received {:ran, "credo", ["--changed" | _] = args}
    assert "--strict" in args
  end

  @tag :tmp_dir
  test "format-report leaves what git ignores alone: a test run's fixtures are no agent's edit", %{
    tmp_dir: dir
  } do
    # menard's own `run check` wrote broken-on-purpose fixtures under tmp/, and the hook named every
    # one as a file the agent had written and could not format
    host(dir)
    File.write!(Path.join(dir, ".gitignore"), "/tmp/\n")
    # a name git would print quoted and escaped, as menard's own test dirs are (`skipped silently — the`)
    File.mkdir_p!(Path.join(dir, "tmp/a — b"))

    bash = %{
      tool_name: "Bash",
      session_id: "t#{System.unique_integer([:positive])}",
      tool_input: %{command: "mix test"}
    }

    {_, 0} = report(Map.put(bash, :hook_event_name, "PreToolUse"), dir)
    backdate_format_mark(bash, dir)
    File.write!(Path.join(dir, "tmp/a — b/bad.ex"), "defmodule Bad do\n  def f(x, do: x\nend\n")
    File.write!(Path.join(dir, "lib/ok.ex"), "defmodule Ok do\n  def   f(x), do: x\nend\n")

    {out, 0} = report(Map.put(bash, :hook_event_name, "PostToolUse"), dir)
    refute out =~ "bad.ex"
    assert File.read!(Path.join(dir, "lib/ok.ex")) =~ "  def f(x), do: x\n"
  end

  test "format-report leaves a fixture repo alone that sits where an enclosing repo ignores" do
    outer = Path.join(System.tmp_dir!(), "menard-hook-#{System.pid()}-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(outer) end)
    host(outer)
    File.write!(Path.join(outer, ".gitignore"), "/tmp/\n")
    fixture = Path.join(outer, "tmp/fixture")
    host(fixture)

    bash = %{
      tool_name: "Bash",
      session_id: "t#{System.unique_integer([:positive])}",
      tool_input: %{command: "mix test"}
    }

    {_, 0} = report(Map.put(bash, :hook_event_name, "PreToolUse"), outer)
    backdate_format_mark(bash, outer)
    File.write!(Path.join(fixture, "lib/bad.ex"), "defmodule Bad do\n  def f(x, do: x\nend\n")
    File.write!(Path.join(outer, "lib/ok.ex"), "defmodule Ok do\n  def   f(x), do: x\nend\n")

    {out, 0} = report(Map.put(bash, :hook_event_name, "PostToolUse"), outer)
    refute out =~ "bad.ex"
    assert File.read!(Path.join(outer, "lib/ok.ex")) =~ "  def f(x), do: x\n"
  end

  test "format-report formats a shell write in a linked worktree the enclosing checkout ignores" do
    outer = Path.join(System.tmp_dir!(), "menard-hook-#{System.pid()}-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(outer) end)
    host(outer)
    File.write!(Path.join(outer, ".gitignore"), "/.worktrees/\n")
    {_, 0} = System.cmd("git", ["-C", outer, "add", "-A"])

    {_, 0} =
      System.cmd("git", ["-C", outer, "-c", "user.email=a@b", "-c", "user.name=x", "commit", "-qm", "i"])

    tree = Path.join(outer, ".worktrees/t1")
    {_, 0} = System.cmd("git", ["-C", outer, "worktree", "add", "-q", tree])

    bash = %{
      tool_name: "Bash",
      session_id: "t#{System.unique_integer([:positive])}",
      tool_input: %{command: "cd .worktrees/t1 && cat > lib/ok.ex <<'EOF'"}
    }

    {_, 0} = report(Map.put(bash, :hook_event_name, "PreToolUse"), outer)
    backdate_format_mark(bash, outer)
    File.mkdir_p!(Path.join(tree, "lib"))
    File.write!(Path.join(tree, "lib/ok.ex"), "defmodule Ok do\n  def   f(x), do: x\nend\n")

    {_, 0} = report(Map.put(bash, :hook_event_name, "PostToolUse"), outer)
    assert File.read!(Path.join(tree, "lib/ok.ex")) =~ "  def f(x), do: x\n"
  end

  test "a shell command's sweep leaves a repo below the session's directory alone unless the command names it" do
    # two sessions under one folder of repos: the mark says when a file was written, not who wrote it
    outer = Path.join(System.tmp_dir!(), "menard-hook-#{System.pid()}-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(outer) end)
    for name <- ~w(mine mine-too theirs), do: host(Path.join(outer, name))
    unformatted = "defmodule M do\n  def   f(x), do: x\nend\n"

    bash = %{
      tool_name: "Bash",
      session_id: "t#{System.unique_integer([:positive])}",
      tool_input: %{command: "cd #{outer}/mine && sed -i s/a/b/ lib/m.ex; touch mine-too/lib/m.ex"}
    }

    {_, 0} = report(Map.put(bash, :hook_event_name, "PreToolUse"), outer)
    backdate_format_mark(bash, outer)
    for name <- ~w(mine mine-too theirs), do: File.write!(Path.join(outer, "#{name}/lib/m.ex"), unformatted)

    {out, 0} = report(Map.put(bash, :hook_event_name, "PostToolUse"), outer)
    assert File.read!(Path.join(outer, "mine/lib/m.ex")) =~ "  def f(x), do: x\n"
    assert File.read!(Path.join(outer, "mine-too/lib/m.ex")) =~ "  def f(x), do: x\n"
    assert File.read!(Path.join(outer, "theirs/lib/m.ex")) == unformatted
    refute out =~ "theirs"
  end

  test "format-report asks each file's own repo what git ignores, not the session's directory" do
    # a session whose cwd is no repo ran menard's suite: every fixture it wrote was named, and the
    # server kept a formatter warm for each
    outer = Path.join(System.tmp_dir!(), "menard-hook-#{System.pid()}-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(outer) end)
    repo = Path.join(outer, "repo")
    host(repo)
    File.write!(Path.join(repo, ".gitignore"), "/tmp/\n")
    File.mkdir_p!(Path.join(repo, "tmp/x"))

    bash = %{
      tool_name: "Bash",
      session_id: "t#{System.unique_integer([:positive])}",
      tool_input: %{command: "cd repo && mix test"}
    }

    {_, 0} = report(Map.put(bash, :hook_event_name, "PreToolUse"), outer)
    backdate_format_mark(bash, outer)
    File.write!(Path.join(repo, "tmp/x/bad.ex"), "defmodule Bad do\n  def f(x, do: x\nend\n")
    File.write!(Path.join(repo, "lib/ok.ex"), "defmodule Ok do\n  def   f(x), do: x\nend\n")

    {out, 0} = report(Map.put(bash, :hook_event_name, "PostToolUse"), outer)
    refute out =~ "bad.ex"
    assert File.read!(Path.join(repo, "lib/ok.ex")) =~ "  def f(x), do: x\n"
  end

  @tag :tmp_dir
  test "format-report with MENARD_HOOK_COMPILE names a compiler warning in the file written", %{tmp_dir: tmp} do
    # a project path with a regex's characters in it: `[x]` matched no path, and every warning dropped
    dir = Path.join(tmp, "p[x]")
    host(dir)
    file = Path.join(dir, "lib/w.ex")
    File.write!(file, "defmodule W do\n  def f(x) do\n    y = 1\n    x\n  end\nend\n")

    input = Path.join(dir, "payload.json")

    File.write!(
      input,
      JSON.encode!(%{
        hook_event_name: "PostToolUse",
        tool_name: "Write",
        cwd: dir,
        tool_input: %{file_path: file}
      })
    )

    {out, 0} =
      System.cmd("bash", ["-c", ~s(bash "$0" < "$1"), Path.join(@root, "hooks/format-report.sh"), input],
        env: [{"CLAUDE_PLUGIN_ROOT", @root}, {"MENARD_HOOK_COMPILE", "1"}]
      )

    assert JSON.decode!(out)["hookSpecificOutput"]["additionalContext"] =~
             ~s(lib/w.ex:3 variable "y" is unused)
  end

  # A host menard can format: a mix.exs and a formatter, nothing fetched
  defp host(dir) do
    File.mkdir_p!(Path.join(dir, "lib"))
    # its own repo: the tmp_dir sits under menard's tmp/, which git ignores
    {_, 0} = System.cmd("git", ["init", "-q", dir])

    File.write!(
      Path.join(dir, "mix.exs"),
      "defmodule Host.MixProject do\n  use Mix.Project\n  def project, do: [app: :host, version: \"0.1.0\"]\nend\n"
    )

    File.write!(Path.join(dir, ".formatter.exs"), "[inputs: [\"lib/**/*.ex\"]]")
  end

  @tag :tmp_dir
  test "format-report leaves a file a merge stopped on alone: git wrote its conflict markers", %{tmp_dir: dir} do
    # a merge (or a stash pop) that stops on a conflict stores the file, markers and all, as a blob
    # before writing it (git 2.55, checked): content the repo holds, so it is not formatted and named
    # back as not parsing. This holds that, against a rule keyed on the index or HEAD instead.
    host(dir)

    git = fn args ->
      System.cmd("git", ["-C", dir, "-c", "user.name=t", "-c", "user.email=t@t" | args],
        stderr_to_stdout: true
      )
    end

    file = Path.join(dir, "lib/m.ex")
    File.write!(file, "defmodule M do\n  def f(x), do: x\nend\n")
    {_, 0} = git.(["add", "-A"])
    {_, 0} = git.(["commit", "-qm", "m"])
    {_, 0} = git.(["checkout", "-qb", "other"])
    File.write!(file, "defmodule M do\n  def f(x), do: x + 1\nend\n")
    {_, 0} = git.(["commit", "-qam", "other"])
    {_, 0} = git.(["checkout", "-q", "-"])
    File.write!(file, "defmodule M do\n  def f(x), do: x + 2\nend\n")
    {_, 0} = git.(["commit", "-qam", "mine"])

    counting = counting()

    # -c merge.ff=false: forces a real merge commit so this box's global merge.ff=only
    # (set in CLAUDE.md) can't turn the conflict this test wants into a fast-forward refusal
    cmd = "cd #{dir} && git -c user.name=t -c user.email=t@t -c merge.ff=false merge -q other"

    call = %{
      tool_name: "Bash",
      session_id: "t#{System.unique_integer([:positive])}",
      tool_input: %{command: cmd}
    }

    {_, 0} = report(Map.put(call, :hook_event_name, "PreToolUse"), dir, counting)
    backdate_format_mark(call, dir)
    {_, 1} = System.cmd("bash", ["-c", cmd], stderr_to_stdout: true)

    assert {"", 0} = report(Map.put(call, :hook_event_name, "PostToolUse"), dir, counting)
    assert File.read!(file) =~ "<<<<<<<"
    refute_received {:ran, _, _}
  end

  @tag :tmp_dir
  test "format-report formats what a shell command wrote within the second of its mark", %{tmp_dir: dir} do
    # a stat's time is whole seconds: newer-than-the-mark missed every file a quick command wrote
    host(dir)

    bash = %{
      tool_name: "Bash",
      session_id: "t#{System.unique_integer([:positive])}",
      tool_input: %{command: "printf"}
    }

    {_, 0} = report(Map.put(bash, :hook_event_name, "PreToolUse"), dir, counting())
    file = Path.join(dir, "lib/m.ex")
    File.write!(file, "defmodule M do\n  def   f(x), do: x\nend\n")
    {out, 0} = report(Map.put(bash, :hook_event_name, "PostToolUse"), dir, counting())
    assert out =~ "lib/m.ex was reformatted"
    assert File.read!(file) =~ "  def f(x), do: x\n"
  end

  @tag :tmp_dir
  test "format-report leaves a file the project's formatter inputs do not take as it was written", %{
    tmp_dir: dir
  } do
    # another project's tests, written under eval/ as fixtures, must not come out in menard's style;
    # the project's own `mix format` never takes them
    host(dir)

    bash = %{
      tool_name: "Bash",
      session_id: "t#{System.unique_integer([:positive])}",
      tool_input: %{command: "printf"}
    }

    {_, 0} = report(Map.put(bash, :hook_event_name, "PreToolUse"), dir, counting())
    taken = Path.join(dir, "lib/m.ex")
    File.write!(taken, "defmodule M do\n  def   f(x), do: x\nend\n")
    fixture = Path.join(dir, "eval/hidden/test/a_test.exs")
    File.mkdir_p!(Path.dirname(fixture))
    File.write!(fixture, "defmodule ATest do\n  def   f(x), do: x\nend\n")
    {out, 0} = report(Map.put(bash, :hook_event_name, "PostToolUse"), dir, counting())
    assert out =~ "lib/m.ex was reformatted"
    refute out =~ "a_test.exs"
    assert File.read!(fixture) == "defmodule ATest do\n  def   f(x), do: x\nend\n"
  end

  @tag :tmp_dir
  test "format-report says a .formatter.exs that does not evaluate, not taken for one that leaves the file out",
       %{tmp_dir: dir} do
    host(dir)
    File.write!(Path.join(dir, ".formatter.exs"), ~s|raise "boom in the formatter file"|)

    bash = %{
      tool_name: "Bash",
      session_id: "t#{System.unique_integer([:positive])}",
      tool_input: %{command: "printf"}
    }

    {_, 0} = report(Map.put(bash, :hook_event_name, "PreToolUse"), dir, counting())
    File.write!(Path.join(dir, "lib/m.ex"), "defmodule M do\n  def   f(x), do: x\nend\n")
    {out, 2} = report(Map.put(bash, :hook_event_name, "PostToolUse"), dir, counting())
    assert out =~ "lib/m.ex"
    assert out =~ "boom in the formatter file"
  end

  @tag :tmp_dir
  test "format-report says a subdirectory's .formatter.exs that does not evaluate, by its path", %{
    tmp_dir: dir
  } do
    host(dir)

    File.write!(
      Path.join(dir, ".formatter.exs"),
      ~s|[inputs: ["lib/**/*.ex"], subdirectories: ["priv/*/migrations"]]|
    )

    migrations = Path.join(dir, "priv/repo/migrations")
    File.mkdir_p!(migrations)
    File.write!(Path.join(migrations, ".formatter.exs"), ~s|raise "boom in the migrations"|)

    bash = %{
      tool_name: "Bash",
      session_id: "t#{System.unique_integer([:positive])}",
      tool_input: %{command: "printf"}
    }

    {_, 0} = report(Map.put(bash, :hook_event_name, "PreToolUse"), dir, counting())
    File.write!(Path.join(dir, "lib/m.ex"), "defmodule M do\n  def   f(x), do: x\nend\n")
    {out, 2} = report(Map.put(bash, :hook_event_name, "PostToolUse"), dir, counting())
    assert out =~ "lib/m.ex"
    assert out =~ "priv/repo/migrations/.formatter.exs"
    assert out =~ "boom in the migrations"
  end

  @tag :tmp_dir
  test "the third Edit of a run is told of edit, once a session; a command between two Edits ends the run", %{
    tmp_dir: dir
  } do
    # Edits one after another, a model call each, and `edit` called in none
    host(dir)
    file = Path.join(dir, "lib/m.ex")
    File.write!(file, "defmodule M do\n  def f(x), do: x\nend\n")
    session = "t#{System.unique_integer([:positive])}"

    edit = fn tool ->
      call = %{
        hook_event_name: "PostToolUse",
        tool_name: tool,
        session_id: session,
        tool_input: %{file_path: file}
      }

      report(Map.put(call, :tool_use_id, "c#{System.unique_integer([:positive])}"), dir, counting())
    end

    bash = fn ->
      call = %{
        hook_event_name: "PreToolUse",
        tool_name: "Bash",
        session_id: session,
        tool_input: %{command: "ls"}
      }

      {"", 0} = report(Map.put(call, :tool_use_id, "c#{System.unique_integer([:positive])}"), dir, counting())
    end

    # two Edits, a command, two Edits: no run of three
    assert {"", 0} = edit.("Edit")
    assert {"", 0} = edit.("Edit")
    bash.()
    assert {"", 0} = edit.("Edit")
    # a Write is a new file's content, not a replacement: it neither counts nor ends the run
    assert {"", 0} = edit.("Write")
    assert {"", 0} = edit.("Edit")

    {out, 0} = edit.("Edit")
    context = JSON.decode!(out)["hookSpecificOutput"]["additionalContext"]
    assert context =~ "3 Edits in a row"
    assert context =~ "#{@root}/bin/menard edit --then test - <<'EOF'"

    # once: the fourth, and the next run of three, say nothing
    for _ <- 1..5, do: assert({"", 0} = edit.("Edit"))
    # no file of a call's writes is left behind
    assert Path.wildcard(Path.join(dir, "menard-written-*")) == []
  end

  @tag :tmp_dir
  test "every session is told at its start what is refused, and a script is refused before it runs", %{
    tmp_dir: dir
  } do
    host(dir)
    python = "python3 - <<'E'\nopen('lib/m.ex','w').write('x')\nE"

    call = fn event, tool, command ->
      %{
        hook_event_name: event,
        tool_name: tool,
        session_id: "s1",
        tool_use_id: "c1",
        tool_input: %{command: command}
      }
    end

    script = fn name, payload ->
      input = Path.join(dir, "payload-#{System.unique_integer([:positive])}.json")
      File.write!(input, JSON.encode!(Map.put(payload, :cwd, dir)))

      System.cmd("bash", ["-c", ~s(bash "$0" < "$1"), Path.join(@root, "hooks/#{name}"), input],
        env: [{"CLAUDE_PLUGIN_ROOT", @root}, {"TMPDIR", dir}],
        stderr_to_stdout: true
      )
    end

    # there is no setting: a ban that was off by default was one no session met
    {out, 0} = script.("session-start.sh", call.("SessionStart", nil, nil))
    start = JSON.decode!(out)["hookSpecificOutput"]
    assert start["hookEventName"] == "SessionStart"
    assert start["additionalContext"] =~ "There is no python"
    assert start["additionalContext"] =~ "#{@root}/bin/menard edit --then compile"
    assert start["additionalContext"] =~ "#{@root}/bin/menard clause get FILE NAME"

    for command <- [python, "python3 -c 'print(1)'"] do
      {out, 0} = script.("format-report.sh", call.("PreToolUse", "Bash", command))
      refusal = JSON.decode!(out)["hookSpecificOutput"]
      assert refusal["permissionDecision"] == "deny"
      assert refusal["permissionDecisionReason"] =~ "python3 does not run here"
      # a command refused is no command in flight: it left no mark to find files by
      refute File.exists?(Path.join(dir, "menard-format-s1-c1"))
    end
  end

  @tag :tmp_dir
  test "a subagent is told at its start what the session was: no SessionStart reaches it", %{tmp_dir: dir} do
    host(dir)

    payload = %{
      hook_event_name: "SubagentStart",
      session_id: "s1",
      agent_id: "a1",
      agent_type: "general-purpose"
    }

    assert {:context, text} =
             Menard.Hook.run(Map.new(payload, fn {k, v} -> {to_string(k), v} end) |> Map.put("cwd", dir),
               state_dir: dir
             )

    assert text =~ "There is no python"

    [%{"hooks" => [%{"command" => command}]}] =
      @root
      |> Path.join("hooks/hooks.json")
      |> File.read!()
      |> JSON.decode!()
      |> get_in(["hooks", "SubagentStart"])

    assert command =~ "hooks/subagent-start.sh"
    input = Path.join(dir, "payload.json")
    File.write!(input, JSON.encode!(Map.put(payload, :cwd, dir)))

    {out, 0} =
      System.cmd("bash", ["-c", ~s(bash "$0" < "$1"), Path.join(@root, "hooks/subagent-start.sh"), input],
        env: [{"CLAUDE_PLUGIN_ROOT", @root}, {"TMPDIR", dir}],
        stderr_to_stdout: true
      )

    said = JSON.decode!(out)["hookSpecificOutput"]
    assert said["hookEventName"] == "SubagentStart"
    assert said["additionalContext"] =~ "#{@root}/bin/menard edit --then compile"
  end

  @tag :tmp_dir
  test "a subagent sent to find a function's calls is refused before it starts, with the find that answers it",
       %{tmp_dir: dir} do
    payload = fn prompt ->
      %{
        "hook_event_name" => "PreToolUse",
        "tool_name" => "Agent",
        "session_id" => "a1",
        "tool_use_id" => "t1",
        "cwd" => dir,
        "tool_input" => %{"subagent_type" => "Explore", "prompt" => prompt}
      }
    end

    search = "Find every reference to Desk.Tickets.transition/2 in lib/ and test/, as file:line."
    assert {:deny, why} = Menard.Hook.run(payload.(search), state_dir: dir)
    assert why =~ "find calls Desk.Tickets.transition lib test"

    assert Menard.Hook.run(payload.("Summarize what this project does"), state_dir: dir) == :quiet
  end

  @tag :tmp_dir
  test "a session's start puts menard on its PATH, and every text then names it `menard`", %{tmp_dir: dir} do
    # the agent would type menard's absolute path on every call
    env = Path.join(dir, "env")

    payload = fn event, tool, input ->
      %{
        "hook_event_name" => event,
        "tool_name" => tool,
        "session_id" => "p1",
        "tool_use_id" => "t#{System.unique_integer([:positive])}",
        "cwd" => dir,
        "source" => "startup",
        "tool_input" => input
      }
    end

    assert {:context, text} =
             Menard.Hook.run(payload.("SessionStart", "", %{}), state_dir: dir, env_file: env)

    assert File.read!(env) == ~s(export PATH="#{Path.dirname(Menard.bin())}:$PATH"\n)
    assert text =~ "`menard edit --then compile - <<'EOF'`"

    # a session resumed starts again: its line once, an older plugin version's gone, another's kept
    stale = ~s(export PATH="/home/u/.claude/plugins/cache/menard/menard/0.0.1/bin:$PATH"\n)
    File.write!(env, "export OTHER=1\n" <> stale, [:append])
    assert {:context, _} = Menard.Hook.run(payload.("SessionStart", "", %{}), state_dir: dir, env_file: env)

    assert File.read!(env) == ~s(export OTHER=1\nexport PATH="#{Path.dirname(Menard.bin())}:$PATH"\n)
    refute text =~ Menard.bin()

    assert {:deny, why} =
             Menard.Hook.run(payload.("PreToolUse", "Bash", %{"command" => "python3 -c 'print(1)'"}),
               state_dir: dir
             )

    assert why =~ "with `menard edit --then compile - <<'EOF'`"
    refute why =~ Menard.bin()

    # no env file (another harness): the path, as before
    start = payload.("SessionStart", "", %{}) |> Map.put("session_id", "p2")
    assert {:context, text} = Menard.Hook.run(start, state_dir: dir, env_file: nil)
    assert text =~ Menard.bin()
  end

  @tag :tmp_dir
  test "menard's reply piped into a filter that ends the line runs bare, and the agent is told",
       %{tmp_dir: dir} do
    command = "timeout 580 bin/menard run check --in server 2>&1 | tail -c 1500"

    payload = %{
      "hook_event_name" => "PreToolUse",
      "tool_name" => "Bash",
      "session_id" => "u1",
      "tool_use_id" => "t1",
      "cwd" => dir,
      "tool_input" => %{"command" => command, "timeout" => 600_000}
    }

    assert {:rewrite, input, note} = Menard.Hook.run(payload, state_dir: dir)
    assert input == %{"command" => "timeout 580 bin/menard run check --in server 2>&1", "timeout" => 600_000}
    assert note =~ "`| tail -c 1500` was dropped"
    refute note =~ "\n"

    assert %{hookSpecificOutput: %{updatedInput: ^input, additionalContext: ^note}} =
             Menard.Hook.rewrite(input, note)
  end

  @tag :tmp_dir
  test "under auto mode a rewrite the user's rules would judge is a refusal that names what to run",
       %{tmp_dir: dir} do
    pre = fn command, mode ->
      Menard.Hook.run(
        %{
          "hook_event_name" => "PreToolUse",
          "tool_name" => "Bash",
          "session_id" => "a#{System.unique_integer([:positive])}",
          "tool_use_id" => "t1",
          "cwd" => dir,
          "permission_mode" => mode,
          "tool_input" => %{"command" => command}
        },
        state_dir: dir
      )
    end

    # auto mode reviewed the command as written, and gives no verdict on one a hook changed
    assert {:deny, why} = pre.("cd /x && bin/menard run test a.exs 2>&1 | head -30", "auto")
    assert why =~ "Run as `cd /x && bin/menard run test a.exs 2>&1`"
    assert {:deny, why} = pre.("cd /x && mix test 2>&1 | tail -5", "auto")
    assert why =~ ~r/Run as `cd \/x && \S*menard run test`/

    assert {:deny, why} = pre.("bin/menard run check | tail -5", "auto")
    assert why =~ "Run as `bin/menard run check`"

    # any other mode holds a rewrite to the user's rules
    assert {:rewrite, _, _} = pre.("cd /x && bin/menard run test a.exs | head -30", "default")
    assert {:rewrite, _} = pre.("cd /x && mix test 2>&1 | tail -5", "default")
  end

  @tag :tmp_dir
  test "the mcp_tool hook's `mode` is the harness's permission mode", %{tmp_dir: dir} do
    assert Enum.any?(Menard.Verbs.Hook.noun().fields, &match?({:mode, :string, _}, &1))

    pre = "hooks/hooks.json" |> File.read!() |> JSON.decode!() |> get_in(["hooks", "PreToolUse"])
    assert [%{"input" => %{"mode" => "${permission_mode}"}}] = Enum.flat_map(pre, & &1["hooks"])

    assert {:ok, %{deny: "Run as " <> _}} =
             Menard.Verbs.Hook.run(%{
               event: "PreToolUse",
               tool: "Bash",
               session: "m#{System.unique_integer([:positive])}",
               call: "t1",
               cwd: dir,
               mode: "auto",
               input: JSON.encode!(%{command: "cd /x && bin/menard run test a.exs | head"})
             })
  end

  test "a rewrite carries no permission decision: the user's own rules judge the command it runs" do
    decision = fn command ->
      Menard.Hook.rewrite(%{"command" => command}).hookSpecificOutput[:permissionDecision]
    end

    for command <- [
          "/p/bin/menard run test test/a_test.exs:12 --seed 0",
          "/p/bin/menard run check",
          "mise exec -- menard run test --slowest-modules 20",
          "mise exec -- rm -rf x; menard run test",
          "LD_PRELOAD=/x.so menard run test",
          "X=/p/menard run test",
          "rm -rf build && /p/bin/menard run test",
          "cd /w; /p/bin/menard run test",
          "/p/bin/menard run test `touch x`",
          "/p/bin/menard run test $(touch x)",
          "touch x; rm y; menard find calls A.b lib",
          "/p/bin/menard edit lib/a.ex"
        ] do
      assert decision.(command) == nil, command
    end
  end

  @tag :tmp_dir
  test "a session's first refusal carries what is so in it; one told at its start is not told again",
       %{tmp_dir: dir} do
    # a session that started before the plugin was enabled under it never got the start-of-session
    # text, and a resumed session is taken to have it from its start
    payload = fn session, event, input ->
      %{
        "hook_event_name" => event,
        "tool_name" => "Bash",
        "session_id" => session,
        "tool_use_id" => "t#{System.unique_integer([:positive])}",
        "cwd" => dir,
        "source" => "startup",
        "tool_input" => input
      }
    end

    bash = fn session, command ->
      Menard.Hook.run(payload.(session, "PreToolUse", %{"command" => command}), state_dir: dir)
    end

    assert {:deny, first} = bash.("s1", "python3 -c 'print(1)'")
    assert first =~ "python3 does not run here"
    assert first =~ "There is no python, perl, ruby or node in this session"
    assert first =~ "read whole"

    assert {:deny, second} = bash.("s1", "bin/menard run test | head -3 && echo done")
    assert second =~ "read whole"
    refute second =~ "There is no python"

    assert {:context, _} = Menard.Hook.run(payload.("s2", "SessionStart", %{}), state_dir: dir)
    assert {:deny, told} = bash.("s2", "python3 -c 'print(1)'")
    refute told =~ "There is no python, perl, ruby or node in this session"

    # a refusal of any kind is the one that tells: a subagent sent for a function's callers
    agent =
      payload.("s3", "PreToolUse", %{
        "subagent_type" => "Explore",
        "prompt" => "Find every reference to A.go/1 in lib/ and test/, as file:line."
      })
      |> Map.put("tool_name", "Agent")

    assert {:deny, first} = Menard.Hook.run(agent, state_dir: dir)
    assert first =~ "find calls A.go lib test"
    assert first =~ "There is no python, perl, ruby or node in this session"
    assert {:deny, second} = bash.("s3", "python3 -c 'print(1)'")
    refute second =~ "There is no python, perl, ruby or node in this session"
  end

  @tag :tmp_dir
  test "a module read again is answered with what changed since the last read, not read whole", %{
    tmp_dir: dir
  } do
    # a file read whole again is answered with the few lines that changed, not the file it had
    file = Path.join(dir, "lib/a.ex")
    File.mkdir_p!(Path.dirname(file))
    lines = for n <- 1..20, do: "  def f#{n}, do: #{n}\n"
    File.write!(file, "defmodule A do\n" <> Enum.join(lines) <> "end\n")

    read = fn event, input ->
      Menard.Hook.run(
        %{
          "hook_event_name" => event,
          "tool_name" => "Read",
          "session_id" => "r1",
          "tool_use_id" => "t#{System.unique_integer([:positive])}",
          "cwd" => dir,
          "tool_input" => Map.merge(%{"file_path" => file}, input)
        },
        state_dir: dir
      )
    end

    # the first read is read
    assert read.("PreToolUse", %{}) == :quiet
    read.("PostToolUse", %{})

    # again, unchanged: nothing to read
    assert {:deny, why} = read.("PreToolUse", %{})
    assert why =~ "lib/a.ex is unchanged since you read it"

    # a hash is kept, not a copy of the source
    [seen] = Path.wildcard(Path.join(dir, "menard-read-*"))
    assert File.read!(seen) == :crypto.hash(:sha256, File.read!(file))

    # shown as a "hook error", the answer would be taken for a failure and the Read asked again
    assert why =~ "This is the Read's answer, not an error"

    # a subagent of the session has read nothing its parent read: its context is its own
    assert Menard.Hook.run(
             %{
               "hook_event_name" => "PreToolUse",
               "tool_name" => "Read",
               "session_id" => "r1",
               "agent_id" => "sub-1",
               "cwd" => dir,
               "tool_input" => %{"file_path" => file}
             },
             state_dir: dir
           ) == :quiet

    # changed: read, and what it holds then is what was read (answered with a diff, it was read at
    # once anyway half the time)
    File.write!(file, String.replace(File.read!(file), "def f3, do: 3", "def f3, do: :three"))
    assert read.("PreToolUse", %{}) == :quiet
    read.("PostToolUse", %{})
    assert {:deny, why} = read.("PreToolUse", %{})
    assert why =~ "unchanged since you read it"

    # a part of it is read, as asked
    assert read.("PreToolUse", %{"offset" => 5, "limit" => 3}) == :quiet

    # rewritten past half its lines, the file itself is shorter to read than its diff
    File.write!(file, "defmodule A do\n  def g, do: 1\nend\n")
    assert read.("PreToolUse", %{}) == :quiet

    # not Elixir: read
    other = Path.join(dir, "notes.md")
    File.write!(other, "x\n")
    input = %{"file_path" => other}
    read.("PostToolUse", input)
    assert read.("PreToolUse", input) == :quiet
  end

  @tag :tmp_dir
  test "a module menard edited that was never read is read when asked", %{tmp_dir: dir} do
    # the harness's own Edit wants the file Read first: a Read refused as "unchanged since you read
    # it", of a file never read, left no way to it
    file = Path.join(dir, "lib/a.ex")
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "defmodule A do\n  def one, do: 1\nend\n")

    run = fn event, tool, input ->
      Menard.Hook.run(
        %{
          "hook_event_name" => event,
          "tool_name" => tool,
          "session_id" => "k1",
          "tool_use_id" => "t#{System.unique_integer([:positive])}",
          "cwd" => dir,
          "tool_input" => input
        },
        state_dir: dir
      )
    end

    edit = %{"edits" => [%{"file" => "lib/a.ex", "old" => "1", "new" => "2"}], "then" => "compile"}
    run.("PostToolUse", "mcp__plugin_menard_menard__edit", edit)
    assert run.("PreToolUse", "Read", %{"file_path" => file}) == :quiet
  end

  @tag :tmp_dir
  test "a module the agent wrote since its read is no news to it: a read again answers unchanged", %{
    tmp_dir: dir
  } do
    # a file read then edited by the agent, read again, is not answered with its own edit as what
    # had changed; what it wrote, and what the formatter did after (reported to it), it knows
    file = Path.join(dir, "lib/r.ex")
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "defmodule R do\n  def a, do: 1\nend\n")

    hook = fn event, tool, input ->
      Menard.Hook.run(
        %{
          "hook_event_name" => event,
          "tool_name" => tool,
          "session_id" => "k1",
          "tool_use_id" => "t#{System.unique_integer([:positive])}",
          "cwd" => dir,
          "tool_input" => input,
          "tool_response" => %{}
        },
        state_dir: dir,
        run: fn _dir, _verb, _args -> %{ok: true, failures: [], changed: []} end
      )
    end

    hook.("PostToolUse", "Read", %{"file_path" => file})

    # its own Edit
    File.write!(file, "defmodule R do\n  def a, do: 2\nend\n")
    hook.("PostToolUse", "Edit", %{"file_path" => file})
    assert {:deny, why} = hook.("PreToolUse", "Read", %{"file_path" => file})
    assert why =~ "unchanged since you read it"

    # menard's edit, over MCP
    File.write!(file, "defmodule R do\n  def a, do: 3\nend\n")

    hook.("PostToolUse", "mcp__plugin_menard_menard__edit", %{
      "edits" => [%{"file" => "lib/r.ex", "old" => "2", "new" => "3"}]
    })

    assert {:deny, why} = hook.("PreToolUse", "Read", %{"file_path" => file})
    assert why =~ "unchanged since you read it"
  end

  @tag :tmp_dir
  test "the old command-hook wiring run under Claude Code says once to restart it", %{tmp_dir: dir} do
    # the wiring calls the MCP server: this script run under Claude Code (CLAUDE_PLUGIN_ROOT) is a
    # stale one, and says once to restart
    root = Path.expand(".")

    hook = fn session ->
      payload =
        JSON.encode!(%{
          hook_event_name: "PostToolUse",
          tool_name: "Bash",
          session_id: session,
          cwd: dir,
          tool_input: %{command: "ls"}
        })

      {out, 0} =
        System.cmd("sh", ["-c", ~s(printf '%s' "$P" | bash hooks/format-report.sh)],
          env: [{"P", payload}, {"CLAUDE_PLUGIN_ROOT", root}, {"TMPDIR", dir}],
          cd: root
        )

      out
    end

    session = "stale#{System.unique_integer([:positive])}"
    assert hook.(session) =~ "restart Claude Code"
    refute hook.(session) =~ "restart Claude Code"
  end

  @tag :tmp_dir
  test "the session's start says what is so once, not again on a resume", %{tmp_dir: dir} do
    # reads are not refused, and the verbs are there when wanted, not the required path
    start = fn source ->
      Menard.Hook.run(
        %{"hook_event_name" => "SessionStart", "source" => source, "session_id" => "s", "cwd" => dir},
        state_dir: dir
      )
    end

    assert {:context, text} = start.("startup")
    assert text =~ "--then compile"
    refute text =~ "are refused"
    assert {:context, _} = start.("compact")
    assert start.("resume") == :quiet
  end

  @tag :tmp_dir
  test "after a compaction a file read before is read again", %{tmp_dir: dir} do
    # compacted, what was read is out of the context: a Read of it is no reread
    file = Path.join(dir, "lib/c.ex")
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "defmodule C do\nend\n")

    read = fn event ->
      Menard.Hook.run(
        %{
          "hook_event_name" => event,
          "tool_name" => "Read",
          "session_id" => "c1",
          "cwd" => dir,
          "tool_use_id" => "t#{System.unique_integer([:positive])}",
          "tool_input" => %{"file_path" => file}
        },
        state_dir: dir
      )
    end

    read.("PostToolUse")
    assert {:deny, _} = read.("PreToolUse")

    Menard.Hook.run(
      %{"hook_event_name" => "SessionStart", "source" => "compact", "session_id" => "c1", "cwd" => dir},
      state_dir: dir
    )

    assert read.("PreToolUse") == :quiet
  end

  @tag :tmp_dir
  test "a session's start sweeps menard's files a week old", %{tmp_dir: dir} do
    # A session's start sweeps what is a week old
    old = System.os_time(:second) - 8 * 24 * 3600
    mark = Path.join(dir, "menard-touched-oldsession")
    recent = Path.join(dir, "menard-touched-thissession")
    File.write!(mark, "")
    File.write!(recent, "")
    File.touch!(mark, old)

    name = "sweep-test-#{System.pid()}-#{System.unique_integer([:positive])}"
    logs = Path.join(Menard.log_dir(), name)

    File.mkdir_p!(logs)
    File.write!(Path.join(logs, "x.log"), "")
    File.touch!(Path.join(logs, "x.log"), old)
    File.touch!(logs, old)

    Menard.Hook.run(
      %{"hook_event_name" => "SessionStart", "source" => "startup", "session_id" => "s", "cwd" => dir},
      state_dir: dir
    )

    refute File.exists?(mark)
    assert File.exists?(recent)
    refute File.exists?(logs)

    # once a day: every start stat'ed every run log there is, thousands, through the one file server
    File.write!(mark, "")
    File.touch!(mark, old)

    Menard.Hook.run(
      %{"hook_event_name" => "SessionStart", "source" => "startup", "session_id" => "t", "cwd" => dir},
      state_dir: dir
    )

    assert File.exists?(mark)
  end

  @tag :tmp_dir
  test "a session's end takes its marks with it, and a resume puts back what it was told", %{tmp_dir: dir} do
    # headless sessions each leave a told and a path mark
    hook = fn event, session, extra ->
      Menard.Hook.run(Map.merge(%{"hook_event_name" => event, "session_id" => session, "cwd" => dir}, extra),
        state_dir: dir
      )
    end

    hook.("SessionStart", "gone", %{"source" => "startup"})
    hook.("SessionStart", "other", %{"source" => "startup"})
    assert Path.wildcard(Path.join(dir, "menard-*-gone")) != []

    assert hook.("SessionEnd", "gone", %{"reason" => "other"}) == :quiet
    assert Path.wildcard(Path.join(dir, "menard-*gone*")) == []
    assert File.exists?(Path.join(dir, "menard-told-other"))

    # an end that names no session takes no other session's marks
    assert hook.("SessionEnd", "", %{"reason" => "other"}) == :quiet
    assert File.exists?(Path.join(dir, "menard-told-other"))

    # resumed after its end: it was told at its start, and is not told again on a refusal
    assert hook.("SessionStart", "gone", %{"source" => "resume"}) == :quiet
    assert File.exists?(Path.join(dir, "menard-told-gone"))
  end

  @tag :tmp_dir
  test "the session-end hook removes the session's marks without starting menard", %{tmp_dir: dir} do
    # SessionEnd is cut short in a headless session, and menard's own start is ~2 s. A root whose
    # bin/menard would hang proves the hook needs none
    root = Path.join(dir, "plugin")
    File.mkdir_p!(Path.join(root, "bin"))
    File.write!(Path.join(root, "bin/menard"), "#!/usr/bin/env bash\nsleep 30\n")
    File.chmod!(Path.join(root, "bin/menard"), 0o755)

    for name <- ~w(told-gone path-gone read-x-gone format-gone-call told-other),
        do: File.write!(Path.join(dir, "menard-" <> name), "")

    payload = Path.join(dir, "payload.json")
    File.write!(payload, ~s({"hook_event_name":"SessionEnd","session_id":"gone","reason":"other"}))

    {_, 0} =
      System.cmd("bash", ["-c", ~s(bash "$0" < "$1"), Path.join(@root, "hooks/session-end.sh"), payload],
        env: [{"TMPDIR", dir}, {"CLAUDE_PLUGIN_ROOT", root}]
      )

    assert Path.wildcard(Path.join(dir, "menard-*gone*")) == []
    assert File.exists?(Path.join(dir, "menard-told-other"))
  end

  @tag :tmp_dir
  test "a session whose hooks server is not running is told so, once, at its second prompt", %{tmp_dir: dir} do
    # the door (Menard.Door) is the server's sign of life: a port that answers
    prompt = fn session ->
      payload = Path.join(dir, "payload.json")
      File.write!(payload, ~s({"hook_event_name":"UserPromptSubmit","session_id":"#{session}"}))

      {out, 0} =
        System.cmd("bash", ["-c", ~s(bash "$0" < "$1"), Path.join(@root, "hooks/server-up.sh"), payload],
          env: [{"TMPDIR", dir}]
        )

      out
    end

    # the first prompt is before the servers connect; the second finds no door and names what is off
    assert prompt.("down") == ""
    out = prompt.("down")
    assert out =~ "has no door of its own"
    assert out =~ "connected, only the door is missing"
    assert out =~ "formatted"
    assert out =~ "python"
    assert prompt.("down") == ""

    # a door that greets and says its MCP session is alive is a server up; a door whose port
    # refuses is a server killed
    doors = Menard.Door.dir(dir)
    File.mkdir_p!(doors)
    {listen, port} = door("0")
    File.write!(Path.join(doors, "menard-door-up"), "#{port}\n#{dir}\ntoken\n")
    prompt.("up")
    assert prompt.("up") == ""

    # a session's id changed under its server: the door is under the harness's pid, an ancestor's
    File.write!(Path.join(doors, "menard-door-#{System.pid()}"), "#{port}\n#{dir}\ntoken\n")
    prompt.("cleared")
    assert prompt.("cleared") == ""
    File.rm!(Path.join(doors, "menard-door-#{System.pid()}"))

    # a port that takes the connection and says nothing (a wedged VM), and a door whose MCP session
    # ended: neither answers a hook
    for {session, answer} <- [{"wedged", nil}, {"expired", "1"}] do
      {_listen, port} = door(answer)
      File.write!(Path.join(doors, "menard-door-#{session}"), "#{port}\n#{dir}\ntoken\n")
      prompt.(session)
      out = prompt.(session)
      assert out =~ "hooks server is not running"
      refute out =~ "only the door is missing"
    end

    # a server started before the door knew `alive` answers that it has no such task: it is up
    {_listen, port} = door(~s(** \(Mix.NoTaskError\) The task "menard.alive" could not be found))
    File.write!(Path.join(doors, "menard-door-older"), "#{port}\n#{dir}\ntoken\n")
    prompt.("older")
    assert prompt.("older") == ""

    :gen_tcp.close(listen)
    assert prompt.("up") =~ "hooks server is not running"
  end

  @tag :tmp_dir
  test "a door that answers, in a directory that is not the user's, is no server up", %{tmp_dir: dir} do
    # `id` says 4242: the door directory menard-4242 is this user's, so not 4242's
    stub = Path.join(dir, "stub")
    File.mkdir_p!(stub)
    File.write!(Path.join(stub, "id"), "#!/bin/sh\necho 4242\n")
    File.chmod!(Path.join(stub, "id"), 0o755)
    doors = Path.join(dir, "menard-4242")
    File.mkdir_p!(doors)
    {listen, port} = door("0")
    File.write!(Path.join(doors, "menard-door-foreign"), "#{port}\n#{dir}\ntoken\n")
    payload = Path.join(dir, "payload.json")
    File.write!(payload, ~s({"hook_event_name":"UserPromptSubmit","session_id":"foreign"}))

    prompt = fn ->
      {out, 0} =
        System.cmd("bash", ["-c", ~s(bash "$0" < "$1"), Path.join(@root, "hooks/server-up.sh"), payload],
          env: [{"TMPDIR", dir}, {"PATH", stub <> ":" <> System.get_env("PATH")}]
        )

      out
    end

    assert prompt.() == ""
    assert prompt.() =~ "only the door is missing"
    :gen_tcp.close(listen)
  end

  # a door's port: each connection greeted and given `answer` as its `alive` (0 a session that takes
  # calls, 1 one that ended); with none, taken and never answered
  defp door(answer) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, port} = :inet.port(listen)
    spawn(fn -> greet(listen, answer) end)
    {listen, port}
  end

  defp greet(listen, answer) do
    with {:ok, socket} <- :gen_tcp.accept(listen) do
      if answer, do: :gen_tcp.send(socket, ["menard\n", 0, 0, answer, "\n"])
      greet(listen, answer)
    end
  end

  # the real run verbs, each call sent to the test as `{:ran, verb, args}`
  defp counting do
    test = self()

    fn dir, verb, args ->
      send(test, {:ran, verb, args})
      Menard.Run.result(dir, verb, args)
    end
  end

  defp report(payload, dir, root \\ @root)

  # With a run function in place of a plugin root, the hook runs here, in this process, and answers
  # as its script would: what it formats and lints with is the test's to count or to stub.
  defp report(payload, dir, run) when is_function(run) do
    payload = payload |> Map.put(:cwd, dir) |> JSON.encode!() |> JSON.decode!()

    case Menard.Hook.run(payload, state_dir: dir, run: run) do
      :quiet -> {"", 0}
      {:context, text} -> {JSON.encode!(Menard.Hook.context(text, payload["hook_event_name"])), 0}
      {:problem, text} -> {text, 2}
    end
  end

  defp report(payload, dir, root) do
    input = Path.join(dir, "payload-#{System.unique_integer([:positive])}.json")
    File.write!(input, JSON.encode!(Map.put(payload, :cwd, dir)))

    # paths as arguments, never inside the -c string: a tmp_dir holds the test's name, quotes and all
    System.cmd("bash", ["-c", ~s(bash "$0" < "$1"), Path.join(@root, "hooks/format-report.sh"), input],
      env: [{"CLAUDE_PLUGIN_ROOT", root}, {"TMPDIR", dir}],
      stderr_to_stdout: true
    )
  end

  # the mark a shell command's PreToolUse left, dated back: what the command writes is newer without
  # waiting out find's second
  defp backdate_format_mark(%{session_id: session} = call, dir) do
    mark = "menard-format-#{session}-#{Map.get(call, :tool_use_id, "none")}"
    File.touch!(Path.join(dir, mark), System.os_time(:second) - 10)
  end
end
