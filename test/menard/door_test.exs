defmodule Mix.Tasks.Menard.Sleepy do
  @moduledoc false
  use Mix.Task
  @impl true
  # flake-ok: a verb that never ends, for the door's limit to stop
  def run(_args), do: Process.sleep(:infinity)
end

defmodule Menard.DoorTest do
  # bin/menard hands a verb to the session's running MCP server (Menard.Door), so an edit boots
  # no VM: far faster than a VM per verb under load. Each test's door is its own: its own
  # directory and name. What a verb says through the global Mix shell, and the hooks sessions,
  # are in Menard.DoorShellTest, which is not async.
  use Menard.Test.DoorCase, async: true

  test "the door's directory is private to the user, so its file is never readable by another", ctx do
    File.chmod!(ctx.tmp, 0o755)
    door(ctx)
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

    door(ctx)

    refute File.exists?(killed)
    assert File.exists?(running)
    assert File.dir?(other)
    assert File.exists?(door_file(ctx))
    :gen_tcp.close(open)
  end

  test "a door nobody answers costs nothing but the try: the verb runs in its own VM", ctx do
    {:ok, listen} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)
    File.write!(Path.join(ctx.tmp, "menard-door-#{System.pid()}"), "#{port}\n#{@root}\n")

    assert {out, 0} = edit(ctx.dir, ctx.env)
    assert out =~ ~r/^edit a.ex: 1 replacement\n/
    assert File.read!(Path.join(ctx.dir, "lib/a.ex")) =~ "def one, do: 11"
  end

  test "the verbs the launcher keeps to itself are refused by the server too", ctx do
    door = door(ctx)
    {port, token} = door_port_token(ctx)

    for verb <- ~w(run hook guard) do
      assert {:error, :closed} = ask(port, [token, ctx.dir, verb, "0", "0"])
    end

    assert Process.alive?(door)
  end

  test "a door that takes the connection and never answers is not waited on: the verb runs itself", ctx do
    {:ok, listen} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listen)
    File.write!(door_file(ctx), "#{port}\n#{@root}\ntoken\n")

    task = Task.async(fn -> edit(ctx.dir, ctx.env) end)
    assert {out, 0} = Task.await(task, 120_000)
    assert out =~ ~r/^edit a.ex: 1 replacement\n/
    :gen_tcp.close(listen)
  end

  test "a verb past the door's limit is stopped and answered with an error", ctx do
    door(ctx, timeout: 200)
    {port, token} = door_port_token(ctx)

    assert {:ok, <<0, err::binary>>} = ask(port, [token, ctx.dir, "sleepy", "0", "0"])
    assert err =~ "ran past 0 s and was stopped"
  end

  test "connections past the door's cap are closed unanswered", ctx do
    door(ctx, max: 1)
    {port, _token} = door_port_token(ctx)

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

    door(ctx)

    assert File.read!(victim) == "mine"
    assert {:ok, %{type: :regular}} = File.lstat(door_file(ctx))
  end

  test "a door that cannot write its file is an error to the caller, and no door is left running", ctx do
    File.mkdir_p!(Path.join(door_file(ctx), "occupied"))
    Process.flag(:trap_exit, true)

    assert {:error, _} = Menard.Door.start_link(name: ctx.name, key: System.pid(), dir: ctx.tmp)
    assert Process.whereis(ctx.name) == nil
  end

  test "a door closing leaves the file of the server that took its place", ctx do
    door = door(ctx)
    File.write!(door_file(ctx), "1\n#{@root}\nanother\n")
    GenServer.stop(door)
    assert File.read!(door_file(ctx)) =~ "another"
  end

  test "a door directory or file that is not the user's is not used: the verb runs in its own VM", ctx do
    door(ctx)
    stub = Path.join(ctx.dir, "stub")
    File.mkdir_p!(stub)
    File.write!(Path.join(stub, "id"), "#!/bin/sh\necho 4242\n")
    File.chmod!(Path.join(stub, "id"), 0o755)
    foreign = Path.join(Path.dirname(ctx.tmp), "menard-4242")
    File.rename!(ctx.tmp, foreign)
    env = [{"PATH", stub <> ":" <> System.get_env("PATH")} | ctx.env]

    assert {out, 0} = edit(ctx.dir, env)
    assert out =~ ~r/^edit a.ex: 1 replacement\n/
    assert Menard.Door.served(ctx.name) == 0
  end

  test "a door another build of menard opened is not used: the verb runs in this build's VM", ctx do
    door(ctx)
    file = door_file(ctx)
    [port | _] = String.split(File.read!(file), "\n")
    File.write!(file, "#{port}\n/elsewhere/menard\n")

    assert {out, 0} = edit(ctx.dir, ctx.env)
    assert out =~ ~r/^edit a.ex: 1 replacement\n/
    assert Menard.Door.served(ctx.name) == 0
  end

  test "`run` and a verb from inside menard's checkout keep their own VM", ctx do
    door(ctx)

    {_, 0} = System.cmd(@bin, ["--frozen", "version"], env: ctx.env, stderr_to_stdout: true)
    {_, 0} = System.cmd(@bin, ["--frozen", "outline", "lib/menard/door.ex"], cd: @root, env: ctx.env)
    assert Menard.Door.served(ctx.name) == 0
  end
end
