defmodule Menard.MCPReplacedTest do
  # A plugin reinstall replaces the install's directory under the servers of every open session,
  # and Claude Code does not start again a server that stopped. So the server goes on: from the
  # code it has loaded while the new install is not there yet, from the new install once it is.
  use ExUnit.Case, async: true

  import Menard.Test.Checkout

  alias Menard.MCP.Reply
  alias Menard.Test.SharedVM

  @moduletag timeout: 300_000
  @moduletag :tmp_dir

  defp answer(port, id) do
    receive do
      {^port, {:data, {_eol, line}}} -> if line =~ ~s("id":#{id}), do: line, else: answer(port, id)
      {^port, {:exit_status, status}} -> flunk("the server exited #{status} before it answered #{id}")
    end
  end

  # a server that died says why: its stderr, kept beside the test's files
  defp tell(port, line, stderr) do
    Port.command(port, line)
  rescue
    ArgumentError -> flunk("the server is gone:\n" <> File.read!(stderr))
  end

  defp hook(id, dir) do
    arguments = %{
      hook_event_name: "PreToolUse",
      tool: "Bash",
      session_id: "replaced",
      cwd: dir,
      tool_input: %{command: "ls"}
    }

    JSON.encode!(%{
      jsonrpc: "2.0",
      id: id,
      method: "tools/call",
      params: %{name: "hook", arguments: arguments}
    }) <>
      "\n"
  end

  test "the newest mtime skips a file that vanished between listing and stat", %{tmp_dir: dir} do
    kept = Path.join(dir, "kept.ex")
    File.write!(kept, "")
    mtime = File.stat!(kept, time: :posix).mtime

    assert Reply.newest_mtime([Path.join(dir, "gone.ex"), kept]) == mtime
    assert Reply.newest_mtime([Path.join(dir, "gone.ex")]) == 0
  end

  test "a hooks server whose install is replaced under it goes on answering", %{tmp_dir: dir} do
    copy = checkout_copy!(dir)
    stderr = Path.join(dir, "stderr")

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        {:line, 65_536},
        args: ["-c", ~S[exec "$BIN" mcp --hooks 2>"$ERR"]],
        cd: copy,
        env: [
          {~c"BIN", String.to_charlist(Path.join(copy, "bin/menard"))},
          {~c"ERR", String.to_charlist(stderr)},
          {~c"MIX_ENV", ~c"dev"},
          {~c"MENARD_LOG_LEVEL", ~c"info"},
          {~c"TMPDIR", String.to_charlist(SharedVM.tmp!(Path.join(dir, "tmp")))}
        ]
      ])

    initialize = %{
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: %{protocolVersion: "2025-06-18", capabilities: %{}, clientInfo: %{name: "t", version: "0"}}
    }

    Port.command(port, JSON.encode!(initialize) <> "\n")
    answer(port, 1)
    Port.command(port, JSON.encode!(%{jsonrpc: "2.0", method: "notifications/initialized"}) <> "\n")
    Port.command(port, hook(2, dir))
    assert answer(port, 2) =~ ~s("isError":false)

    # the reinstall, under way: another directory where the server's was, nothing in it yet
    File.rename!(copy, copy <> "-before")
    File.mkdir_p!(copy)
    tell(port, hook(3, dir), stderr)
    assert answer(port, 3) =~ ~s("isError":false)

    # and done: the install is there again, as other files
    File.rm_rf!(copy)
    File.cp_r!(copy <> "-before", copy)
    tell(port, hook(4, dir), stderr)
    assert answer(port, 4) =~ ~s("isError":false)
    tell(port, hook(5, dir), stderr)
    assert answer(port, 5) =~ ~s("isError":false)
  end

  defp installed!(config, path) do
    File.mkdir_p!(Path.join(config, "plugins"))

    File.write!(
      Path.join(config, "plugins/installed_plugins.json"),
      JSON.encode!(%{version: 2, plugins: %{"menard@menard" => [%{scope: "user", installPath: path}]}})
    )
  end

  defp call(id, tool, arguments) do
    JSON.encode!(%{
      jsonrpc: "2.0",
      id: id,
      method: "tools/call",
      params: %{name: tool, arguments: arguments}
    }) <> "\n"
  end

  defp start!(dir, install, project, config, mode \\ ["mcp"], env \\ []) do
    stderr = Path.join(dir, "stderr")
    tmp = SharedVM.tmp!(Path.join(dir, "tmp"))
    env = Enum.uniq_by(env ++ [{"TMPDIR", tmp}], &elem(&1, 0))

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        {:line, 65_536},
        args: ["-c", ~S[exec "$BIN" "$@" 2>"$ERR"], "sh" | mode],
        cd: install,
        env:
          [
            {~c"BIN", String.to_charlist(Path.join(install, "bin/menard"))},
            {~c"ERR", String.to_charlist(stderr)},
            {~c"MIX_ENV", ~c"dev"},
            {~c"MENARD_ROOT", String.to_charlist(project)},
            {~c"CLAUDE_CONFIG_DIR", String.to_charlist(config)},
            {~c"CLAUDE_CODE_SESSION_ID", ~c""}
          ] ++ Enum.map(env, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
      ])

    initialize = %{
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: %{protocolVersion: "2025-06-18", capabilities: %{}, clientInfo: %{name: "t", version: "0"}}
    }

    Port.command(port, JSON.encode!(initialize) <> "\n")
    answer(port, 1)
    Port.command(port, JSON.encode!(%{jsonrpc: "2.0", method: "notifications/initialized"}) <> "\n")
    {port, stderr}
  end

  # A module unchanged by the first update stays loaded from the first install; the second update
  # must still replace it, or the server answers from one module of the second install and one of
  # the first.
  test "a server updated twice runs the second install, not a module left from the first", %{
    tmp_dir: dir
  } do
    plugin = Path.join(dir, "cache/menard")
    File.mkdir_p!(plugin)
    first = Path.join(plugin, "1.0.0")
    File.rename!(checkout_copy!(dir), first)
    second = Path.join(plugin, "2.0.0")
    {_, 0} = System.cmd("cp", ["-a", first, second])
    third = Path.join(plugin, "3.0.0")
    {_, 0} = System.cmd("cp", ["-a", second, third])
    mcp = Path.join(third, "lib/menard/mcp.ex")
    File.write!(mcp, String.replace(File.read!(mcp), "\\n\#{tool} takes: ", "\\n\#{tool} (3.0.0) takes: "))
    mix = Path.join(third, "mix.exs")
    File.write!(mix, Regex.replace(~r/@version "[^"]*"/, File.read!(mix), ~s(@version "3.0.0")))

    config = Path.join(dir, "config")
    installed!(config, first)
    project = Path.join(dir, "project")
    File.mkdir_p!(project)
    File.write!(Path.join(project, "a.ex"), "defmodule A do\n  def one, do: 1\nend\n")
    {port, stderr} = start!(dir, first, project, config)
    tell(port, call(2, "outline", %{file: "a.ex"}), stderr)
    assert answer(port, 2) =~ "def one"

    installed!(config, second)
    tell(port, call(3, "outline", %{file: "a.ex"}), stderr)
    assert answer(port, 3) =~ "def one"

    installed!(config, third)
    tell(port, call(4, "outline", %{file: "a.ex"}), stderr)
    assert answer(port, 4) =~ "def one"
    tell(port, call(5, "outline", %{nope: 1}), stderr)
    assert answer(port, 5) =~ "outline (3.0.0) takes: "
  end

  test "an update whose build fails is tried once, not on every call", %{tmp_dir: dir} do
    plugin = Path.join(dir, "cache/menard")
    File.mkdir_p!(plugin)
    old = Path.join(plugin, "1.0.0")
    File.rename!(checkout_copy!(dir), old)
    broken = Path.join(plugin, "2.0.0")
    tries = Path.join(dir, "tries")
    File.mkdir_p!(Path.join(broken, "bin"))
    File.write!(Path.join(broken, "bin/menard"), "#!/bin/sh\necho try >> #{tries}\nexit 1\n")
    File.chmod!(Path.join(broken, "bin/menard"), 0o755)

    config = Path.join(dir, "config")
    installed!(config, broken)
    project = Path.join(dir, "project")
    File.mkdir_p!(project)
    File.write!(Path.join(project, "a.ex"), "defmodule A do\n  def one, do: 1\nend\n")
    {port, stderr} = start!(dir, old, project, config)

    for id <- 2..4 do
      tell(port, call(id, "outline", %{file: "a.ex"}), stderr)
      assert answer(port, id) =~ "def one"
    end

    assert File.read!(tries) == "try\n"
  end

  # Each version of a plugin installs to a directory of its own beside the last, and the last stays
  # One install pair serves both: a server (the shell's `menard` is the launcher of the install the
  # session started with, so only the session's own server knows what it runs now) takes the new
  # install up on its next call, and `menard version` says it is behind until it has.
  test "a server whose plugin is updated answers from the new version; `menard version` says behind until then",
       %{tmp_dir: dir} do
    plugin = Path.join(dir, "cache/menard")
    File.mkdir_p!(plugin)
    old = Path.join(plugin, "1.0.0")
    File.rename!(checkout_copy!(dir), old)
    new = Path.join(plugin, "2.0.0")
    {_, 0} = System.cmd("cp", ["-a", old, new])
    mcp = Path.join(new, "lib/menard/mcp.ex")
    File.write!(mcp, String.replace(File.read!(mcp), "\\n\#{tool} takes: ", "\\n\#{tool} (2.0.0) takes: "))
    mix = Path.join(new, "mix.exs")
    File.write!(mix, Regex.replace(~r/@version "[^"]*"/, File.read!(mix), ~s(@version "2.0.0")))

    config = Path.join(dir, "config")
    installed!(config, old)
    project = Path.join(dir, "project")
    File.mkdir_p!(project)
    File.write!(Path.join(project, "a.ex"), "defmodule A do\n  def one, do: 1\nend\n")

    outline_dir = Path.join(dir, "outline")
    File.mkdir_p!(outline_dir)
    {port, stderr} = start!(outline_dir, old, project, config)
    tell(port, call(2, "outline", %{file: "a.ex"}), stderr)
    assert answer(port, 2) =~ "def one"
    tell(port, call(3, "outline", %{nope: 1}), stderr)
    assert answer(port, 3) =~ "outline takes: "

    hooks_dir = Path.join(dir, "hooks")
    File.mkdir_p!(hooks_dir)
    session = [{"CLAUDE_CODE_SESSION_ID", "behind"}, {"TMPDIR", Path.join(hooks_dir, "tmp")}]
    File.mkdir_p!(Path.join(hooks_dir, "tmp"))
    {hooks_port, hooks_stderr} = start!(hooks_dir, old, project, config, ["mcp", "--hooks"], session)

    hook = fn id ->
      call(id, "hook", %{
        hook_event_name: "PreToolUse",
        tool: "Bash",
        session_id: "behind",
        cwd: project,
        tool_input: %{command: "ls"}
      })
    end

    tell(hooks_port, hook.(2), hooks_stderr)
    assert answer(hooks_port, 2) =~ ~s("isError":false)

    version = fn ->
      {out, 0} =
        System.cmd(Path.join(old, "bin/menard"), ["version"],
          cd: project,
          env: [{"MIX_ENV", "dev"}, {"MENARD_CWD", project}, {"CLAUDE_CONFIG_DIR", config} | session]
        )

      out
    end

    installed!(config, new)
    assert version.() =~ ~r/^this session's server: menard \S+ on Elixir .*, behind the installed 2\.0\.0\n$/

    tell(port, call(4, "outline", %{file: "a.ex"}), stderr)
    assert answer(port, 4) =~ "def one"
    tell(port, call(5, "outline", %{nope: 1}), stderr)
    assert answer(port, 5) =~ "outline (2.0.0) takes: "

    tell(hooks_port, hook.(3), hooks_stderr)
    assert answer(hooks_port, 3) =~ ~s("isError":false)
    assert version.() =~ ~r/^this session's server: menard 2\.0\.0 on Elixir [^,]*\n$/
  end
end
