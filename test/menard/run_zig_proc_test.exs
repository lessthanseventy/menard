defmodule Menard.RunZigProcTest do
  # Every zig run scans /proc first. Through the VM's one file server, that scan queued behind each
  # async test's file calls: on a loaded machine one edit's `then: compile` passed 30 s in `reap`.
  # Not async: the file server is suspended for every process in the VM.
  use ExUnit.Case, async: false

  alias Menard.Run.Zig

  setup do
    :sys.suspend(:file_server_2)
    on_exit(fn -> :sys.resume(:file_server_2) end)
  end

  test "reap reads /proc without the file server" do
    assert is_list(Task.await(Task.async(&Zig.reap/0), 5_000))
  end

  test "the lock watch reads /proc without the file server" do
    watched = Task.async(fn -> Zig.watch_locks("/", fn -> Process.sleep(600) end, 10_000) end)
    assert {:ok, []} = Task.await(watched, 5_000)
  end
end
