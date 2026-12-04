defmodule Menard.GitRangeTest do
  use ExUnit.Case, async: true

  alias Menard.Test.GitRepo
  alias Menard.Verbs

  defp mod(body), do: "defmodule Shop.Cart do\n#{body}end\n"

  defp range(repo, a, b), do: Verbs.Git.run(%{verb: "diff", range: true, a: a, b: b, dir: repo})

  # main has one commit, `feat` three on top of it; then main moves on and `feat` is rebased
  # (cherry-picked) onto it, optionally without its middle commit
  defp rebased(dir, opts \\ []) do
    repo = GitRepo.new(dir)
    GitRepo.commit(repo, %{"README" => "hi\n"}, "root")
    GitRepo.branch(repo, "feat")
    GitRepo.checkout(repo, "feat")
    one = GitRepo.commit(repo, %{"lib/a.ex" => mod("  def a(x), do: x\n")}, "add a")
    two = GitRepo.commit(repo, %{"lib/b.ex" => mod("  def b(x), do: x\n")}, "add b")
    three = GitRepo.commit(repo, %{"lib/c.ex" => mod("  def c(x), do: x\n")}, "add c")
    old_tip = GitRepo.git!(repo, ["rev-parse", "HEAD"])

    GitRepo.checkout(repo, "main")
    GitRepo.commit(repo, %{"README" => "hi\nmoved\n"}, "main moves")
    GitRepo.branch(repo, "feat2")
    GitRepo.checkout(repo, "feat2")
    picks = if opts[:drop_middle], do: [one, three], else: [one, two, three]
    for sha <- picks, do: GitRepo.git!(repo, ["cherry-pick", sha])
    {repo, old_tip, "feat2", %{one: one, two: two, three: three}}
  end

  @tag :tmp_dir
  test "a branch rebased onto a moved main answers every commit same", %{tmp_dir: dir} do
    {repo, old, new, _} = rebased(dir)

    assert {:ok, %{same: 3, changed: 0, dropped: 0, added: 0}} = range(repo, old, new)
  end

  @tag :tmp_dir
  test "a commit the rebase lost is dropped, by its subject and sha", %{tmp_dir: dir} do
    {repo, old, new, shas} = rebased(dir, drop_middle: true)

    assert {:ok, %{same: 2, dropped: 1, added: 0, commits: commits}} = range(repo, old, new)
    assert [%{state: "dropped", subject: "add b", old: sha}] = Enum.filter(commits, &(&1.state == "dropped"))
    assert sha == shas.two
    assert Enum.at(commits, 0).state == "dropped"
  end

  @tag :tmp_dir
  test "an amended commit is changed, naming the function that differs", %{tmp_dir: dir} do
    repo = GitRepo.new(dir)
    GitRepo.commit(repo, %{"README" => "hi\n"}, "root")
    GitRepo.branch(repo, "old")
    GitRepo.checkout(repo, "old")
    GitRepo.commit(repo, %{"lib/a.ex" => mod("  def a(x), do: x\n  def b(x), do: x\n")}, "add a and b")
    GitRepo.checkout(repo, "main")
    GitRepo.branch(repo, "new")
    GitRepo.checkout(repo, "new")
    GitRepo.commit(repo, %{"lib/a.ex" => mod("  def a(x), do: x\n  def b(x), do: x + 1\n")}, "add a and b")

    assert {:ok, %{same: 0, changed: 1, dropped: 0, added: 0, commits: [c]}} = range(repo, "old", "new")
    assert %{state: "changed", functions: ["lib/a.ex Shop.Cart.b/1"]} = c
  end

  @tag :tmp_dir
  test "a def only one version of a commit deletes is named", %{tmp_dir: dir} do
    repo = GitRepo.new(dir)
    both = mod("  def a(x), do: x\n  def b(x), do: x\n")
    GitRepo.commit(repo, %{"lib/a.ex" => both}, "root")
    GitRepo.branch(repo, "old")
    GitRepo.checkout(repo, "old")
    GitRepo.commit(repo, %{"lib/a.ex" => mod("  def a(x), do: x\n")}, "trim")
    GitRepo.checkout(repo, "main")
    GitRepo.branch(repo, "new")
    GitRepo.checkout(repo, "new")
    GitRepo.commit(repo, %{"lib/a.ex" => mod("  def a(x), do: x + 1\n  def b(x), do: x\n")}, "trim")

    assert {:ok, %{changed: 1, commits: [c]}} = range(repo, "old", "new")
    assert c.functions == ["lib/a.ex Shop.Cart.a/1", "lib/a.ex Shop.Cart.b/1"]
  end

  @tag :tmp_dir
  test "a changed commit whose file has no functions names the file by its hunks", %{tmp_dir: dir} do
    repo = GitRepo.new(dir)
    GitRepo.commit(repo, %{"README" => "hi\n"}, "root")
    GitRepo.branch(repo, "old")
    GitRepo.checkout(repo, "old")
    GitRepo.commit(repo, %{"notes.txt" => "one\n"}, "notes")
    GitRepo.checkout(repo, "main")
    GitRepo.branch(repo, "new")
    GitRepo.checkout(repo, "new")
    GitRepo.commit(repo, %{"notes.txt" => "two\n"}, "notes")

    assert {:ok, %{changed: 1, commits: [c]}} = range(repo, "old", "new")
    assert %{state: "changed", functions: [], hunks: [%{path: "notes.txt"}]} = c
  end

  @tag :tmp_dir
  test "a renamed and edited plain file whose context moved: no hunk differs", %{tmp_dir: dir} do
    repo = GitRepo.new(dir)
    GitRepo.commit(repo, %{"notes.txt" => "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\n"}, "root")
    GitRepo.branch(repo, "old")
    GitRepo.checkout(repo, "old")
    GitRepo.git!(repo, ["mv", "notes.txt", "memo.txt"])

    pick =
      GitRepo.commit(
        repo,
        %{"memo.txt" => "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\n"},
        "rename"
      )

    GitRepo.checkout(repo, "main")
    GitRepo.commit(repo, %{"notes.txt" => "one\ntwo\nthree\nfour\nfive\nSIX\nseven\neight\n"}, "main moves")
    GitRepo.branch(repo, "new")
    GitRepo.checkout(repo, "new")
    GitRepo.git!(repo, ["cherry-pick", pick])

    assert {:ok, %{changed: 1, commits: [%{state: "changed"} = c]}} = range(repo, "old", "new")
    refute Map.has_key?(c, :hunks)
  end

  @tag :tmp_dir
  test "a commit only the new side has is added", %{tmp_dir: dir} do
    {repo, old, new, _} = rebased(dir)
    GitRepo.commit(repo, %{"lib/d.ex" => mod("  def d(x), do: x\n")}, "add d")

    assert {:ok, %{same: 3, added: 1, commits: commits}} = range(repo, old, new)
    assert %{state: "added", subject: "add d"} = List.last(commits)
  end
end
