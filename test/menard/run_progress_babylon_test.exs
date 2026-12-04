defmodule Menard.RunProgressBabylonTest do
  # a fake babylon first on PATH, which is the whole VM's: alone, apart from Menard.RunProgressTest
  use ExUnit.Case, async: false

  alias Menard.Run

  @moduletag :tmp_dir

  @three ~S"""
  echo "ok    first step"
  echo "FAIL  second step"
  echo "      | its screen"
  echo "ok    third step"
  exit 1
  """

  defp e2e_task(dir, body) do
    path = Path.join(dir, ".mise/tasks/e2e")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\n#{body}\n")
    File.chmod!(path, 0o755)
  end

  describe "the first failure of a queued run" do
    setup %{tmp_dir: dir} do
      bin = Path.join(dir, "bin")
      File.mkdir_p!(bin)
      calls = Path.join(dir, "babylon-calls")
      File.write!(Path.join(bin, "babylon"), "#!/bin/sh\necho \"$@\" >>\"#{calls}\"\n")
      File.chmod!(Path.join(bin, "babylon"), 0o755)
      path = System.get_env("PATH")
      System.put_env("PATH", "#{bin}:#{path}")
      on_exit(fn -> System.put_env("PATH", path) end)
      %{dir: dir, calls: calls}
    end

    test "is told to babylon once, at the second step, and passes never", %{dir: dir, calls: calls} do
      e2e_task(dir, @three)
      Run.result(dir, "e2e", [], run_id: 9_000_077, ticket: 5)

      assert [call] = calls |> File.read!() |> String.split("\n", trim: true)
      assert call =~ ~r/^run-queue failed 5 9000077 \{.*second step/
    end

    test "names the run's log on the failure it tells", %{dir: dir, calls: calls} do
      e2e_task(dir, @three)
      %{log: log} = Run.result(dir, "e2e", [], run_id: 9_000_079, ticket: 5)

      assert [call] = calls |> File.read!() |> String.split("\n", trim: true)
      assert call =~ ~s("log":#{Jason.encode!(log)})
    end

    test "a run with no failure tells babylon nothing", %{dir: dir, calls: calls} do
      e2e_task(dir, "echo 'ok    only step'")
      Run.result(dir, "e2e", [], run_id: 9_000_078, ticket: 5)
      refute File.exists?(calls)
    end
  end
end
