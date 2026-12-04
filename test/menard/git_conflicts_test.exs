defmodule Menard.GitConflictsTest do
  use ExUnit.Case, async: true

  alias Menard.Test.GitRepo
  alias Menard.Verbs

  @base """
  defmodule Shop.Cart do
    def total(cart), do: sum(cart)

    def tax(cart), do: cart * 2

    # one
    # two
    # three
    # four

    def same(cart), do: cart
  end
  """

  defp conflicts(dir), do: Verbs.Git.run(%{verb: "conflicts", dir: dir})

  # `main` and `side` each change `total/1` differently from the shared first commit
  defp diverged(dir, path, base, ours, theirs) do
    repo = GitRepo.new(dir)
    GitRepo.commit(repo, %{path => base}, "base")
    GitRepo.branch(repo, "side")
    GitRepo.commit(repo, %{path => ours}, "ours change")
    GitRepo.checkout(repo, "side")
    GitRepo.commit(repo, %{path => theirs}, "theirs change")
    GitRepo.checkout(repo, "main")
    repo
  end

  defp elixir_conflict(dir) do
    diverged(
      dir,
      "lib/cart.ex",
      @base,
      String.replace(@base, "sum(cart)", "sum(cart) + 1"),
      String.replace(@base, "sum(cart)", "sum(cart) + 2")
    )
  end

  @tag :tmp_dir
  test "a rebase stopped on a conflict answers its hunk and the def it sits in", %{tmp_dir: dir} do
    repo = elixir_conflict(dir)
    GitRepo.checkout(repo, "side")
    assert {:error, _} = GitRepo.try_git(repo, ["rebase", "main"])

    assert {:ok, %{op: "rebase", files: [file], step: [1, 1], commit: commit}} = conflicts(repo)
    assert commit.subject == "theirs change"
    assert %{path: "lib/cart.ex", hunks: [hunk]} = file

    assert %{n: 1, line: 2, in: "Shop.Cart.total/1"} = hunk
    refute Map.has_key?(hunk, :in_theirs)
    assert hunk.ours == ["  def total(cart), do: sum(cart) + 1"]
    assert hunk.base == ["  def total(cart), do: sum(cart)"]
    assert hunk.theirs == ["  def total(cart), do: sum(cart) + 2"]
  end

  @tag :tmp_dir
  test "merge.conflictStyle does not change the hunks", %{tmp_dir: dir} do
    repo = elixir_conflict(dir)
    GitRepo.git!(repo, ["config", "merge.conflictStyle", "zdiff3"])
    assert {:error, _} = GitRepo.try_git(repo, ["merge", "side"])

    assert {:ok, %{op: "merge", files: [%{hunks: [hunk]}]}} = conflicts(repo)
    assert hunk.ours == ["  def total(cart), do: sum(cart) + 1"]
    assert hunk.base == ["  def total(cart), do: sum(cart)"]
    assert hunk.theirs == ["  def total(cart), do: sum(cart) + 2"]
    assert hunk.in == "Shop.Cart.total/1"
  end

  @tag :tmp_dir
  test "two conflicts in a file are numbered, each with its own def", %{tmp_dir: dir} do
    repo =
      diverged(
        dir,
        "lib/cart.ex",
        @base,
        @base
        |> String.replace("sum(cart)", "sum(cart) + 1")
        |> String.replace("def same(cart), do: cart", "def same(cart), do: 1"),
        @base
        |> String.replace("sum(cart)", "sum(cart) + 2")
        |> String.replace("def same(cart), do: cart", "def same(cart), do: 2")
      )

    assert {:error, _} = GitRepo.try_git(repo, ["merge", "side"])

    assert {:ok, %{files: [%{hunks: [one, two]}]}} = conflicts(repo)
    assert {one.n, one.line, one.in} == {1, 2, "Shop.Cart.total/1"}
    assert {two.n, two.line, two.in} == {2, 15, "Shop.Cart.same/1"}
  end

  @tag :tmp_dir
  test "conflicts git joins in the working file leave line out rather than guess", %{tmp_dir: dir} do
    base = "a\nb\nc\nd\n"
    repo = diverged(dir, "f.txt", base, "a1\nb\nc\nd1\n", "a2\nb\nc\nd2\n")
    assert {:error, _} = GitRepo.try_git(repo, ["merge", "side"])

    assert {:ok, %{files: [%{hunks: [one, two]}]}} = conflicts(repo)
    assert {one.line, two.line} == {nil, nil}
    assert {one.ours, two.ours} == {["a1"], ["d1"]}
  end

  @tag :tmp_dir
  test "run from a subdirectory it still reads the whole checkout", %{tmp_dir: dir} do
    repo = elixir_conflict(dir)
    assert {:error, _} = GitRepo.try_git(repo, ["merge", "side"])

    assert {:ok, %{files: [%{path: "lib/cart.ex", hunks: [%{in: "Shop.Cart.total/1", line: 2}]}]}} =
             conflicts(Path.join(repo, "lib"))
  end

  test "the text answer leaves out a line it does not know" do
    reply = %{op: "merge", files: [%{path: "f", hunks: [%{n: 1, line: nil, in: nil}]}]}
    assert Verbs.Git.text(reply, %{}) == "merge\nf\n  #1"
  end

  @tag :tmp_dir
  test "a cherry-pick conflict in a Zig fn names the fn", %{tmp_dir: dir} do
    zig =
      "const std = @import(\"std\");\n\npub fn add(a: i32, b: i32) i32 {\n    return a + b;\n}\n\nfn keep() void {}\n"

    repo =
      diverged(
        dir,
        "src/m.zig",
        zig,
        String.replace(zig, "a + b", "a + b + 1"),
        String.replace(zig, "a + b", "b + a")
      )

    assert {:error, _} = GitRepo.try_git(repo, ["cherry-pick", "side"])

    assert {:ok, %{op: "cherry_pick", files: [%{hunks: [hunk]}]}} = conflicts(repo)
    assert hunk.in == "pub fn add"
  end

  @tag :tmp_dir
  test "an am stopped on a conflict answers am, not rebase", %{tmp_dir: dir} do
    repo = elixir_conflict(dir)
    patches = GitRepo.git!(repo, ["format-patch", "-1", "side", "-o", Path.join(dir, "patches")])
    assert {:error, _} = GitRepo.try_git(repo, ["am", "--3way", Path.expand(patches, repo)])

    assert {:ok, %{op: "am", files: [%{hunks: [%{in: "Shop.Cart.total/1"}]}]} = reply} = conflicts(repo)
    refute Map.has_key?(reply, :commit)
  end

  @tag :tmp_dir
  test "a revert stopped on a conflict answers its hunks", %{tmp_dir: dir} do
    repo = GitRepo.new(dir)
    GitRepo.commit(repo, %{"lib/cart.ex" => @base}, "base")

    first =
      GitRepo.commit(repo, %{"lib/cart.ex" => String.replace(@base, "sum(cart)", "sum(cart) + 1")}, "first")

    GitRepo.commit(repo, %{"lib/cart.ex" => String.replace(@base, "sum(cart)", "sum(cart) + 2")}, "second")
    assert {:error, _} = GitRepo.try_git(repo, ["revert", "--no-edit", first])

    assert {:ok, %{op: "revert", commit: %{subject: "first"}, files: [%{hunks: [_]}]}} = conflicts(repo)
  end

  @tag :tmp_dir
  test "a delete/modify conflict answers its kind and no hunks", %{tmp_dir: dir} do
    repo = GitRepo.new(dir)
    GitRepo.commit(repo, %{"a.txt" => "one\n"}, "base")
    GitRepo.branch(repo, "side")
    GitRepo.commit(repo, %{"a.txt" => nil}, "delete")
    GitRepo.checkout(repo, "side")
    GitRepo.commit(repo, %{"a.txt" => "two\n"}, "modify")
    GitRepo.checkout(repo, "main")

    assert {:error, _} = GitRepo.try_git(repo, ["merge", "side"])
    assert {:ok, %{op: "merge", files: [file]}} = conflicts(repo)
    assert file == %{path: "a.txt", kind: "deleted_by_us"}
  end

  @tag :tmp_dir
  test "a clean repo answers none", %{tmp_dir: dir} do
    repo = GitRepo.new(dir)
    GitRepo.commit(repo, %{"a.txt" => "one\n"}, "base")
    assert conflicts(repo) == {:ok, %{op: "none", files: []}}
  end

  @tag :tmp_dir
  test "from a linked worktree it reads that worktree's rebase", %{tmp_dir: dir} do
    repo = elixir_conflict(dir)
    tree = GitRepo.worktree_add(repo, "side")
    assert {:error, _} = GitRepo.try_git(tree, ["rebase", "main"])

    assert {:ok, %{op: "rebase", files: [%{hunks: [_]}]}} = conflicts(tree)
    assert conflicts(repo) == {:ok, %{op: "none", files: []}}
  end
end
