defmodule Mix.Tasks.Menard.Sleepy do
  @moduledoc false
  use Mix.Task
  @impl true
  def run(_args), do: Process.sleep(:infinity)
end

defmodule Mix.Tasks.Menard.Held do
  @moduledoc false
  use Mix.Task
  @impl true
  def run(_args) do
    send(:door_held_test, {:held, self()})
    receive do: (:go -> Mix.shell().info("let go"))
  end
end

defmodule Menard.DoorTest do
  # bin/menard hands a verb to the session's running MCP server (Menard.Door), so an edit boots
  # no VM: far faster than a VM per verb under load. The door here is this test VM's, under its own OS pid,
  # the parent of every process System.cmd starts; the project edited is outside menard's checkout,
  # as a host's is, since a verb from inside the checkout is never forwarded.
  use ExUnit.Case, async: false

  alias Menard.MCP.Hooks
  alias Menard.MCP.Socket
  alias Menard.Test.Host
  alias Mix.Shell

  @root Path.expand("../..", __DIR__)
  @bin Path.join(@root, "bin/menard")
  @blocks "lib/a.ex\n<<<<<<< SEARCH\ndef one, do: 1\n=======\ndef one, do: 11\n>>>>>>> REPLACE\n"

  setup do
    # as the hooks server runs: a task's `info` and `error` are messages to the process that ran it
    shell = Mix.shell()
    Mix.shell(Shell.Process)
    on_exit(fn -> Mix.shell(shell) end)
    dir = Path.join(System.tmp_dir!(), "menard-door-#{System.pid()}-#{System.unique_integer([:positive])}")
    base = Path.join(dir, "tmp")
    tmp = Menard.Door.dir(base)
    File.mkdir_p!(Path.join(dir, "lib"))
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(dir) end)
    Host.mix_project(dir, :doored)
    File.write!(Path.join(dir, ".formatter.exs"), "[inputs: [\"lib/**/*.ex\"]]")
    File.write!(Path.join(dir, "lib/a.ex"), "defmodule A do\n  def one, do: 1\nend\n")
    # this VM was started by bin/menard under mise: its MENARD_CWD and MISE_ORIGINAL_CWD name
    # menard's own root, which the launcher would take for the caller's directory
    env = [
      {"TMPDIR", base},
      {"MIX_ENV", "dev"},
      {"MENARD_CWD", nil},
      {"MISE_ORIGINAL_CWD", nil},
      {"PWD", nil}
    ]

    {:ok, dir: dir, tmp: tmp, env: env}
  end

  @initialize ~s({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}})

  @initialized ~s({"jsonrpc":"2.0","method":"notifications/initialized"})

  @tools ~s({"jsonrpc":"2.0","id":2,"method":"tools/list"})

  defp edit(dir, env) do
    System.cmd("sh", ["-c", ~s(printf '%s' "$1" | #{@bin} edit -), "sh", @blocks],
      cd: dir,
      env: env,
      stderr_to_stdout: true
    )
  end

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

  test "the door's directory is private to the user, so its file is never readable by another", ctx do
    File.chmod!(ctx.tmp, 0o755)
    start_supervised!({Menard.Door, key: System.pid(), dir: ctx.tmp})
    assert %{mode: mode} = File.stat!(ctx.tmp)
    assert Bitwise.band(mode, 0o777) == 0o700
  end

  test "a door starting removes the files of doors nothing listens at, and no other", ctx do
    {:ok, gone} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, dead} = :inet.port(gone)
    :gen_tcp.close(gone)
    {:ok, open} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, live} = :inet.port(open)
    killed = Path.join(ctx.tmp, "menard-door-killed")
    running = Path.join(ctx.tmp, "menard-door-running")
    other = Path.join(ctx.tmp, "menard-door-#{System.pid()}-a-directory")
    File.write!(killed, "#{dead}\n#{@root}\ntoken\n")
    File.write!(running, "#{live}\n#{@root}\ntoken\n")
    File.mkdir_p!(other)

    start_supervised!({Menard.Door, key: System.pid(), dir: ctx.tmp})

    refute File.exists?(killed)
    assert File.exists?(running)
    assert File.dir?(other)
    assert File.exists?(door_file(ctx))
    :gen_tcp.close(open)
  end

  test "an edit through bin/menard is answered by the running server, no VM of its own", ctx do
    start_supervised!({Menard.Door, key: System.pid(), dir: ctx.tmp})

    assert {out, 0} = edit(ctx.dir, ctx.env)
    assert out =~ ~s("did":"edit a.ex: 1 replacement")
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

  test "a door nobody answers costs nothing but the try: the verb runs in its own VM", ctx do
    {:ok, listen} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)
    File.write!(Path.join(ctx.tmp, "menard-door-#{System.pid()}"), "#{port}\n#{@root}\n")

    assert {out, 0} = edit(ctx.dir, ctx.env)
    assert out =~ ~r/^\{"did":"edit a.ex: 1 replacement"/
    assert File.read!(Path.join(ctx.dir, "lib/a.ex")) =~ "def one, do: 11"
  end

  # a request as the launcher frames it, sent by hand
  defp ask(port, fields, wait \\ 2_000) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, "menard\n"} = :gen_tcp.recv(socket, 7, 2_000)
    :ok = :gen_tcp.send(socket, Enum.map(fields, &[&1, 0]))
    reply = :gen_tcp.recv(socket, 0, wait)
    :gen_tcp.close(socket)
    reply
  end

  defp door_file(ctx), do: Path.join(ctx.tmp, "menard-door-#{System.pid()}")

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

    :gen_tcp.close(first)
    ref = Process.monitor(connection("one"))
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

  test "the verbs the launcher keeps to itself are refused by the server too", ctx do
    start_supervised!({Menard.Door, key: System.pid(), dir: ctx.tmp})
    [port, _root, token, _pid] = door_file(ctx) |> File.read!() |> String.split("\n", trim: true)

    for verb <- ~w(run hook guard) do
      assert {:error, :closed} = ask(String.to_integer(port), [token, ctx.dir, verb, "0", "0"])
    end

    assert Process.alive?(Process.whereis(Menard.Door))
  end

  test "a door that takes the connection and never answers is not waited on: the verb runs itself", ctx do
    {:ok, listen} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listen)
    File.write!(door_file(ctx), "#{port}\n#{@root}\ntoken\n")

    task = Task.async(fn -> edit(ctx.dir, ctx.env) end)
    assert {out, 0} = Task.await(task, 120_000)
    assert out =~ ~r/^\{"did":"edit a.ex: 1 replacement"/
    :gen_tcp.close(listen)
  end

  test "a verb past the door's limit is stopped and answered with an error", ctx do
    start_supervised!({Menard.Door, key: System.pid(), dir: ctx.tmp, timeout: 200})
    [port, _root, token, _pid] = door_file(ctx) |> File.read!() |> String.split("\n", trim: true)

    assert {:ok, <<0, err::binary>>} = ask(String.to_integer(port), [token, ctx.dir, "sleepy", "0", "0"])
    assert err =~ "ran past 0 s and was stopped"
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

  test "connections past the door's cap are closed unanswered", ctx do
    start_supervised!({Menard.Door, key: System.pid(), dir: ctx.tmp, max: 1})
    [port, _root, _token, _pid] = door_file(ctx) |> File.read!() |> String.split("\n", trim: true)
    port = String.to_integer(port)

    {:ok, first} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    assert {:ok, "menard\n"} = :gen_tcp.recv(first, 7, 2_000)
    {:ok, second} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    assert {:error, :closed} = :gen_tcp.recv(second, 7, 2_000)
    :gen_tcp.close(first)
  end

  test "a link planted at the door file's path is replaced, not followed", ctx do
    victim = Path.join(ctx.dir, "victim.txt")
    File.write!(victim, "mine")
    File.ln_s!(victim, door_file(ctx))

    start_supervised!({Menard.Door, key: System.pid(), dir: ctx.tmp})

    assert File.read!(victim) == "mine"
    assert {:ok, %{type: :regular}} = File.lstat(door_file(ctx))
  end

  test "a door that cannot write its file is an error to the caller, and no door is left running", ctx do
    File.mkdir_p!(Path.join(door_file(ctx), "occupied"))
    Process.flag(:trap_exit, true)

    assert {:error, _} = Menard.Door.open(key: System.pid(), dir: ctx.tmp)
    assert Process.whereis(Menard.Door) == nil
  end

  test "a door closing leaves the file of the server that took its place", ctx do
    door = start_supervised!({Menard.Door, key: System.pid(), dir: ctx.tmp})
    File.write!(door_file(ctx), "1\n#{@root}\nanother\n")
    GenServer.stop(door)
    assert File.read!(door_file(ctx)) =~ "another"
  end

  test "the session's door is found by its id, with no walk up the ancestors", ctx do
    start_supervised!({Menard.Door, key: "s-door-test", dir: ctx.tmp})
    env = List.keystore(ctx.env, "CLAUDE_CODE_SESSION_ID", 0, {"CLAUDE_CODE_SESSION_ID", "s-door-test"})

    assert {out, 0} = edit(ctx.dir, env)
    assert out =~ ~s("did":"edit a.ex: 1 replacement")
    assert Menard.Door.served() == 1
  end

  test "a door directory or file that is not the user's is not used: the verb runs in its own VM", ctx do
    start_supervised!({Menard.Door, key: System.pid(), dir: ctx.tmp})
    stub = Path.join(ctx.dir, "stub")
    File.mkdir_p!(stub)
    File.write!(Path.join(stub, "id"), "#!/bin/sh\necho 4242\n")
    File.chmod!(Path.join(stub, "id"), 0o755)
    foreign = Path.join(Path.dirname(ctx.tmp), "menard-4242")
    File.rename!(ctx.tmp, foreign)
    env = [{"PATH", stub <> ":" <> System.get_env("PATH")} | ctx.env]

    assert {out, 0} = edit(ctx.dir, env)
    assert out =~ ~r/^\{"did":"edit a.ex: 1 replacement"/
    assert Menard.Door.served() == 0
  end

  test "a door another build of menard opened is not used: the verb runs in this build's VM", ctx do
    start_supervised!({Menard.Door, key: System.pid(), dir: ctx.tmp})
    file = Path.join(ctx.tmp, "menard-door-#{System.pid()}")
    [port | _] = String.split(File.read!(file), "\n")
    File.write!(file, "#{port}\n/elsewhere/menard\n")

    assert {out, 0} = edit(ctx.dir, ctx.env)
    assert out =~ ~r/^\{"did":"edit a.ex: 1 replacement"/
    assert Menard.Door.served() == 0
  end

  test "`run` and a verb from inside menard's checkout keep their own VM", ctx do
    start_supervised!({Menard.Door, key: System.pid(), dir: ctx.tmp})

    {_, 0} = System.cmd(@bin, ["--frozen", "version"], env: ctx.env, stderr_to_stdout: true)
    {_, 0} = System.cmd(@bin, ["--frozen", "outline", "lib/menard/door.ex"], cd: @root, env: ctx.env)
    assert Menard.Door.served() == 0
  end
end
