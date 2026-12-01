defmodule Menard.RunSlotTest do
  # PATH is the VM's, so a fake job-slot on it is global: not async
  use ExUnit.Case, async: false

  alias Anubis.Server.Frame
  alias Menard.MCP.Reply
  alias Menard.Test.Host
  alias Menard.Verbs

  @moduletag :tmp_dir
  @moduletag timeout: 150_000

  setup %{tmp_dir: dir} do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    System.delete_env("MENARD_NO_SLOT")

    on_exit(fn ->
      System.put_env("PATH", path)
      System.put_env("MENARD_NO_SLOT", "1")
    end)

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

  test "a run killed by its deadline while queued says it was queued", %{tmp_dir: dir, bin: bin} do
    fake_slot(bin, """
    echo "job-slot: all 3 slots busy, waiting" >&2
    exec sleep 30
    """)

    project = Path.join(dir, "p")
    File.mkdir_p!(project)
    Host.mix_project(project, :queued)

    reply = Menard.Run.result(project, "compile", [], timeout: 2_000)

    refute reply.ok
    assert reply.queued
    refute Map.has_key?(reply, :waited_s)
  end

  test "an edit's then-compile stuck in the queue answers within the call's deadline, the write kept", %{
    tmp_dir: dir,
    bin: bin
  } do
    fake_slot(bin, """
    echo "job-slot: all 3 slots busy, waiting" >&2
    exec sleep 60
    """)

    project = Path.join(dir, "p")
    File.mkdir_p!(Path.join(project, "lib"))
    Host.mix_project(project, :edited)
    File.write!(Path.join(project, "lib/e.ex"), "defmodule E do\n  def a, do: 1\nend\n")
    Process.put(:menard_cwd, project)

    params = %{edits: [%{file: "lib/e.ex", old: "a, do: 1", new: "a, do: 2"}], then: "compile"}
    started = System.monotonic_time(:second)

    {:reply, response, _} =
      Reply.call(Verbs.Edit, params, Frame.new(), 23_000)

    assert System.monotonic_time(:second) - started < 20
    refute response.isError
    assert File.read!(Path.join(project, "lib/e.ex")) =~ "a, do: 2"
    reply = response.content |> hd() |> Map.fetch!("text") |> JSON.decode!()
    assert reply["run"]["queued"] == true
  end

  # the pool itself, on machines that have it
  test "a run behind a held slot waits and says so", %{tmp_dir: dir} do
    if System.find_executable("job-slot") do
      pool = Path.join(dir, "pool")
      System.put_env("JOB_SLOT_DIR", pool)
      System.put_env("JOB_SLOTS", "1")
      # a suite run behind a slot (`run check` itself) inherits JOB_SLOT, and the pool skips its wait
      held = System.get_env("JOB_SLOT")
      System.delete_env("JOB_SLOT")

      on_exit(fn ->
        System.delete_env("JOB_SLOT_DIR")
        System.delete_env("JOB_SLOTS")
        if held, do: System.put_env("JOB_SLOT", held)
      end)

      holder = Task.async(fn -> System.cmd("job-slot", ["sleep", "4"], env: [{"JOB_SLOT", nil}]) end)
      Process.sleep(500)

      project = Path.join(dir, "p")
      File.mkdir_p!(project)
      Host.mix_project(project, :pooled)

      reply = Menard.Run.result(project, "compile", [])
      Task.await(holder, 10_000)

      assert reply.ok
      assert reply.waited_s >= 1
    end
  end
end
