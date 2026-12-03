defmodule Menard.CheckoutCopyTest do
  use ExUnit.Case, async: true

  import Menard.Test.Checkout

  @moduletag timeout: 300_000

  @tag :tmp_dir
  test "a checkout copy's first verb runs its build as it is, with no compile", %{tmp_dir: dir} do
    copy = checkout_copy!(dir)
    manifest = Path.join(copy, "_build/dev/lib/menard/.mix/compile.elixir")
    before = File.stat!(manifest, time: :posix).mtime

    assert {out, 0} =
             System.cmd(Path.join(copy, "bin/menard"), ["outline", Path.join(copy, "mix.exs")],
               cd: copy,
               env: [{"MIX_ENV", "dev"}],
               stderr_to_stdout: true
             )

    assert out =~ "project"
    assert File.stat!(manifest, time: :posix).mtime == before
  end
end
