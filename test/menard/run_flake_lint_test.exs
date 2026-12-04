defmodule Menard.RunFlakeLintTest do
  use ExUnit.Case, async: true

  alias Menard.Run.FlakeLint

  @moduletag :tmp_dir

  @fix Path.expand("../fixtures/flake_lint", __DIR__)
  # split, so the scanner does not read this file's own fixture text as a call
  @sleep "Process" <> ".sleep(1)"

  defp lint(file, as), do: FlakeLint.lint(as, File.read!(Path.join(@fix, file)))
  defp lines(found), do: Enum.map(found, &(&1.at |> String.split(":") |> List.last() |> String.to_integer()))
  defp git(dir, args), do: {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)

  test "a sleep in a test" do
    found = lint("sleep.exs", "a_test.exs")
    assert lines(found) == [2, 3]
    assert [%{kind: "flake", message: msg} | _] = found
    assert msg =~ "sleeps in a test: wait on the event"
    assert msg =~ "`" <> "Process" <> ".sleep(100)`"
  end

  test "a wall-clock read compared for equality, not for a range" do
    assert lines(lint("clock.exs", "a_test.exs")) == [2]
  end

  test "an unordered collection taken as ordered, unless sorted" do
    assert lines(lint("order.exs", "a_test.exs")) == [2]
  end

  test "a fixed port, not port 0" do
    assert lines(lint("port.exs", "a_test.exs")) == [2]
  end

  test "a fixed path in /tmp" do
    assert lines(lint("tmp.exs", "a_test.exs")) == [2]
  end

  test "shared state is a finding only in a module that runs async" do
    assert lines(lint("async.exs", "a_test.exs")) == [4, 5, 1]
    assert lint("sync.exs", "a_test.exs") == []
  end

  test "a waiver with a why, on the line or the one above, clears it; with none it is a finding" do
    found = lint("waived.exs", "a_test.exs")
    assert lines(found) == [5]
    assert [%{message: msg}] = found
    assert msg =~ "waiver with no why"
  end

  test "a bare waiver on a line of its own is one finding, and the line below is judged as itself" do
    assert lines(lint("bare.exs", "a_test.exs")) == [2, 3]
  end

  test "zig's rules apply inside test blocks, not to the code beside them" do
    assert lines(lint("prod.zig", "src/a.zig")) == [6]
  end

  test "a clean file, and a comment that names a sleep" do
    assert lint("clean.exs", "a_test.exs") == []
  end

  test "a zig test's sleep and fixed path, waived where said" do
    assert lines(lint("sleep.zig", "src/a.zig")) == [2, 3]
  end

  test "an e2e script: a sleep, a tmux off its own server, an unbounded wait, a fixed path" do
    assert lines(lint("e2e.zsh", "e2e/a.zsh")) == [2, 3, 6, 8]
  end

  test "a file that is not a test is not read" do
    assert lint("sleep.exs", "lib/a.ex") == []
  end

  test "only lines changed since the last commit are findings", %{tmp_dir: dir} do
    git(dir, ["init", "-q"])
    File.mkdir_p!(Path.join(dir, "test"))
    path = Path.join(dir, "test/a_test.exs")
    File.write!(path, "test \"a\" do\n  #{@sleep}\nend\n")
    git(dir, ["add", "."])
    git(dir, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base"])

    assert lines(FlakeLint.scan(dir)) == [2]
    assert FlakeLint.changed(dir) == []

    # flake-ok: the fixture's text, written to a file, not called
    File.write!(path, "test \"a\" do\n  #{@sleep}\n  :timer.sleep(2)\nend\n")
    assert [%{at: "test/a_test.exs:3"}] = FlakeLint.changed(dir)
  end

  test "turning a module async, with its shared-state lines old, is a finding on the async line", %{
    tmp_dir: dir
  } do
    git(dir, ["init", "-q"])
    File.mkdir_p!(Path.join(dir, "test"))
    path = Path.join(dir, "test/a_test.exs")
    # flake-ok: the fixture's text, written to a file, not called
    body = "\n  test \"a\" do\n    Application.put_env(:a, :b, 1)\n  end\nend\n"
    File.write!(path, "defmodule ATest do\n  use ExUnit.Case, async: false\n" <> body)
    git(dir, ["add", "."])
    git(dir, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base"])

    File.write!(path, "defmodule ATest do\n  use ExUnit.Case, async: true\n" <> body)
    assert [%{at: "test/a_test.exs:2", message: msg}] = FlakeLint.changed(dir)
    assert msg =~ "shared state at line 5"
  end

  test "a file that is not a test by its path, binary or not, gives no finding", %{tmp_dir: dir} do
    git(dir, ["init", "-q"])
    File.write!(Path.join(dir, "logo.png"), <<0, 1, 2>>)
    # flake-ok: the fixture's text, written to a file, not called
    File.write!(Path.join(dir, "lib.ex"), "Process.sleep(1)\n")
    assert FlakeLint.scan(dir) == []
  end

  test "test/fixtures is not scanned", %{tmp_dir: dir} do
    git(dir, ["init", "-q"])
    File.mkdir_p!(Path.join(dir, "test/fixtures"))
    File.write!(Path.join(dir, "test/fixtures/a_test.exs"), "#{@sleep}\n")
    assert FlakeLint.scan(dir) == []
  end
end
