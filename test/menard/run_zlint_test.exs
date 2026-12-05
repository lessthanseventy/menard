defmodule Menard.RunZlintTest do
  # `run credo` in a Zig repo: zlint's JSON lines as `failures` in credo's shape, for a repo that
  # opted in with a zlint.json.
  # not async: the test puts a stand-in zlint on the process-wide PATH
  use ExUnit.Case, async: false

  alias Menard.Run

  @report ~s({"level":"warn","message":"`catch` statement suppresses errors","code":"suppressed-errors","labels":[{"start":{"line":14,"column":3},"end":{"line":14,"column":8},"primary":false,"label":null}],"source_name":"src/a.zig","help":"x"}\n) <>
            ~s({"level":"warn","message":"unused","code":"unused-decls","labels":[{"start":{"line":3,"column":7},"end":{"line":3,"column":9},"primary":false,"label":null}],"source_name":"src/b.zig"}\n)

  test "reads zlint's JSON lines as credo-shaped failures" do
    assert [
             %{
               kind: "zlint",
               at: "src/a.zig:14",
               message: "`catch` statement suppresses errors (suppressed-errors)"
             },
             %{kind: "zlint", at: "src/b.zig:3", message: "unused (unused-decls)"}
           ] = Run.Lint.zlint_issues(@report)

    assert Run.Lint.zlint_issues("") == []
  end

  @tag :tmp_dir
  test "a repo opts in with a zlint.json", %{tmp_dir: dir} do
    refute Run.Lint.zlint?(dir)
    File.write!(Path.join(dir, "zlint.json"), "{}")
    assert Run.Lint.zlint?(dir)
  end

  @tag :tmp_dir
  test "a zlint.json with no zlint on PATH fails, naming it, instead of skipping", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "zlint.json"), "{}")
    File.mkdir_p!(Path.join(dir, "empty"))
    path = System.get_env("PATH")
    System.put_env("PATH", Path.join(dir, "empty"))
    on_exit(fn -> System.put_env("PATH", path) end)

    assert %{ok: false, failures: [%{kind: "error", message: "zlint is not installed" <> _}]} =
             Run.result(dir, "credo", [])
  end

  @tag :tmp_dir
  test "run credo --changed runs zlint on a Zig repo and keeps the changed lines", %{tmp_dir: dir} do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    File.write!(Path.join(dir, "zlint.json"), "{}")
    File.mkdir_p!(Path.join(dir, "src"))
    File.write!(Path.join(dir, "src/a.zig"), String.duplicate("x\n", 20))
    fake = Path.join(bin, "zlint")
    File.write!(fake, "#!/bin/sh\ncat <<'EOF'\n#{@report}EOF\nexit 0\n")
    File.chmod!(fake, 0o755)
    git = fn args -> {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true) end
    git.(["init", "-q"])
    git.(["add", "zlint.json", "src/a.zig"])
    git.(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base"])

    File.write!(
      Path.join(dir, "src/a.zig"),
      String.replace(String.duplicate("x\n", 20), "x", "y", global: false)
    )

    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    on_exit(fn -> System.put_env("PATH", path) end)

    reply = Run.result(dir, "credo", ["--changed"])
    # a.zig:14 is old; b.zig is not tracked, so every line of it is the edit's
    assert %{ok: false, failures: [%{kind: "zlint", at: "src/b.zig:3"}]} = reply
  end
end
