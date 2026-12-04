defmodule Menard.RunCredoGitTest do
  # a fake git first on PATH, which is the whole VM's: alone, apart from Menard.RunCredoTest
  use ExUnit.Case, async: false

  alias Menard.Run

  @tag :tmp_dir
  test "--changed asks git a fixed few times, however many files have issues", %{tmp_dir: dir} do
    # two git processes per file: a lint of a big change waited on hundreds
    git = fn args -> {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true) end
    git.(["init", "-q"])
    files = for n <- 1..6, do: "f#{n}.ex"
    for f <- files, do: File.write!(Path.join(dir, f), "one\ntwo\n")
    git.(["add", "."])
    git.(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base"])
    for f <- files, do: File.write!(Path.join(dir, f), "one\nTWO\n")

    # a git on PATH that logs each call, then runs the real one; only this project's calls counted
    bin = Path.join(dir, "bin")
    log = Path.join(dir, "git.log")
    File.mkdir_p!(bin)

    File.write!(
      Path.join(bin, "git"),
      "#!/bin/sh\necho \"$*\" >> #{log}\nexec #{System.find_executable("git")} \"$@\"\n"
    )

    File.chmod!(Path.join(bin, "git"), 0o755)
    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)

    issues = for f <- files, line <- [1, 2], do: %{kind: "credo", message: "m", at: "#{f}:#{line}"}

    try do
      assert Enum.map(Run.Lint.only_changed(issues, dir), & &1.at) == Enum.map(files, &"#{&1}:2")
    after
      System.put_env("PATH", path)
    end

    calls = log |> File.read!() |> String.split("\n", trim: true) |> Enum.filter(&String.contains?(&1, dir))
    # ls-files, status, a merge-base on a clean tree, and the diff: a count that does not grow with files
    assert length(calls) <= 4, Enum.join(calls, "\n")
  end
end
