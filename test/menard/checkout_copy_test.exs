defmodule Menard.CheckoutCopyTest do
  use ExUnit.Case, async: true

  import Menard.Test.Checkout

  @moduletag tier: :launcher
  @moduletag timeout: 300_000

  # a source this checkout edited since its own build is compiled in the copy too (that is bin/menard's
  # freshness check, kept), so "no recompile" is most beams left as they were, not all of them
  @tag :tmp_dir
  test "a checkout copy's first verb does not rebuild the project it was copied with", %{tmp_dir: dir} do
    copy = checkout_copy!(dir)
    beams = Path.wildcard(Path.join(copy, "_build/dev/lib/menard/ebin/*.beam"))
    before = Map.new(beams, &{&1, File.stat!(&1, time: :posix).mtime})
    assert map_size(before) > 50

    assert {out, 0} =
             System.cmd(Path.join(copy, "bin/menard"), ["outline", Path.join(copy, "mix.exs")],
               cd: copy,
               env: [{"MIX_ENV", "dev"}],
               stderr_to_stdout: true
             )

    assert out =~ "project"
    rebuilt = Enum.count(before, fn {beam, mtime} -> File.stat!(beam, time: :posix).mtime != mtime end)
    assert rebuilt < map_size(before) / 2
  end
end
