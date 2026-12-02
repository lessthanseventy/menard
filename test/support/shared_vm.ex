defmodule Menard.Test.SharedVM do
  @moduledoc false
  # `bin/menard mcp` is a relay into a VM started detached from it, which outlives the test that
  # started it: a test gives it a TMPDIR of its own, and kills it by the pid its door names.
  import ExUnit.Callbacks, only: [on_exit: 1]

  @doc "`dir`, made, as a TMPDIR whose shared VM is killed, and which is removed, when the test ends."
  @spec tmp!(Path.t()) :: Path.t()
  def tmp!(dir) do
    File.mkdir_p!(dir)

    on_exit(fn ->
      stop(dir)
      File.rm_rf!(dir)
    end)

    dir
  end

  @doc "What the shared VMs under TMPDIR `tmp` wrote to stderr."
  @spec log(Path.t()) :: String.t()
  def log(tmp),
    do: tmp |> Path.join("menard-*/menard-vm-*.log") |> Path.wildcard() |> Enum.map_join(&File.read!/1)

  @doc "The OS pid of each shared VM whose door is under TMPDIR `tmp`."
  @spec pids(Path.t()) :: [String.t()]
  def pids(tmp) do
    for door <- Path.wildcard(Path.join(tmp, "menard-*/menard-door-vm-*")),
        {:ok, content} <- [File.read(door)],
        [_port, _root, _token, pid | _] <- [String.split(content, "\n")],
        do: pid
  end

  @doc "Kill the shared VMs under TMPDIR `tmp`."
  @spec stop(Path.t()) :: :ok
  def stop(tmp) do
    for pid <- pids(tmp), do: System.cmd("kill", ["-KILL", pid], stderr_to_stdout: true)
    :ok
  end
end
