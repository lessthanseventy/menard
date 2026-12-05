defmodule Menard.TiersTest do
  use ExUnit.Case, async: true

  alias Menard.Test.GitRepo
  alias Menard.Test.Tiers

  @root Path.expand("../..", __DIR__)

  test "a branch that changed nothing on a tier's paths leaves that tier out" do
    assert Enum.sort(Tiers.skipped(["lib/menard/clause.ex", "test/menard/clause_test.exs"])) ==
             [:flaky, :launcher, :zig_runner]

    assert Tiers.skipped(["lib/menard/run/zig.ex"]) == [:launcher]
    assert Enum.sort(Tiers.skipped(["bin/menard"])) == [:flaky, :zig_runner]
    assert Enum.sort(Tiers.skipped(["lib/menard/run/judge.ex"])) == [:launcher, :zig_runner]
  end

  test "nothing changed, or a file every tier stands on, runs them all" do
    assert Tiers.skipped([]) == []
    assert Tiers.skipped(["lib/menard/clause.ex", "mix.lock"]) == []
    assert Tiers.skipped(["test/support/host.ex"]) == []
  end

  test "a tier whose own test file changed runs" do
    changed = ["lib/menard/clause.ex", "test/menard/run_zig_test.exs"]

    assert Enum.sort(Tiers.skipped(changed, %{zig_runner: ["test/menard/run_zig_test.exs"]})) ==
             [:flaky, :launcher]
  end

  test "a run that names its test files leaves nothing out" do
    assert Tiers.skipped_here(@root, ["test", "test/menard/run_zig_test.exs:12"]) == []
    assert Tiers.skipped_here(@root, ["test", "--only", "expert_index", "test/menard"]) == []
  end

  @tag :tmp_dir
  test "what a branch changed is its commits since main and its working tree", %{tmp_dir: dir} do
    repo = GitRepo.new(dir)
    GitRepo.commit(repo, %{"lib/menard/clause.ex" => "a"}, "main")
    assert Tiers.skipped_here(repo, ["test"]) == []

    # bin/release gates on main with CHANGELOG.md not yet committed: every tier still runs
    File.write!(Path.join(repo, "CHANGELOG.md"), "## 1.0.0")
    assert Tiers.skipped_here(repo, ["test"]) == []
    File.rm!(Path.join(repo, "CHANGELOG.md"))

    GitRepo.checkout(repo, GitRepo.branch(repo, "work"))
    GitRepo.commit(repo, %{"lib/menard/clause.ex" => "b"}, "work")
    assert Enum.sort(Tiers.skipped_here(repo, ["test"])) == [:flaky, :launcher, :zig_runner]

    File.mkdir_p!(Path.join(repo, "bin"))
    File.write!(Path.join(repo, "bin/menard"), "untracked")
    assert Enum.sort(Tiers.skipped_here(repo, ["test"])) == [:flaky, :zig_runner]

    zig_test = "defmodule T do\n  @moduletag tier: :zig_runner\nend\n"
    GitRepo.commit(repo, %{"test/menard/run_zig_test.exs" => zig_test}, "its test")
    assert Tiers.skipped_here(repo, ["test"]) == [:flaky]
  end

  test "a checkout git cannot compare with main leaves nothing out" do
    outside = Path.join(System.tmp_dir!(), "menard-tiers-#{System.pid()}")
    File.mkdir_p!(outside)
    on_exit(fn -> File.rm_rf!(outside) end)
    assert Tiers.skipped_here(outside, ["test"]) == []
  end

  test "every path a tier names is in the checkout, and every tiered module names a tier there is" do
    for {tier, paths} <- Tiers.paths(), path <- paths do
      assert File.exists?(Path.join(@root, path)), "#{tier} names #{path}, which is not in the checkout"
    end

    tiers = Tiers.paths() |> Map.delete(:always) |> Map.keys() |> Enum.sort() |> Enum.map(&to_string/1)

    used =
      for file <- Path.wildcard(Path.join(@root, "test/menard/*_test.exs")),
          [_, tier] <- Regex.scan(~r/^  @moduletag tier: :(\w+)/m, File.read!(file)),
          do: tier

    assert Enum.sort(Enum.uniq(used)) == tiers
  end
end
