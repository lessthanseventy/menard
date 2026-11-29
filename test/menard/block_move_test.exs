defmodule Menard.BlockMoveTest do
  # `block move`: tests out of one test module into another, what `clause move` is for functions.
  # Splitting hooks_test.exs took a Python script: nothing moved a test.
  use ExUnit.Case, async: true

  alias Menard.Test.Host

  @src """
  defmodule Shop.CartTest do
    use ExUnit.Case, async: true

    alias Shop.Cart

    @price 3

    setup do
      {:ok, cart: []}
    end

    test "stays", %{cart: cart} do
      assert shared(cart) == []
    end

    # a comment that explains the test
    @tag :tmp_dir
    test "goes", %{cart: cart} do
      assert Cart.total(only_here(cart)) == @price
    end

    describe "group" do
      test "inner" do
        assert shared(1)
      end
    end

    defp only_here(x), do: x
    defp shared(x), do: x
  end
  """

  @grouped """
  defmodule Shop.CartTest do
    use ExUnit.Case, async: true

    describe "group" do
      setup do
        {:ok, cart: []}
      end

      test "stays", %{cart: cart} do
        assert cart == []
      end

      @tag :tmp_dir
      test "goes", %{cart: cart} do
        assert only_here(cart) == []
      end

      test "goes too", %{cart: cart} do
        assert cart == []
      end
    end

    defp only_here(x), do: x
  end
  """

  defp project(dir) do
    Host.mix_project(dir, :shop)
    File.mkdir_p!(Path.join(dir, "test/shop"))
    file = Path.join(dir, "test/shop/cart_test.exs")
    File.write!(file, @src)
    file
  end

  @tag :tmp_dir
  test "a test moves to a new file with its tags, comment, helper, attribute, alias and setup", %{
    tmp_dir: dir
  } do
    file = project(dir)
    dest = Path.join(dir, "test/shop/cart_total_test.exs")

    assert {:ok, reply} = Menard.Move.blocks(file, dest, ["goes"])
    assert reply.moved == [~s(test "goes")]
    assert reply.carried == ["only_here/1"]
    assert reply.created == "Shop.CartTotalTest"

    moved = File.read!(dest)
    assert moved =~ "defmodule Shop.CartTotalTest do\n  use ExUnit.Case, async: true\n"
    assert moved =~ "alias Shop.Cart"
    assert moved =~ "@price 3"
    assert moved =~ "setup do\n    {:ok, cart: []}\n  end"
    assert moved =~ "  # a comment that explains the test\n  @tag :tmp_dir\n  test \"goes\""
    assert moved =~ "defp only_here(x), do: x"
    refute moved =~ "shared"

    left = File.read!(file)
    refute left =~ "goes"
    refute left =~ "only_here"
    refute left =~ "@tag :tmp_dir"
    # nothing left reads them: an unused alias or attribute warns, and the build fails
    refute left =~ "@price"
    refute left =~ "alias Shop.Cart"
    assert left =~ "setup do"
    assert left =~ ~s(test "stays")
  end

  @tag :tmp_dir
  test "a helper a staying test calls too is refused, naming it, and nothing is written", %{tmp_dir: dir} do
    file = project(dir)
    dest = Path.join(dir, "test/shop/other_test.exs")

    assert {:error, why} = Menard.Move.blocks(file, dest, ["group"])
    assert why =~ "shared/1"
    assert why =~ "test/support"
    assert File.read!(file) == @src
    refute File.exists?(dest)
  end

  @tag :tmp_dir
  test "a describe moves into an existing test module, after its last test", %{tmp_dir: dir} do
    file = project(dir)
    dest = Path.join(dir, "test/shop/other_test.exs")

    File.write!(dest, """
    defmodule Shop.OtherTest do
      use ExUnit.Case

      test "there" do
        assert true
      end
    end
    """)

    File.write!(file, String.replace(@src, "assert shared(1)", "assert 1"))
    assert {:ok, reply} = Menard.Move.blocks(file, dest, ["group"])
    assert reply.created == nil

    assert File.read!(dest) =~
             ~s(test "there" do\n    assert true\n  end\n\n  describe "group" do\n    test "inner" do)

    refute File.read!(file) =~ "group"
  end

  defp grouped(dir) do
    file = project(dir)
    File.write!(file, @grouped)
    file
  end

  @tag :tmp_dir
  test "tests of a describe move into a describe of that label, with its setup, and the rest stay", %{
    tmp_dir: dir
  } do
    file = grouped(dir)
    dest = Path.join(dir, "test/shop/cart_total_test.exs")

    assert {:ok, reply} = Menard.Move.blocks(file, dest, ["goes", "goes too"], in: "group")
    assert reply.moved == [~s(test "goes"), ~s(test "goes too")]
    assert reply.carried == ["only_here/1"]

    assert File.read!(dest) == """
           defmodule Shop.CartTotalTest do
             use ExUnit.Case, async: true

             describe "group" do
               setup do
                 {:ok, cart: []}
               end

               @tag :tmp_dir
               test "goes", %{cart: cart} do
                 assert only_here(cart) == []
               end

               test "goes too", %{cart: cart} do
                 assert cart == []
               end
             end

             defp only_here(x), do: x
           end
           """

    assert File.read!(file) == """
           defmodule Shop.CartTest do
             use ExUnit.Case, async: true

             describe "group" do
               setup do
                 {:ok, cart: []}
               end

               test "stays", %{cart: cart} do
                 assert cart == []
               end
             end
           end
           """
  end

  @tag :tmp_dir
  test "every test of a describe named is the describe's move", %{tmp_dir: dir} do
    file = grouped(dir)
    dest = Path.join(dir, "test/shop/cart_total_test.exs")

    assert {:ok, reply} = Menard.Move.blocks(file, dest, ["stays", "goes", "goes too"], in: "group")
    assert reply.moved == [~s(describe "group")]
    refute File.read!(file) =~ "describe"
  end

  @tag :tmp_dir
  test "a test the describe does not hold, or a describe the module does not, is refused with what is there",
       %{
         tmp_dir: dir
       } do
    file = grouped(dir)
    dest = Path.join(dir, "test/x_test.exs")

    assert {:error, why} = Menard.Move.blocks(file, dest, ["nope"], in: "group")
    assert why =~ ~s(no test "nope" in describe "group")
    assert why =~ ~s("stays", "goes", "goes too")

    assert {:error, why} = Menard.Move.blocks(file, dest, ["goes"], in: "other")
    assert why =~ ~s(no describe "other")
    assert why =~ ~s("group")
    assert File.read!(file) == @grouped
  end

  @tag :tmp_dir
  test "a destination that has a describe of that label already is refused", %{tmp_dir: dir} do
    file = grouped(dir)
    dest = Path.join(dir, "test/shop/other_test.exs")

    File.write!(
      dest,
      "defmodule Shop.OtherTest do\n  use ExUnit.Case\n\n  describe \"group\" do\n  end\nend\n"
    )

    assert {:error, why} = Menard.Move.blocks(file, dest, ["goes"], in: "group")
    assert why =~ ~s(already has a describe "group")
    assert File.read!(file) == @grouped
  end

  @tag :tmp_dir
  test "a test inside a describe, named without it, is refused saying which describe holds it", %{
    tmp_dir: dir
  } do
    file = grouped(dir)
    assert {:error, why} = Menard.Move.blocks(file, Path.join(dir, "test/x_test.exs"), ["goes"])
    assert why =~ ~s("goes" is inside describe "group": name it with in)
  end

  @tag :tmp_dir
  test "a created file whose path names a module the project has already is refused, naming the file", %{
    tmp_dir: dir
  } do
    file = project(dir)
    File.mkdir_p!(Path.join(dir, "test/shop/cart"))
    File.write!(Path.join(dir, "test/shop/taken_test.exs"), "defmodule Shop.Cart.TotalTest do\nend\n")
    dest = Path.join(dir, "test/shop/cart/total_test.exs")

    assert {:error, why} = Menard.Move.blocks(file, dest, ["goes"])
    assert why =~ "would be module Shop.Cart.TotalTest, which test/shop/taken_test.exs defines already"
    assert File.read!(file) == @src
    refute File.exists?(dest)
  end

  @tag :tmp_dir
  test "a test whose label is strings joined with <> moves by the name they make", %{tmp_dir: dir} do
    file = project(dir)
    File.write!(file, String.replace(@grouped, ~s(test "goes too"), ~s(test "goes " <> "too")))
    dest = Path.join(dir, "test/shop/cart_total_test.exs")

    assert {:ok, reply} = Menard.Move.blocks(file, dest, ["goes too"], in: "group")
    assert reply.moved == [~s(test "goes too")]
    assert File.read!(dest) =~ ~s(test "goes " <> "too")
  end

  @tag :tmp_dir
  test "a call the source's own use answers is not unresolved in a file created with that use", %{
    tmp_dir: dir
  } do
    Host.mix_project(dir, :shop)
    File.mkdir_p!(Path.join(dir, "test/shop"))
    file = Path.join(dir, "test/shop/cased_test.exs")

    File.write!(file, """
    defmodule Shop.CasedTest do
      use Shop.Case

      test "stays" do
        assert true
      end

      test "goes" do
        assert from_the_case() == 1
      end
    end
    """)

    assert {:ok, reply} = Menard.Move.blocks(file, Path.join(dir, "test/shop/cased_goes_test.exs"), ["goes"])
    assert reply.unresolved == []
  end

  @tag :tmp_dir
  test "a label that is no test of the module is refused with the ones there are", %{tmp_dir: dir} do
    file = project(dir)
    assert {:error, why} = Menard.Move.blocks(file, Path.join(dir, "test/x_test.exs"), ["nope"])
    assert why =~ ~s(no test or describe "nope")
    assert why =~ ~s("stays")
  end

  @tag :tmp_dir
  test "a created file gets the source's @moduletag lines, and the one import a moved test calls through", %{
    tmp_dir: dir
  } do
    # files created with no `@moduletag :tmp_dir` (every test would fail on its context), without
    # `import Menard.Test.Checkout` (its one bare import, listed as unresolved beside
    # `use ExUnit.Case`), and `binary-size(2)` in a bitstring read as size/1
    Host.mix_project(dir, :shop)
    File.mkdir_p!(Path.join(dir, "test/shop"))
    file = Path.join(dir, "test/shop/pack_test.exs")

    File.write!(file, """
    defmodule Shop.PackTest do
      use ExUnit.Case, async: true

      import Shop.Packing

      @moduletag :tmp_dir
      @moduletag timeout: 5_000

      test "stays", %{tmp_dir: dir} do
        assert is_binary(dir)
      end

      test "goes", %{tmp_dir: dir} do
        <<head::binary-size(2), _::binary>> = packed(dir)
        assert head == "ab"
      end
    end
    """)

    dest = Path.join(dir, "test/shop/pack_goes_test.exs")

    assert {:ok, reply} = Menard.Move.blocks(file, dest, ["goes"])
    assert reply.directives == ["import Shop.Packing"]
    assert reply.unresolved == []

    moved = File.read!(dest)
    assert moved =~ "use ExUnit.Case, async: true\n"
    assert moved =~ "@moduletag :tmp_dir\n  @moduletag timeout: 5_000\n"
    assert moved =~ "import Shop.Packing"
    # the staying test runs under them still
    assert File.read!(file) =~ "@moduletag :tmp_dir\n  @moduletag timeout: 5_000\n"
  end
end
