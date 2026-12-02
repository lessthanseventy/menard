defmodule Menard.TestNoLeaksTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.TestNoLeaks

  @moduletag :tmp_dir

  test "a leaked VM is named by the test dir it runs in, so the test that left it is found", %{tmp_dir: dir} do
    port = Port.open({:spawn_executable, System.find_executable("sleep")}, args: ["30"], cd: dir)
    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-KILL", "#{pid}"]) end)

    said = TestNoLeaks.describe("#{pid}")

    assert said =~ ~r/^#{pid} \(\d+s old, in tmp\/Menard.TestNoLeaksTest\/test-a-leaked-VM/
  end
end
