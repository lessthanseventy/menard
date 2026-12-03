defmodule ZigOutlineTest do
  use ExUnit.Case, async: true

  alias Menard.Verbs.Clause
  alias Menard.Verbs.Outline
  alias Menard.ZigOutline

  @fixture Path.expand("../fixtures/sample.zig", __DIR__)

  test "outline lists a Zig file's top-level declarations with their lines" do
    assert {:ok, %{decls: decls} = reply} = Outline.run(%{file: @fixture})

    assert Enum.map(decls, &{ZigOutline.label(&1), &1.kind, &1.lines}) == [
             {"const std", :const, [1, 1]},
             {"pub struct Point", :struct, [3, 11]},
             {"pub enum Mode", :enum, [13, 13]},
             {"const limit", :const, [15, 15]},
             {"pub fn double", :fn, [18, 23]},
             {"fn helper", :fn, [25, 25]},
             {"test \"double\"", :test, [27, 29]},
             {"test \"helper does nothing\"", :test, [31, 33]}
           ]

    assert Outline.text(reply, %{}) =~ "  pub fn double  L18-23"
  end

  test "clause get prints one declaration, a test by its name, with its doc comment" do
    assert {:ok, %{code: code, lines: [18, 23]}} =
             Clause.run(%{verb: "get", file: @fixture, name_arity: "double"})

    assert code =~ "/// Doubles it.\npub fn double("
    assert String.ends_with?(code, "return n * 2;\n}")

    assert {:ok, %{lines: [31, 33]}} =
             Clause.run(%{
               verb: "get",
               file: @fixture,
               name_arity: ~s(test "helper does nothing")
             })

    assert {:ok, %{lines: [27, 29]}} =
             Clause.run(%{verb: "get", file: @fixture, name_arity: "test double"})
  end

  test "a bare name that only a test has reads the test; a missing one lists what exists" do
    assert {:ok, %{lines: [31, 33]}} =
             Clause.run(%{verb: "get", file: @fixture, name_arity: "helper does nothing"})

    assert {:error, why} = Clause.run(%{verb: "get", file: @fixture, name_arity: "nope"})
    assert why =~ "pub fn double"
  end

  test "FILE.zig:LINE reads the declaration around the line" do
    assert {:ok, %{lines: [18, 23]}} = Clause.run(%{verb: "get", file: @fixture <> ":22"})
  end
end
