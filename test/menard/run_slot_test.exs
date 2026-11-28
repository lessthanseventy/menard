defmodule Menard.RunSlotTest do
  # PATH is the VM's, so a fake job-slot on it is global: not async
  use ExUnit.Case, async: false

  alias Menard.Test.Host

  @moduletag :tmp_dir
  @moduletag timeout: 150_000

  setup %{tmp_dir: dir} do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    on_exit(fn -> System.put_env("PATH", path) end)
    %{bin: bin}
  end

  defp fake_slot(bin, body) do
    file = Path.join(bin, "job-slot")
    File.write!(file, "#!/bin/sh\n" <> body)
    File.chmod!(file, 0o755)
  end

  test "a run that waited for a slot says how long, and the pool lines are not in its output",
       %{tmp_dir: dir, bin: bin} do
    fake_slot(bin, """
    echo "job-slot: all 3 slots busy, waiting" >&2
    echo "job-slot: got slot 1 after 7s" >&2
    echo ran-in-slot >>"#{dir}/slot.log"
    exec "$@"
    """)

    project = Path.join(dir, "p")
    File.mkdir_p!(project)
    Host.mix_project(project, :slotted)

    reply = Menard.Run.result(project, "compile", [])

    assert reply.ok, inspect(reply)
    assert reply.waited_s == 7
    assert File.read!(Path.join(dir, "slot.log")) =~ "ran-in-slot"
    refute inspect(reply) =~ "job-slot:"
  end

  test "with no job-slot on PATH the run goes as before, with no waited_s", %{tmp_dir: dir} do
    project = Path.join(dir, "p")
    File.mkdir_p!(project)
    Host.mix_project(project, :unslotted)

    System.put_env(
      "PATH",
      System.get_env("PATH")
      |> String.split(":")
      |> Enum.reject(&File.exists?(Path.join(&1, "job-slot")))
      |> Enum.join(":")
    )

    reply = Menard.Run.result(project, "compile", [])
    assert reply.ok
    refute Map.has_key?(reply, :waited_s)
  end
end
