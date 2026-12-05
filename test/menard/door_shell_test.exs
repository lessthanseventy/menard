defmodule Mix.Tasks.Menard.Held do
  @moduledoc false
  use Mix.Task
  @impl true
  def run(_args) do
    send(:door_held_test, {:held, self()})
    receive do: (:go -> Mix.shell().info("let go"))
  end
end

defmodule Menard.DoorShellTest do
  # What a verb says reaches the door's caller through Mix's one global shell, as the hooks
  # sessions are in global registries: not async. Every other door test is in Menard.DoorTest.
  use Menard.Test.DoorCase, async: false

  alias Menard.MCP.Hooks
  alias Menard.MCP.Socket
  alias Mix.Shell

  setup do
    # as the hooks server runs: a task's `info` and `error` are messages to the process that ran it
    shell = Mix.shell()
    Mix.shell(Shell.Process)
    on_exit(fn -> Mix.shell(shell) end)
  end

  @initialize ~s({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}})

  @initialized ~s({"jsonrpc":"2.0","method":"notifications/initialized"})

  @tools ~s({"jsonrpc":"2.0","id":2,"method":"tools/list"})

  test "a session's door is under its harness's pid too: a session id changed since still finds it", ctx do
    door = start_supervised!({Menard.Door, key: ["a-session-id", System.pid()], dir: ctx.tmp})
    files = for key <- ["a-session-id", System.pid()], do: Path.join(ctx.tmp, "menard-door-#{key}")
    assert Enum.all?(files, &File.exists?/1)

    # as after /clear: the shell's id is one the server never had
    assert {_out, 0} = edit(ctx.dir, [{"CLAUDE_CODE_SESSION_ID", "another-id"} | ctx.env])
    assert Menard.Door.served() == 1

    GenServer.stop(door)
    refute Enum.any?(files, &File.exists?/1)
  end

  test "an edit through bin/menard is answered by the running server, no VM of its own", ctx do
    start_supervised!({Menard.Door, key: System.pid(), dir: ctx.tmp})

    assert {out, 0} = edit(ctx.dir, ctx.env)
    assert out =~ "edit a.ex: 1 replacement"
    assert File.read!(Path.join(ctx.dir, "lib/a.ex")) =~ "def one, do: 11"
    assert Menard.Door.served() == 1
  end

  test "a refusal comes back as the launcher's own would: one line on stderr, exit 1", ctx do
    start_supervised!({Menard.Door, key: System.pid(), dir: ctx.tmp})
    File.write!(Path.join(ctx.dir, "lib/a.ex"), "defmodule A do\n  def two, do: 2\nend\n")

    assert {out, 1} = edit(ctx.dir, ctx.env)
    assert out =~ "** (Mix) edit 1 of 1, lib/a.ex: this text is not there"
    refute out =~ "stacktrace"
    assert Menard.Door.served() == 1
  end

  defp hooks(port, token, session, pairs \\ []) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, packet: :line])
    {:ok, "menard\n"} = :gen_tcp.recv(socket, 0, 2_000)
    pairs = ["CLAUDE_CODE_SESSION_ID=#{session}" | pairs]
    hello = [token, "", "hooks", "#{length(pairs)}"] ++ pairs ++ ["0"]
    :ok = :gen_tcp.send(socket, Enum.map(hello, &[&1, 0]))
    socket
  end

  defp connection(session) do
    [pid] =
      Registry.select(Menard.MCP.Connections, [
        {{{:conn, :_}, :"$1", {Hooks, [session | :_]}}, [], [:"$1"]}
      ])

    pid
  end

  defp said(socket, line) do
    :ok = :gen_tcp.send(socket, line <> "\n")
    {:ok, reply} = :gen_tcp.recv(socket, 0, 5_000)
    reply
  end

  test "each hooks connection is an MCP session of its own, kept through its end", ctx do
    start_supervised!({Menard.Door, key: System.pid(), dir: ctx.tmp})
    [port, _root, token, _pid] = door_file(ctx) |> File.read!() |> String.split("\n", trim: true)
    port = String.to_integer(port)
    alive = fn session -> ask(port, [token, ctx.dir, "alive", "1", session, "0"]) end

    [first, second] =
      for session <- ["one", "two"] do
        socket = hooks(port, token, session)
        assert said(socket, @initialize) =~ ~s("name":"menard-hooks")
        :ok = :gen_tcp.send(socket, @initialized <> "\n")
        assert said(socket, @tools) =~ ~s("name":"hook")
        # the client session's own door file, which its hooks find the VM by
        assert File.exists?(Path.join(ctx.tmp, "menard-door-#{session}"))
        assert {:ok, <<0, 0, "0\n">>} = alive.(session)
        socket
      end

    assert Socket.count() == 2

    # the client never initializes twice: a session that ended is started again, initialized
    session = GenServer.call(connection("one"), :session)
    ref = Process.monitor(session)
    Process.exit(session, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}
    assert said(first, @tools) =~ ~s("name":"hook")
    assert said(second, @tools) =~ ~s("name":"hook")

    ref = Process.monitor(connection("one"))
    :gen_tcp.close(first)
    assert_receive {:DOWN, ^ref, :process, _, _}
    assert {:ok, <<0, 0, "1\n">>} = alive.("one")
    assert {:ok, <<0, 0, "0\n">>} = alive.("two")
    :gen_tcp.close(second)
  end

  test "a session whose id changed (/clear) still finds its hooks connection, by the harness's pid", ctx do
    start_supervised!({Menard.Door, key: "vm-clear", dir: ctx.tmp})

    [port, _root, token, _pid] =
      ctx.tmp |> Path.join("menard-door-vm-clear") |> File.read!() |> String.split("\n", trim: true)

    # this VM stands for the harness: an ancestor of the hook's shell
    socket = hooks(String.to_integer(port), token, "old", ["MENARD_HARNESS_PID=#{System.pid()}"])
    said(socket, @initialize)
    :ok = :gen_tcp.send(socket, @initialized <> "\n")
    assert said(socket, @tools) =~ ~s("name":"hook")

    payload = Path.join(ctx.dir, "payload.json")
    File.write!(payload, ~s({"hook_event_name":"UserPromptSubmit","session_id":"new"}))
    {"TMPDIR", base} = List.keyfind(ctx.env, "TMPDIR", 0)

    prompt = fn ->
      {out, 0} =
        System.cmd("bash", ["-c", ~s(bash "$0" < "$1"), Path.join(@root, "hooks/server-up.sh"), payload],
          env: [{"TMPDIR", base}]
        )

      out
    end

    # the first prompt is before the servers connect; the second finds the server up, and says nothing
    assert prompt.() == ""
    assert prompt.() == ""
    :gen_tcp.close(socket)
  end

  test "mcp --hooks is a relay into the shared VM, a session of its own there, not a VM of its own", ctx do
    # the install, and the machine-wide settings, none here
    {sum, 0} = System.cmd("sh", ["-c", ~S[printf '%s\n' "$1" '' '' '' | cksum], "sh", @root])
    start_supervised!({Menard.Door, key: "vm-" <> hd(String.split(sum)), dir: ctx.tmp})
    machine = for name <- ~w(CLAUDE_CONFIG_DIR MENARD_LSP MENARD_TOOL_PREFIX), do: {name, nil}

    env =
      for {k, v} <- [{"CLAUDE_CODE_SESSION_ID", "relayed"} | machine ++ ctx.env],
          do: {String.to_charlist(k), if(v, do: String.to_charlist(v), else: false)}

    relay =
      Port.open({:spawn_executable, @bin}, [
        :binary,
        :exit_status,
        line: 1_000_000,
        args: ["mcp", "--hooks"],
        env: env
      ])

    line = fn ->
      receive do
        {^relay, {:data, {:eol, line}}} -> line
      after
        30_000 -> flunk("the relay said nothing")
      end
    end

    Port.command(relay, @initialize <> "\n")
    assert line.() =~ ~s("id":1)
    Port.command(relay, @initialized <> "\n" <> @tools <> "\n")
    assert line.() =~ ~s("name":"hook")
    # answered by this VM's session, not a server the relay started
    assert Socket.alive?(Hooks, "relayed")
    assert File.exists?(Path.join(ctx.tmp, "menard-door-relayed"))
    # and by its harness, the relay's parent
    {:os_pid, os_pid} = Port.info(relay, :os_pid)
    {parent, 0} = System.cmd("ps", ["-o", "ppid=", "-p", "#{os_pid}"])
    assert Socket.alive?(Hooks, String.trim(parent))
    assert File.exists?(Path.join(ctx.tmp, "menard-door-#{String.trim(parent)}"))
    Port.close(relay)
  end

  test "the door is the session's alone: its file is the user's to read, and a request carries its token",
       ctx do
    start_supervised!({Menard.Door, key: System.pid(), dir: ctx.tmp})
    assert %{mode: mode} = File.stat!(door_file(ctx))
    assert Bitwise.band(mode, 0o077) == 0

    [port, _root, token, _pid] = door_file(ctx) |> File.read!() |> String.split("\n", trim: true)
    port = String.to_integer(port)
    assert byte_size(token) >= 32

    target = Path.join(ctx.dir, "evil.txt")
    write = [ctx.dir, "write", "2", target, "pwned", "0"]
    assert {:error, :closed} = ask(port, ["not-the-token" | write])
    assert {:error, :closed} = ask(port, ["" | write])
    refute File.exists?(target)
    assert Menard.Door.served() == 0

    assert {:ok, reply} = ask(port, [token | write], 30_000)
    assert reply =~ ~s("did":"write evil.txt")
    assert Menard.Door.served() == 1
  end

  test "alive says whether the hooks' MCP session takes calls, which a port that answers does not", ctx do
    start_supervised!({Menard.Door, key: System.pid(), dir: ctx.tmp})
    [port, _root, token, _pid] = door_file(ctx) |> File.read!() |> String.split("\n", trim: true)

    # no hooks server in this VM: the door answers, and no session would
    assert {:ok, <<0, 0, "1\n">>} = ask(String.to_integer(port), [token, ctx.dir, "alive", "0", "0"])

    # the session as anubis names it: not yet initialized it takes no call, initialized it does
    session = Anubis.Server.Registry.stdio_session_name(Menard.MCP.Hooks)

    start_supervised!(%{
      id: :session,
      start: {Agent, :start_link, [fn -> %{initialized: false} end, [name: session]]}
    })

    assert {:ok, <<0, 0, "1\n">>} = ask(String.to_integer(port), [token, ctx.dir, "alive", "0", "0"])
    Agent.update(session, &%{&1 | initialized: true})
    assert {:ok, <<0, 0, "0\n">>} = ask(String.to_integer(port), [token, ctx.dir, "alive", "0", "0"])
  end

  test "a take-up waits for a verb in flight, which still gets its answer", ctx do
    test = self()
    Process.register(test, :door_held_test)
    start_supervised!({Menard.Door, key: System.pid(), dir: ctx.tmp})
    [port, _root, token, _pid] = door_file(ctx) |> File.read!() |> String.split("\n", trim: true)

    verb = Task.async(fn -> ask(String.to_integer(port), [token, ctx.dir, "held", "0", "0"], 10_000) end)
    assert_receive {:held, held}, 5_000

    take_up = Task.async(fn -> Menard.Calls.alone(fn -> send(test, :took_up) end) end)
    refute_receive :took_up, 200

    send(held, :go)
    assert {:ok, "let go\n" <> <<0, 0, ?0, ?\n>>} = Task.await(verb, 10_000)
    assert {:ok, :took_up} = Task.await(take_up)
  end

  test "the session's door is found by its id, with no walk up the ancestors", ctx do
    start_supervised!({Menard.Door, key: "s-door-test", dir: ctx.tmp})
    env = List.keystore(ctx.env, "CLAUDE_CODE_SESSION_ID", 0, {"CLAUDE_CODE_SESSION_ID", "s-door-test"})

    assert {out, 0} = edit(ctx.dir, env)
    assert out =~ "edit a.ex: 1 replacement"
    assert Menard.Door.served() == 1
  end
end
