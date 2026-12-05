defmodule Mix.Tasks.Menard.Slowjson do
  @moduledoc false
  use Mix.Task
  @impl true
  def run(_args) do
    wait_for(System.fetch_env!("SLOWJSON_GATE"))
    Mix.shell().info(~s({"ok":true,"did":"slow"}))
  end

  # a verb that ends when the test says so, however long the door waits
  defp wait_for(gate) do
    # flake-ok: a poll on a file the test writes, no clock decides the outcome
    File.exists?(gate) || (Process.sleep(20) && wait_for(gate))
  end
end

defmodule Menard.DoorHandoffTest do
  # PATH is the VM's: not async
  use ExUnit.Case, async: false

  alias Menard.Door

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} = context do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    calls = Path.join(dir, "babylon.calls")
    gate = Path.join(dir, "slowjson.gate")
    System.put_env("SLOWJSON_GATE", gate)
    on_exit(fn -> System.delete_env("SLOWJSON_GATE") end)

    File.write!(Path.join(bin, "babylon"), """
    #!/bin/sh
    echo "$@" >>#{calls}
    case "$1 $2" in
      "show 88") echo '{"claimed_by":"%42"}' ;;
      "run-queue done") ;;
      run-queue*) echo "run #7 running" ;;
    esac
    """)

    File.chmod!(Path.join(bin, "babylon"), 0o755)
    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    on_exit(fn -> System.put_env("PATH", path) end)

    repo = Path.join(dir, "repo")
    wt = Path.join(dir, "wt")
    File.mkdir_p!(repo)
    git(repo, ["init", "-q", "-b", "main"])
    git(repo, ["commit", "-q", "--allow-empty", "-m", "first"])
    git(repo, ["worktree", "add", "-q", "-b", "t88-slow", wt])

    door = Door.dir(Path.join(dir, "doors"))
    File.mkdir_p!(door)
    start_supervised!({Door, [key: System.pid(), dir: door, early: 300] ++ Map.get(context, :door, [])})

    [port, _root, token, _pid] =
      door |> Path.join("menard-door-#{System.pid()}") |> File.read!() |> String.split("\n", trim: true)

    %{wt: wt, repo: repo, calls: calls, gate: gate, port: String.to_integer(port), token: token}
  end

  defp git(dir, args) do
    {_, 0} =
      System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t" | args], cd: dir, stderr_to_stdout: true)
  end

  defp ask(port, fields) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, "menard\n"} = :gen_tcp.recv(socket, 7, 2_000)
    :ok = :gen_tcp.send(socket, Enum.map(fields, &[&1, 0]))
    reply = :gen_tcp.recv(socket, 0, 10_000)
    :gen_tcp.close(socket)
    reply
  end

  defp polled(file, regex) do
    Enum.find_value(1..100, fn _ ->
      # flake-ok: a poll bounded at 10 s, on a file another process writes
      (File.exists?(file) and File.read!(file) =~ regex) || (Process.sleep(100) && nil)
    end)
  end

  test "a verb still running in a ticket worktree is answered queued, and its result goes to babylon",
       %{wt: wt, calls: calls, gate: gate, port: port, token: token} do
    assert {:ok, reply} = ask(port, [token, wt, "slowjson", "0", "0"])
    assert [out, "", "0\n"] = String.split(reply, <<0>>)
    assert %{"queued" => true, "run" => 7} = JSON.decode!(out)

    File.write!(gate, "")
    assert polled(calls, ~r/run-queue done 88 7 \{"ok":true,"did":"slow"\}/)
    assert File.read!(calls) =~ ~r/^show 88\nrun-queue 88 --kind test --what slowjson\n/
  end

  @tag door: [timeout: 1_000]
  test "a verb given --wait that outlasts the limit is stopped, not queued", %{
    wt: wt,
    calls: calls,
    port: port,
    token: token
  } do
    assert {:ok, reply} = ask(port, [token, wt, "slowjson", "1", "--wait", "0"])
    assert ["", "** (Mix) the verb ran past 1 s and was stopped\n", "1\n"] = String.split(reply, <<0>>)
    refute File.exists?(calls)
  end

  test "a verb outside a ticket worktree is answered when it ends", %{
    repo: repo,
    calls: calls,
    gate: gate,
    port: port,
    token: token
  } do
    File.write!(gate, "")
    assert {:ok, reply} = ask(port, [token, repo, "slowjson", "0", "0"])
    assert [~s({"ok":true,"did":"slow"}\n), "", "0\n"] = String.split(reply, <<0>>)
    refute File.exists?(calls)
  end
end
