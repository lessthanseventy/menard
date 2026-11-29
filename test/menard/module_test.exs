defmodule Menard.ModuleTest do
  # Whole modules inside a file — the multi-module shape the MCP tool components use.
  use ExUnit.Case, async: true

  alias Menard.Test.Host

  @src """
  defmodule A do
    def a, do: 1
  end

  defmodule B do
    def b, do: 2
  end
  """

  describe "split" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      Host.mix_project(dir, :shop)
      File.mkdir_p!(Path.join(dir, "lib/shop"))
      %{tools: Path.join(dir, "lib/shop/tools.ex")}
    end

    @tools """
    defmodule Shop.Tools.Add do
      def a, do: 1
    end

    # what B is for
    defmodule Shop.Tools.HTTPGet do
      def b, do: 2
    end
    """

    test "each module goes to the file its name names, as written, and the emptied file is removed", %{
      tmp_dir: dir,
      tools: file
    } do
      File.write!(file, @tools)

      assert {:ok, reply} = Menard.Move.split_modules(file)

      assert reply.moved == [
               "Shop.Tools.Add to lib/shop/tools/add.ex",
               "Shop.Tools.HTTPGet to lib/shop/tools/http_get.ex"
             ]

      assert reply.removed == ["lib/shop/tools.ex"]
      refute File.exists?(file)

      assert File.read!(Path.join(dir, "lib/shop/tools/add.ex")) ==
               "defmodule Shop.Tools.Add do\n  def a, do: 1\nend\n"

      assert File.read!(Path.join(dir, "lib/shop/tools/http_get.ex")) ==
               "# what B is for\ndefmodule Shop.Tools.HTTPGet do\n  def b, do: 2\nend\n"
    end

    test "the module the file is named for stays in it", %{tmp_dir: dir, tools: file} do
      File.write!(file, "defmodule Shop.Tools do\n  def all, do: []\nend\n\n" <> @tools)

      assert {:ok, reply} = Menard.Move.split_modules(file)
      assert reply.removed == []
      assert File.read!(file) == "defmodule Shop.Tools do\n  def all, do: []\nend\n"
      assert File.exists?(Path.join(dir, "lib/shop/tools/add.ex"))
    end

    test "a destination that exists is refused, and nothing is written", %{tmp_dir: dir, tools: file} do
      File.write!(file, @tools)
      File.mkdir_p!(Path.join(dir, "lib/shop/tools"))
      File.write!(Path.join(dir, "lib/shop/tools/http_get.ex"), "")

      assert {:error, why} = Menard.Move.split_modules(file)
      assert why =~ "lib/shop/tools/http_get.ex exists"
      assert File.read!(file) == @tools
      refute File.exists?(Path.join(dir, "lib/shop/tools/add.ex"))
    end

    test "a file whose modules are all where their names put them is refused", %{tools: file} do
      File.write!(file, "defmodule Shop.Tools do\nend\n")
      assert {:error, why} = Menard.Move.split_modules(file)
      assert why =~ "holds no module to move"
    end
  end

  test "add appends a module after the last one" do
    out = Menard.Module.add(@src, "defmodule C do\n  def c, do: 3\nend")

    assert out =~ "defmodule B do\n  def b, do: 2\nend\n\ndefmodule C do"
    assert String.ends_with?(out, "end\n")
  end

  test "a name the file already defines is refused" do
    assert {:error, message} = Menard.Module.add(@src, "defmodule B do\nend")
    assert message =~ "already defined"
  end

  test "anything that is not a whole module is refused" do
    assert {:error, message} = Menard.Module.add(@src, "def loose, do: 1")
    assert message =~ "whole `defmodule"
  end

  test "list names the modules in source order" do
    assert Menard.Module.list(@src) == ["A", "B"]
  end

  test "replace swaps one whole module in a file of several, and only its bytes" do
    src = """
    defmodule A do
      def a, do: 1
    end

    # about B
    defmodule B do
      def b, do: 2
    end

    defmodule C do
      def c, do: 3
    end
    """

    assert Menard.Module.replace(src, "B", "defmodule B do\n  def b, do: :two\nend") ==
             String.replace(src, "def b, do: 2", "def b, do: :two")
  end

  test "replace refuses code that is not that module" do
    src = "defmodule A do\nend\n\ndefmodule B do\nend\n"
    assert {:error, message} = Menard.Module.replace(src, "B", "defmodule Z do\nend")
    assert message =~ "B"
    assert {:error, _} = Menard.Module.replace(src, "Nope", "defmodule Nope do\nend")
  end

  @tag :tmp_dir
  test "add with an empty stdin is refused, not added as the module `eof`", %{tmp_dir: dir} do
    # IO.read's :eof went through to_string/1 as the CODE
    file = Path.join(dir, "a.ex")
    File.write!(file, "defmodule A do\nend\n")

    assert_raise Mix.Error, ~r/stdin was empty/, fn ->
      ExUnit.CaptureIO.capture_io("", fn -> Mix.Tasks.Menard.Module.run(["add", file, "-"]) end)
    end

    assert File.read!(file) == "defmodule A do\nend\n"
  end

  @tag :tmp_dir
  test "layout moves every private function above a public one below them, comments with them", %{
    tmp_dir: dir
  } do
    File.write!(Path.join(dir, "mix.exs"), "defmodule Host.MixProject do\n  use Mix.Project\nend\n")
    file = Path.join(dir, "t.ex")

    File.write!(file, """
    defmodule T do
      defp a, do: 1

      def b, do: a()

      # c's comment
      defp c, do: 3

      def d, do: c()

      defp e, do: 5
    end
    """)

    assert {:ok, _reply} = Menard.Verbs.Module.run(%{verb: "layout", file: file})

    assert File.read!(file) ==
             "defmodule T do\n  def b, do: a()\n\n  def d, do: c()\n\n  defp e, do: 5\n\n  defp a, do: 1\n\n  # c's comment\n  defp c, do: 3\nend\n"
  end
end
