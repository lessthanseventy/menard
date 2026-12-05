defmodule Menard.BinCopySeedTest do
  # a fresh install beside a built sibling version, the plugin cache's layout (Menard.Test.Checkout):
  # one module per cold compile, so the bin_copy tests run beside each other
  use ExUnit.Case, async: true

  import Menard.Test.Checkout

  @moduletag tier: :launcher
  @moduletag timeout: 300_000

  @tag :tmp_dir
  test "a fresh install starts from the newest sibling version's deps and build", %{tmp_dir: dir} do
    # 0.8.7's first session: its first boot compiled deps and menard from nothing, 40 s, past the
    # harness's 30 s to connect a server, with 0.8.6 built in the directory beside it
    built = checkout_copy!(dir)
    # what a version that has started once holds: this checkout's own is there only once a test
    # has run its bin/menard
    File.cp!(Path.join(built, "mix.lock"), Path.join(built, "deps/.menard-mix-lock"))
    File.write!(Path.join(built, "deps/.seeded-from-sibling"), "")
    fresh = tracked_copy!(dir, "next")
    # a version that differs in one file, as `git archive` unpacks it: every file stamped with the
    # commit's time, which may be older than the sibling's last compile
    changed = Path.join(fresh, "lib/menard/diff.ex")
    File.write!(changed, File.read!(changed) <> "\n# changed between versions\n")

    sources =
      [Path.join(fresh, "lib") | Path.wildcard(Path.join(fresh, "lib/**"))] ++
        Path.wildcard(Path.join(fresh, "config/*.exs")) ++
        [Path.join(fresh, "mix.exs"), Path.join(fresh, "mix.lock")]

    for f <- sources, do: File.touch!(f, 1_000_000_000)

    refute File.exists?(Path.join(fresh, "deps"))
    beams = Path.wildcard(Path.join(built, "_build/dev/lib/menard/ebin/*.beam"))
    assert length(beams) > 50
    before = Map.new(beams, &{Path.basename(&1), File.stat!(&1, time: :posix).mtime})

    assert {"menard " <> _, 0} =
             System.cmd(Path.join(fresh, "bin/menard"), ["version"],
               env: [{"MIX_ENV", "dev"}],
               stderr_to_stdout: true
             )

    assert File.exists?(Path.join(fresh, "deps/.seeded-from-sibling"))
    assert File.dir?(Path.join(fresh, "_build/dev/lib/sourceror/ebin"))
    assert File.dir?(Path.join(fresh, "_build/dev/lib/menard/ebin"))

    # the seeded manifest names the fresh dir, so most beams are the sibling's, not rebuilt
    kept =
      Enum.count(before, fn {beam, mtime} ->
        match?(
          {:ok, %{mtime: ^mtime}},
          File.stat(Path.join(fresh, "_build/dev/lib/menard/ebin/#{beam}"), time: :posix)
        )
      end)

    assert kept > map_size(before) / 2

    diff_beam = Path.join(fresh, "_build/dev/lib/menard/ebin/Elixir.Menard.Diff.beam")
    assert File.stat!(diff_beam, time: :posix).mtime != before["Elixir.Menard.Diff.beam"]
  end
end
