defmodule Menard.RunE2eEnvTest do
  # E2E_ONLY is the whole VM's while it is set, so alone
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  test "e2e without --only does not pass on an E2E_ONLY the server's own environment holds", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, ".mise/tasks"))
    path = Path.join(dir, ".mise/tasks/e2e")
    File.write!(path, ~S|#!/bin/sh
echo "only=[${E2E_ONLY-unset}] args=[$*]"
|)
    File.chmod!(path, 0o755)

    previous = System.get_env("E2E_ONLY")
    System.put_env("E2E_ONLY", "leaked")

    on_exit(fn ->
      if previous, do: System.put_env("E2E_ONLY", previous), else: System.delete_env("E2E_ONLY")
    end)

    assert %{ok: true, tail: tail} = Menard.Run.result(dir, "e2e", [])
    assert tail =~ "only=[unset] args=[]"
  end
end
