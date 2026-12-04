defmodule Menard.RunLintChangedTest do
  use ExUnit.Case, async: true

  alias Menard.Run.Lint

  @moduletag :tmp_dir

  defp git(dir, args), do: {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)

  defp commit(dir) do
    git(dir, ["add", "."])
    git(dir, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base"])
  end

  defp ats(issues, dir), do: issues |> Lint.only_changed(dir) |> Enum.map(& &1.at)
  defp issues(ats), do: for(at <- ats, do: %{kind: "x", message: "m", at: at})

  test "a user's diff.noprefix or mnemonicPrefix does not hide the changed lines", %{tmp_dir: dir} do
    git(dir, ["init", "-q"])
    File.write!(Path.join(dir, "a.ex"), "one\ntwo\n")
    commit(dir)
    File.write!(Path.join(dir, "a.ex"), "one\nTWO\n")

    for setting <- ["diff.noprefix", "diff.mnemonicPrefix"] do
      git(dir, ["config", setting, "true"])
      assert ats(issues(~w(a.ex:1 a.ex:2)), dir) == ~w(a.ex:2), setting
      git(dir, ["config", "--unset", setting])
    end
  end

  test "a file credo left unparsed counts only where the branch changed the file", %{tmp_dir: dir} do
    git(dir, ["init", "-q"])
    File.write!(Path.join(dir, "old.ex"), "one\n")
    File.write!(Path.join(dir, "edited.ex"), "one\ntwo\n")
    File.write!(Path.join(dir, "cut.ex"), "one\ntwo\n")
    commit(dir)
    File.write!(Path.join(dir, "edited.ex"), "one\nTWO\n")
    File.write!(Path.join(dir, "cut.ex"), "one\n")
    File.write!(Path.join(dir, "new.ex"), "x\n")

    unparsed = issues(~w(old.ex:1 edited.ex:1 cut.ex:1 new.ex:1))

    assert unparsed |> Lint.only_changed_files(dir) |> Enum.map(& &1.at) ==
             ~w(edited.ex:1 cut.ex:1 new.ex:1)
  end

  test "a changed file that is not Elixir is not parsed as Elixir", %{tmp_dir: dir} do
    git(dir, ["init", "-q"])
    File.write!(Path.join(dir, "h.json"), ~s({\n  "a": 1\n}\n))
    File.write!(Path.join(dir, "a.ex"), "one\ntwo\n")
    commit(dir)
    File.write!(Path.join(dir, "h.json"), ~s({\n  "a": 2\n}\n))
    File.write!(Path.join(dir, "a.ex"), "one\nTWO\n")

    stderr = ExUnit.CaptureIO.capture_io(:stderr, fn -> assert ats([], dir) == [] end)

    assert stderr == ""
  end

  test "a path with a colon is read by its last colon", %{tmp_dir: dir} do
    git(dir, ["init", "-q"])
    File.write!(Path.join(dir, "a:b.ex"), "one\ntwo\n")
    commit(dir)
    File.write!(Path.join(dir, "a:b.ex"), "one\nTWO\n")

    assert ats(issues(["a:b.ex:1", "a:b.ex:2"]), dir) == ["a:b.ex:2"]
  end

  test "a clean tree on a branch reads the branch's own commits, from its merge-base with main", %{
    tmp_dir: dir
  } do
    git(dir, ["init", "-q", "-b", "main"])
    File.write!(Path.join(dir, "a.ex"), "one\ntwo\n")
    commit(dir)
    git(dir, ["checkout", "-qb", "topic"])
    File.write!(Path.join(dir, "a.ex"), "one\nTWO\n")
    commit(dir)

    assert ats(issues(~w(a.ex:1 a.ex:2)), dir) == ~w(a.ex:2)
  end

  test "an untracked file does not hide the branch's commits", %{tmp_dir: dir} do
    git(dir, ["init", "-q", "-b", "main"])
    File.write!(Path.join(dir, "a.ex"), "one\ntwo\n")
    commit(dir)
    git(dir, ["checkout", "-qb", "topic"])
    File.write!(Path.join(dir, "a.ex"), "one\nTWO\n")
    commit(dir)
    File.write!(Path.join(dir, "scratch.ex"), "x\n")

    assert ats(issues(~w(a.ex:1 a.ex:2 scratch.ex:1)), dir) == ~w(a.ex:2 scratch.ex:1)
  end

  test "a staged file in a repo with no commits is all its own", %{tmp_dir: dir} do
    git(dir, ["init", "-q"])
    File.write!(Path.join(dir, "a.ex"), "one\ntwo\n")
    git(dir, ["add", "a.ex"])

    assert ats(issues(~w(a.ex:1 a.ex:2)), dir) == ~w(a.ex:1 a.ex:2)
  end
end
