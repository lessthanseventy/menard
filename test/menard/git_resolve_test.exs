defmodule Menard.GitResolveTest do
  use ExUnit.Case, async: true

  alias Menard.Git.Conflicts
  alias Menard.Test.GitRepo
  alias Menard.Test.Host
  alias Menard.Verbs

  @moduletag :tmp_dir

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

  defp ours(text),
    do: text |> String.replace("sum(cart)", "sum(cart) + 1") |> String.replace("do: cart\n", "do: 1\n")

  defp theirs(text),
    do: text |> String.replace("sum(cart)", "sum(cart) + 2") |> String.replace("do: cart\n", "do: 2\n")

  defp resolve(repo, file, hunks, extra \\ %{}),
    do: Verbs.Git.run(Map.merge(%{verb: "resolve", dir: repo, file: file, hunks: hunks}, extra))

  # `main` and `side` each change both defs; the rebase of `side` onto `main` stops on them
  defp stopped(dir, extra \\ %{}) do
    repo = GitRepo.new(dir)
    GitRepo.commit(repo, Map.merge(%{"lib/cart.ex" => @base}, extra), "base")
    GitRepo.branch(repo, "side")
    GitRepo.commit(repo, %{"lib/cart.ex" => ours(@base)}, "ours change")
    GitRepo.checkout(repo, "side")
    GitRepo.commit(repo, %{"lib/cart.ex" => theirs(@base)}, "theirs change")
    assert {:error, _} = GitRepo.try_git(repo, ["rebase", "main"])
    repo
  end

  test "a 2-hunk conflict resolved 1=ours 2=theirs is written, staged and the rebase continues to done",
       %{tmp_dir: dir} do
    repo = stopped(dir)

    assert {:ok, reply} = resolve(repo, "lib/cart.ex", ["1=ours", "2=theirs"])

    assert %{resolved: [1, 2], open: [], staged: true, compile: "skipped", continued: true, done: true} =
             reply

    assert reply.head == GitRepo.git!(repo, ["rev-parse", "HEAD"])

    expected =
      @base |> String.replace("sum(cart)", "sum(cart) + 1") |> String.replace("do: cart\n", "do: 2\n")

    assert File.read!(Path.join(repo, "lib/cart.ex")) == expected
    assert GitRepo.git!(repo, ["status", "--porcelain"]) == ""
    assert GitRepo.git!(repo, ["rev-parse", "--abbrev-ref", "HEAD"]) == "side"
    assert GitRepo.git!(repo, ["log", "-1", "--format=%s"]) == "theirs change"
  end

  test "a hunk left unnamed keeps its markers and is open: nothing is staged", %{tmp_dir: dir} do
    repo = stopped(dir)

    assert {:ok, %{resolved: [1], open: [2], staged: false} = reply} =
             resolve(repo, "lib/cart.ex", ["1=ours"])

    refute Map.has_key?(reply, :done)

    text = File.read!(Path.join(repo, "lib/cart.ex"))
    assert text =~ "def total(cart), do: sum(cart) + 1"

    assert text =~
             "<<<<<<< ours\n  def same(cart), do: 1\n||||||| base\n  def same(cart), do: cart\n=======\n  def same(cart), do: 2\n>>>>>>> theirs"

    refute text =~ "sum(cart) + 2"
    assert GitRepo.git!(repo, ["ls-files", "-u"]) != ""

    assert {:ok, %{open: [], staged: true, done: true}} =
             resolve(repo, "lib/cart.ex", ["2=theirs"], %{all: "ours"})
  end

  test "hunks named over two calls are both kept", %{tmp_dir: dir} do
    repo = stopped(dir)

    assert {:ok, %{resolved: [1], open: [2]}} = resolve(repo, "lib/cart.ex", ["1=ours"])

    assert {:ok, %{resolved: [1, 2], open: [], staged: true, done: true}} =
             resolve(repo, "lib/cart.ex", ["2=theirs"])

    expected =
      @base |> String.replace("sum(cart)", "sum(cart) + 1") |> String.replace("do: cart\n", "do: 2\n")

    assert File.read!(Path.join(repo, "lib/cart.ex")) == expected
  end

  test "--all fills only the hunks no earlier call picked", %{tmp_dir: dir} do
    repo = stopped(dir)

    assert {:ok, %{open: [2]}} = resolve(repo, "lib/cart.ex", ["1=ours"])

    assert {:ok, %{resolved: [1, 2], open: []}} =
             resolve(repo, "lib/cart.ex", [], %{all: "theirs", continue: false})

    assert File.read!(Path.join(repo, "lib/cart.ex")) =~ "sum(cart) + 1"
  end

  test "a resolution that leaves Elixir unparseable is refused with the file untouched", %{tmp_dir: dir} do
    repo = stopped(dir)
    before = File.read!(Path.join(repo, "lib/cart.ex"))

    broken = %{n: 1, take: "text", text: "  def total(cart), do: ("}
    assert {:error, message} = resolve(repo, "lib/cart.ex", [broken, "2=ours"])
    assert message =~ "refusing to write"

    assert File.read!(Path.join(repo, "lib/cart.ex")) == before
    assert GitRepo.git!(repo, ["ls-files", "-u"]) != ""
  end

  test "naming hunk 3 of 2 is refused with the hunks listed", %{tmp_dir: dir} do
    repo = stopped(dir)
    before = File.read!(Path.join(repo, "lib/cart.ex"))

    assert {:error, message} = resolve(repo, "lib/cart.ex", ["1=ours", "3=theirs"])
    assert message == "no hunk 3: this file has 2 (1, 2)"
    assert File.read!(Path.join(repo, "lib/cart.ex")) == before
  end

  test "a file that is not conflicted says which are", %{tmp_dir: dir} do
    repo = stopped(dir)
    assert {:error, message} = resolve(repo, "lib/other.ex", ["1=ours"])
    assert message == "lib/other.ex is not conflicted: the conflicted files are lib/cart.ex"
  end

  # a mix project whose `total/1` the two sides change differently, the rebase of `side` stopped on it
  defp mix_stopped(dir, theirs_body) do
    repo = GitRepo.new(dir)
    Host.mix_project(repo, :shop)
    cart = fn body -> "defmodule Shop.Cart do\n  def total(cart), do: #{body}\nend\n" end
    mix = File.read!(Path.join(repo, "mix.exs"))
    GitRepo.commit(repo, %{"mix.exs" => mix, "lib/cart.ex" => cart.("cart")}, "base")
    GitRepo.branch(repo, "side")
    GitRepo.commit(repo, %{"lib/cart.ex" => cart.("cart + 1")}, "ours change")
    GitRepo.checkout(repo, "side")
    GitRepo.commit(repo, %{"lib/cart.ex" => cart.(theirs_body)}, "theirs change")
    assert {:error, _} = GitRepo.try_git(repo, ["rebase", "main"])
    repo
  end

  @tag timeout: 150_000
  test "a resolution that compiles red stops before continuing, with the failure", %{tmp_dir: dir} do
    repo = mix_stopped(dir, "nope(cart)")

    assert {:ok, %{staged: true, continued: false, compile: %{ok: false, failures: failures}}} =
             resolve(repo, "lib/cart.ex", ["1=theirs"])

    assert Enum.any?(failures, &(&1.message =~ "nope/1"))
    assert {:ok, %{op: "rebase"}} = Conflicts.read(repo)
  end

  @tag timeout: 150_000
  test "a resolution that compiles green continues", %{tmp_dir: dir} do
    repo = mix_stopped(dir, "cart + 2")

    assert {:ok, %{compile: %{ok: true}, done: true}} = resolve(repo, "lib/cart.ex", [], %{all: "theirs"})
  end

  test "a rebase whose next commit also conflicts answers that next stop's hunks", %{tmp_dir: dir} do
    repo = GitRepo.new(dir)
    GitRepo.commit(repo, %{"f.txt" => "a\nb\nc\n"}, "base")
    GitRepo.branch(repo, "side")
    GitRepo.commit(repo, %{"f.txt" => "main\nb\nc\n"}, "main change")
    GitRepo.checkout(repo, "side")
    GitRepo.commit(repo, %{"f.txt" => "one\nb\nc\n"}, "first")
    GitRepo.commit(repo, %{"f.txt" => "two\nb\nc\n"}, "second")
    assert {:error, _} = GitRepo.try_git(repo, ["rebase", "main"])

    assert {:ok, %{done: false, continued: true, conflicts: next}} = resolve(repo, "f.txt", ["1=ours"])

    assert %{
             op: "rebase",
             step: [2, 2],
             commit: %{subject: "second"},
             files: [%{path: "f.txt", hunks: [hunk]}]
           } = next

    assert {hunk.n, hunk.ours, hunk.base, hunk.theirs} == {1, ["main"], ["one"], ["two"]}

    assert {:ok, %{done: true}} = resolve(repo, "f.txt", ["1=theirs"])
    assert File.read!(Path.join(repo, "f.txt")) == "two\nb\nc\n"
  end

  test "an am and a revert stopped on a conflict continue with their own verb", %{tmp_dir: dir} do
    repo = stopped(dir)
    GitRepo.git!(repo, ["rebase", "--abort"])
    GitRepo.checkout(repo, "main")
    patches = GitRepo.git!(repo, ["format-patch", "-1", "side", "-o", Path.join(dir, "patches")])
    assert {:error, _} = GitRepo.try_git(repo, ["am", "--3way", Path.expand(patches, repo)])

    assert {:ok, %{open: [], done: true}} = resolve(repo, "lib/cart.ex", ["1=ours", "2=theirs"])
    assert GitRepo.git!(repo, ["status", "--porcelain"]) == ""
    assert GitRepo.git!(repo, ["log", "-1", "--format=%s"]) == "theirs change"

    first = GitRepo.git!(repo, ["rev-parse", "HEAD~1"])
    assert {:error, _} = GitRepo.try_git(repo, ["revert", "--no-edit", first])
    assert {:ok, %{open: [], done: true}} = resolve(repo, "lib/cart.ex", ["1=ours"])
    assert GitRepo.git!(repo, ["log", "-1", "--format=%s"]) =~ "Revert"
  end

  test "both and given text, and a merge continues", %{tmp_dir: dir} do
    repo = GitRepo.new(dir)
    GitRepo.commit(repo, %{"f.txt" => "a\nb\nc\nd\n"}, "base")
    GitRepo.branch(repo, "side")
    GitRepo.commit(repo, %{"f.txt" => "a1\nb\nc\nd1\n"}, "ours change")
    GitRepo.checkout(repo, "side")
    GitRepo.commit(repo, %{"f.txt" => "a2\nb\nc\nd2\n"}, "theirs change")
    GitRepo.checkout(repo, "main")
    assert {:error, _} = GitRepo.try_git(repo, ["merge", "side"])

    given = JSON.encode!(%{n: 2, take: "text", text: "d3\n"})

    assert {:ok, %{open: [], done: true}} = resolve(repo, "f.txt", ["1=both", given])
    assert File.read!(Path.join(repo, "f.txt")) == "a1\na2\nb\nc\nd3\n"
    assert GitRepo.git!(repo, ["status", "--porcelain"]) == ""
  end

  # a mix project where `main` and `side` each change `Shop.Cart` after `total/1`
  defp mix_grown(dir, ours, theirs) do
    repo = GitRepo.new(dir)
    Host.mix_project(repo, :shop)
    cart = fn rest -> "defmodule Shop.Cart do\n  def total(cart), do: cart\n#{rest}end\n" end
    mix = File.read!(Path.join(repo, "mix.exs"))
    GitRepo.commit(repo, %{"mix.exs" => mix, "lib/cart.ex" => cart.("")}, "base")
    GitRepo.branch(repo, "side")
    GitRepo.commit(repo, %{"lib/cart.ex" => cart.(ours)}, "ours change")
    GitRepo.checkout(repo, "side")
    GitRepo.commit(repo, %{"lib/cart.ex" => cart.(theirs)}, "theirs change")
    assert {:error, _} = GitRepo.try_git(repo, ["rebase", "main"])
    repo
  end

  @tag timeout: 150_000
  test "--all both on an Elixir file keeps each side's new function, compiles and continues", %{tmp_dir: dir} do
    repo = mix_grown(dir, "\n  @doc \"a\"\n  def a(c), do: c\n", "\n  @doc \"b\"\n  def b(c), do: c\n")

    assert {:ok, reply} = resolve(repo, "lib/cart.ex", [], %{all: "both"})

    assert %{merged_by: "function", ours: ["Shop.Cart.a/1"], theirs: ["Shop.Cart.b/1"]} = reply
    assert %{compile: %{ok: true}, continued: true, done: true} = reply

    assert File.read!(Path.join(repo, "lib/cart.ex")) == """
           defmodule Shop.Cart do
             def total(cart), do: cart

             @doc "a"
             def a(c), do: c

             @doc "b"
             def b(c), do: c
           end
           """
  end

  test "both on an Elixir file where both sides wrote one function is refused with its hunk",
       %{tmp_dir: dir} do
    repo = stopped(dir)
    before = File.read!(Path.join(repo, "lib/cart.ex"))

    assert {:error, message} = resolve(repo, "lib/cart.ex", ["1=both", "2=both"])
    assert message =~ "both sides changed Shop.Cart.total/1, Shop.Cart.same/1: resolve hunks 1, 2"
    assert File.read!(Path.join(repo, "lib/cart.ex")) == before
  end
end
