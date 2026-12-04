defmodule Menard.GitDiffTest do
  use ExUnit.Case, async: true

  alias Menard.Test.GitRepo
  alias Menard.Verbs

  @before """
  defmodule Shop.Cart do
    def total(cart), do: sum(cart)
    def gone(cart), do: cart
    def same(cart), do: cart
  end
  """

  @after_ """
  defmodule Shop.Cart do
    def total(cart), do: sum(cart) + 1
    def fresh(cart), do: cart
    def same(cart), do: cart
  end
  """

  defp diff(repo, a, b), do: Verbs.Git.run(%{verb: "diff", a: a, b: b, dir: repo})

  # git pairs a rename only when most of the file is unchanged
  defp padding, do: String.duplicate("# a line the rename leaves alone\n", 20)

  defp two_commits(dir, first, second) do
    repo = GitRepo.new(dir)
    a = GitRepo.commit(repo, first, "one")
    b = GitRepo.commit(repo, second, "two")
    {repo, a, b}
  end

  @tag :tmp_dir
  test "an Elixir file answers the defs added, removed and changed, and no other", %{tmp_dir: dir} do
    {repo, a, b} = two_commits(dir, %{"lib/cart.ex" => @before}, %{"lib/cart.ex" => @after_})

    assert {:ok, %{files: [file]}} = diff(repo, a, b)

    assert file == %{
             path: "lib/cart.ex",
             status: "modified",
             functions: %{
               added: ["Shop.Cart.fresh/1"],
               removed: ["Shop.Cart.gone/1"],
               changed: ["Shop.Cart.total/1"]
             }
           }
  end

  @tag :tmp_dir
  test "a Zig file names the fn that changed", %{tmp_dir: dir} do
    first =
      "const std = @import(\"std\");\n\npub fn add(a: i32, b: i32) i32 {\n    return a + b;\n}\n\nfn keep() void {}\n"

    second = String.replace(first, "a + b", "b + a")
    {repo, a, b} = two_commits(dir, %{"src/m.zig" => first}, %{"src/m.zig" => second})

    assert {:ok,
            %{files: [%{path: "src/m.zig", functions: %{changed: ["pub fn add"], added: [], removed: []}}]}} =
             diff(repo, a, b)
  end

  @tag :tmp_dir
  test "a README answers its hunks with their line counts", %{tmp_dir: dir} do
    {repo, a, b} =
      two_commits(dir, %{"README.md" => "one\ntwo\nthree\n"}, %{"README.md" => "one\n2\n2b\nthree\n"})

    assert {:ok, %{files: [%{path: "README.md", hunks: [%{start: 2, removed: 1, added: 2}]} = file]}} =
             diff(repo, a, b)

    refute is_map_key(file, :functions)
  end

  @tag :tmp_dir
  test "a file that does not parse answers unparsed with its hunks", %{tmp_dir: dir} do
    {repo, a, b} =
      two_commits(dir, %{"lib/x.ex" => "defmodule X do\n  def f, do: 1\nend\n"}, %{
        "lib/x.ex" => "defmodule X do\n  def f( do: 2\n"
      })

    assert {:ok, %{files: [%{path: "lib/x.ex", unparsed: true, hunks: [_ | _]} = file]}} = diff(repo, a, b)
    refute is_map_key(file, :functions)
  end

  @tag :tmp_dir
  test "a new file adds every function and a deleted file removes them", %{tmp_dir: dir} do
    {repo, a, b} =
      two_commits(dir, %{"lib/old.ex" => "defmodule Old do\n  def f, do: 1\nend\n"}, %{
        "lib/old.ex" => nil,
        "lib/new.ex" => "defmodule New do\n  def g, do: 1\nend\n"
      })

    assert {:ok, %{files: files}} = diff(repo, a, b)

    assert files == [
             %{
               path: "lib/new.ex",
               status: "added",
               functions: %{added: ["New.g/0"], removed: [], changed: []}
             },
             %{
               path: "lib/old.ex",
               status: "deleted",
               functions: %{added: [], removed: ["Old.f/0"], changed: []}
             }
           ]
  end

  @tag :tmp_dir
  test "a rename shows as the rename, with the functions that changed in it", %{tmp_dir: dir} do
    {repo, a, b} =
      two_commits(dir, %{"lib/a.ex" => @before <> padding()}, %{
        "lib/a.ex" => nil,
        "lib/b.ex" => (@before <> padding()) |> String.replace("sum(cart)", "sum(cart) + 1")
      })

    assert {:ok, %{files: [file]}} = diff(repo, a, b)

    assert %{
             path: "lib/b.ex",
             from: "lib/a.ex",
             status: "renamed",
             functions: %{changed: ["Shop.Cart.total/1"]}
           } = file
  end

  @tag :tmp_dir
  test "an unknown rev is an error, and a rev that looks like a flag is refused", %{tmp_dir: dir} do
    {repo, a, _b} = two_commits(dir, %{"a" => "1\n"}, %{"a" => "2\n"})

    assert {:error, why} = diff(repo, a, "nosuchrev")
    assert why =~ "nosuchrev"
    assert {:error, why} = diff(repo, "--output=/tmp/x", a)
    assert why =~ "rev"
  end

  @tag :tmp_dir
  test "the text lists a file's functions, one a line", %{tmp_dir: dir} do
    {repo, a, b} = two_commits(dir, %{"lib/cart.ex" => @before}, %{"lib/cart.ex" => @after_})
    {:ok, reply} = diff(repo, a, b)

    assert Verbs.Git.text(reply, %{}) ==
             "lib/cart.ex\n  + Shop.Cart.fresh/1\n  - Shop.Cart.gone/1\n  ~ Shop.Cart.total/1"
  end
end
