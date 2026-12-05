defmodule Menard.SharedVMTest do
  # every session of a user and install is a connection to one VM, which bin/menard's relay starts
  # detached and starts again when it dies, and which ends once no session has been on it a while
  use ExUnit.Case, async: true

  alias Menard.Test.SharedVM

  @moduletag tier: :launcher
  @moduletag timeout: 300_000
  @moduletag :tmp_dir

  @root Path.expand("../..", __DIR__)
  @initialize JSON.encode!(%{
                jsonrpc: "2.0",
                id: 1,
                method: "initialize",
                params: %{
                  protocolVersion: "2025-06-18",
                  capabilities: %{},
                  clientInfo: %{name: "t", version: "0"}
                }
              })
  @initialized JSON.encode!(%{jsonrpc: "2.0", method: "notifications/initialized"})

  defp relay(tmp, session, root, env \\ []) do
    env = [
      {"TMPDIR", tmp},
      {"MIX_ENV", "dev"},
      {"CLAUDE_CODE_SESSION_ID", session},
      {"MENARD_ROOT", root} | env
    ]

    port =
      Port.open({:spawn_executable, Path.join(@root, "bin/menard")}, [
        :binary,
        :exit_status,
        {:line, 1_000_000},
        args: ["mcp"],
        cd: @root,
        env: for({k, v} <- env, do: {String.to_charlist(k), String.to_charlist(v)})
      ])

    Port.command(port, @initialize <> "\n")
    assert answer(port, 1)
    Port.command(port, @initialized <> "\n")
    port
  end

  defp answer(port, id, wait \\ 120_000) do
    receive do
      {^port, {:data, {:eol, line}}} -> if line =~ ~r/"id":#{id}[,}]/, do: line, else: answer(port, id, wait)
      {^port, {:exit_status, status}} -> flunk("the relay exited #{status} before it answered #{id}")
    after
      wait -> nil
    end
  end

  defp outline(port, id, wait \\ 120_000) do
    call = %{
      jsonrpc: "2.0",
      id: id,
      method: "tools/call",
      params: %{name: "outline", arguments: %{file: "x.ex"}}
    }

    Port.command(port, JSON.encode!(call) <> "\n")
    answer(port, id, wait)
  end

  # a call in flight when the VM died is lost: one of the client's next ones is answered
  defp answered(port, id, tries \\ 30) do
    cond do
      line = outline(port, id, 5_000) -> line
      tries > 1 -> answered(port, id + 1, tries - 1)
      true -> flunk("no call answered since the VM died")
    end
  end

  defp project(dir, name) do
    path = Path.join(dir, name)
    File.mkdir_p!(path)
    File.write!(Path.join(path, "x.ex"), "defmodule #{name} do\n  def go, do: 1\nend\n")
    path
  end

  defp alive?(pid), do: match?({_, 0}, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))

  test "two sessions are two connections to one VM, each in its own root", %{tmp_dir: dir} do
    tmp = SharedVM.tmp!(Path.join(dir, "tmp"))
    a = relay(tmp, "a", project(dir, "A"))
    b = relay(tmp, "b", project(dir, "B"))

    assert outline(a, 2) =~ "A  L1-3"
    assert outline(b, 2) =~ "B  L1-3"
    assert [_one] = SharedVM.pids(tmp)
    # each session's own door file, which its hooks and its shell's verbs find the VM by
    assert [_] = Path.wildcard(Path.join(tmp, "menard-*/menard-door-a"))
    assert [_] = Path.wildcard(Path.join(tmp, "menard-*/menard-door-b"))
  end

  test "a relay whose VM dies starts another and goes on answering", %{tmp_dir: dir} do
    tmp = SharedVM.tmp!(Path.join(dir, "tmp"))
    port = relay(tmp, "a", project(dir, "A"))
    assert outline(port, 2) =~ "A  L1-3"
    [pid] = SharedVM.pids(tmp)

    System.cmd("kill", ["-KILL", pid])
    assert answered(port, 3) =~ "A  L1-3"
    assert [other] = SharedVM.pids(tmp)
    assert other != pid
  end

  test "the VM ends once no session has been on it for its idle time", %{tmp_dir: dir} do
    tmp = SharedVM.tmp!(Path.join(dir, "tmp"))
    port = relay(tmp, "a", project(dir, "A"), [{"MENARD_VM_IDLE_MS", "1000"}])
    assert outline(port, 2) =~ "A  L1-3"
    [pid] = SharedVM.pids(tmp)

    Process.sleep(2_500)
    assert alive?(pid), "the VM ended with a session on it"

    Port.close(port)

    assert Enum.find(1..300, fn _ ->
             Process.sleep(100)
             not alive?(pid)
           end),
           "the VM outlived its idle time"

    assert SharedVM.pids(tmp) == []
  end
end
