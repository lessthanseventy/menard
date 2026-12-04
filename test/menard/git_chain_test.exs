defmodule Menard.GitChainTest do
  use ExUnit.Case, async: true

  alias Menard.Git.Chain
  alias Menard.Test.GitRepo
  alias Menard.Verbs

  @moduletag :tmp_dir

  defp chain(repo, params), do: Verbs.Git.run(Map.merge(%{verb: "chain", dir: repo}, params))

  defp tip(repo, branch), do: GitRepo.git!(repo, ["rev-parse", branch])

  defp parent(repo, rev), do: tip(repo, rev <> "^")

  defp count(repo, range), do: String.to_integer(GitRepo.git!(repo, ["rev-list", "--count", range]))

  defp repo(dir, files \\ %{"a.txt" => "a\n"}) do
    repo = GitRepo.new(dir)
    GitRepo.commit(repo, files, "base")
    repo
  end

  # `name` made from `from` in a worktree of its own, with one commit adding `name.txt`
  defp step(repo, name, from, files \\ nil) do
    GitRepo.git!(repo, ["branch", name, from])
    tree = GitRepo.worktree_add(repo, name)
    GitRepo.commit(tree, files || %{"#{name}.txt" => "#{name}\n"}, name)
    tree
  end

  test "a 3-step chain onto a moved main moves all three, each keeping its one commit", %{tmp_dir: dir} do
    repo = repo(dir)
    for {name, from} <- [{"s1", "main"}, {"s2", "s1"}, {"s3", "s2"}], do: step(repo, name, from)
    old = Map.new(~w(s1 s2 s3), &{&1, tip(repo, &1)})
    main = GitRepo.commit(repo, %{"main.txt" => "m\n"}, "main moves")

    assert {:ok, %{done: true, chain_ok: true, branches: branches}} = chain(repo, %{branches: ~w(s1 s2 s3)})

    assert [
             %{branch: "s1", commits: 1, unchanged: false},
             %{branch: "s2", commits: 1, unchanged: false},
             %{branch: "s3", commits: 1, unchanged: false}
           ] = branches

    for %{branch: b} = reply <- branches do
      assert reply.old == old[b]
      assert reply.new == tip(repo, b)
    end

    assert parent(repo, "s1") == main
    assert parent(repo, "s2") == tip(repo, "s1")
    assert parent(repo, "s3") == tip(repo, "s2")
    refute Chain.in_progress?(repo)
  end

  test "a step with a follow-up fix commit keeps both commits", %{tmp_dir: dir} do
    repo = repo(dir)
    step(repo, "s1", "main")
    tree2 = step(repo, "s2", "s1")
    GitRepo.commit(tree2, %{"s2.txt" => "s2 fixed\n"}, "s2 fix")
    step(repo, "s3", "s2")
    GitRepo.commit(repo, %{"main.txt" => "m\n"}, "main moves")

    assert {:ok, %{chain_ok: true, branches: [_, %{branch: "s2", commits: 2}, %{commits: 1}]}} =
             chain(repo, %{branches: ~w(s1 s2 s3)})

    assert count(repo, "s1..s2") == 2
    assert GitRepo.git!(repo, ["show", "s3:s2.txt"]) == "s2 fixed"
  end

  test "a forked stack listed in order becomes one chain, the forked step keeping only its own commit",
       %{tmp_dir: dir} do
    repo = repo(dir)
    step(repo, "s1", "main")
    step(repo, "s2", "s1")
    step(repo, "s3", "main")
    main = GitRepo.commit(repo, %{"main.txt" => "m\n"}, "main moves")

    assert {:ok, %{chain_ok: true, branches: [_, _, %{branch: "s3", commits: 1}]}} =
             chain(repo, %{branches: ~w(s1 s2 s3)})

    assert parent(repo, "s3") == tip(repo, "s2")
    assert count(repo, main <> "..s3") == 3
  end

  test "a branch with no worktree moves through a temporary one, gone after", %{tmp_dir: dir} do
    repo = repo(dir)
    tree1 = step(repo, "s1", "main")
    GitRepo.git!(tree1, ["checkout", "-q", "-b", "s2"])
    GitRepo.commit(tree1, %{"s2.txt" => "s2\n"}, "s2")
    GitRepo.git!(tree1, ["checkout", "-q", "s1"])
    GitRepo.commit(repo, %{"main.txt" => "m\n"}, "main moves")
    trees = trees(repo)

    assert {:ok, %{chain_ok: true, branches: [_, %{branch: "s2", commits: 1}]}} =
             chain(repo, %{branches: ~w(s1 s2)})

    assert parent(repo, "s2") == tip(repo, "s1")
    assert trees(repo) == trees
  end

  defp trees(repo) do
    for "worktree " <> path <- String.split(GitRepo.git!(repo, ["worktree", "list", "--porcelain"]), "\n"),
        do: path
  end

  test "a dirty worktree is refused and nothing moves", %{tmp_dir: dir} do
    repo = repo(dir)
    step(repo, "s1", "main")
    tree2 = step(repo, "s2", "s1")
    GitRepo.commit(repo, %{"main.txt" => "m\n"}, "main moves")
    File.write!(Path.join(tree2, "s2.txt"), "half done\n")
    old = {tip(repo, "s1"), tip(repo, "s2")}

    assert {:error, message} = chain(repo, %{branches: ~w(s1 s2)})
    assert message =~ "s2's worktree #{tree2} is not clean"
    assert {tip(repo, "s1"), tip(repo, "s2")} == old
    refute Chain.in_progress?(repo)
  end

  # main and s2 each change a.txt's line; s1 and s3 add files of their own
  defp conflicted(dir) do
    repo = repo(dir)
    step(repo, "s1", "main")
    tree2 = step(repo, "s2", "s1", %{"a.txt" => "a from s2\n"})
    step(repo, "s3", "s2")
    GitRepo.commit(repo, %{"a.txt" => "a from main\n"}, "main moves")
    {repo, tree2}
  end

  test "a conflict on step 2 stops with its hunks; resolve and continue finish step 3", %{tmp_dir: dir} do
    {repo, tree2} = conflicted(dir)

    assert {:ok, %{done: false, branches: [%{branch: "s1", commits: 1}], stopped: stopped}} =
             chain(repo, %{branches: ~w(s1 s2 s3)})

    assert %{branch: "s2", worktree: ^tree2, conflicts: %{op: "rebase", files: [%{path: "a.txt"}]}} = stopped

    assert {:error, message} = chain(repo, %{continue: true})
    assert message =~ "still in progress"

    assert {:ok, %{done: true, next: "menard git chain --continue"}} =
             Verbs.Git.run(%{verb: "resolve", dir: tree2, file: "a.txt", hunks: ["1=theirs"]})

    assert {:ok, %{done: true, chain_ok: true, branches: [_, %{branch: "s2"}, %{branch: "s3", commits: 1}]}} =
             chain(repo, %{continue: true})

    assert GitRepo.git!(repo, ["show", "s3:a.txt"]) == "a from s2"
    assert parent(repo, "s3") == tip(repo, "s2")
    refute Chain.in_progress?(repo)
  end

  test "--continue after a rebase aborted by hand is refused: the branch never moved", %{tmp_dir: dir} do
    {repo, tree2} = conflicted(dir)
    old2 = tip(repo, "s2")

    assert {:ok, %{done: false}} = chain(repo, %{branches: ~w(s1 s2 s3)})
    GitRepo.git!(tree2, ["rebase", "--abort"])

    assert {:error, message} = chain(repo, %{continue: true})
    assert message =~ "s2"
    assert message =~ "did not move"
    assert tip(repo, "s2") == old2
    assert Chain.in_progress?(repo)

    assert {:ok, %{aborted: true}} = chain(repo, %{abort: true})
    refute Chain.in_progress?(repo)
  end

  test "a rebase that fails with no conflict is marked stopped: --continue does not re-run it", %{
    tmp_dir: dir
  } do
    repo = repo(dir)
    step(repo, "s1", "main")
    GitRepo.commit(repo, %{"main.txt" => "m\n"}, "main moves")
    old1 = tip(repo, "s1")

    # the chain's own git reads the user's config: a local hooksPath outranks a global one
    hook = Path.join([repo, ".git", "hooks", "pre-rebase"])
    GitRepo.git!(repo, ["config", "core.hooksPath", Path.dirname(hook)])
    File.mkdir_p!(Path.dirname(hook))
    File.write!(hook, "#!/bin/sh\nexit 1\n")
    File.chmod!(hook, 0o755)

    assert {:error, failed} = chain(repo, %{branches: ["s1"]})
    assert failed =~ "no conflict to resolve"
    File.rm!(hook)

    assert {:error, message} = chain(repo, %{continue: true})
    assert message =~ "did not move"
    assert tip(repo, "s1") == old1
  end

  test "--abort after a stop on step 2 puts steps 1 and 2 back to their old tips", %{tmp_dir: dir} do
    {repo, tree2} = conflicted(dir)
    old = Map.new(~w(s1 s2 s3), &{&1, tip(repo, &1)})

    assert {:ok, %{done: false}} = chain(repo, %{branches: ~w(s1 s2 s3)})
    refute tip(repo, "s1") == old["s1"]

    assert {:ok, %{aborted: true}} = chain(repo, %{abort: true})
    assert Map.new(~w(s1 s2 s3), &{&1, tip(repo, &1)}) == old
    assert GitRepo.git!(tree2, ["status", "--porcelain"]) == ""
    refute Chain.in_progress?(repo)
  end

  test "--abort after resolve finished step 2's rebase puts every branch back", %{tmp_dir: dir} do
    {repo, tree2} = conflicted(dir)
    old = Map.new(~w(s1 s2 s3), &{&1, tip(repo, &1)})

    assert {:ok, %{done: false}} = chain(repo, %{branches: ~w(s1 s2 s3)})

    assert {:ok, %{done: true}} =
             Verbs.Git.run(%{verb: "resolve", dir: tree2, file: "a.txt", hunks: ["1=theirs"]})

    refute tip(repo, "s2") == old["s2"]

    assert {:ok, %{aborted: true}} = chain(repo, %{abort: true})
    assert Map.new(~w(s1 s2 s3), &{&1, tip(repo, &1)}) == old
    assert GitRepo.git!(tree2, ["status", "--porcelain"]) == ""
  end

  test "a chain already in place answers every branch unchanged", %{tmp_dir: dir} do
    repo = repo(dir)
    step(repo, "s1", "main")
    step(repo, "s2", "s1")
    old = {tip(repo, "s1"), tip(repo, "s2")}

    assert {:ok,
            %{chain_ok: true, branches: [%{unchanged: true, commits: 1}, %{unchanged: true, commits: 1}]}} =
             chain(repo, %{branches: ~w(s1 s2)})

    assert {tip(repo, "s1"), tip(repo, "s2")} == old
  end
end
