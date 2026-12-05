defmodule Menard.SlowestTest do
  use ExUnit.Case, async: true

  alias Menard.Test.Slowest

  defp finished(module, line, ms) do
    %ExUnit.Test{
      module: module,
      name: :test,
      time: ms * 1000,
      tags: %{file: Path.expand("test/a_test.exs"), line: line}
    }
  end

  test "the slowest modules by their tests' summed time, then the slowest tests, each cut to the top" do
    tests = [finished(A, 3, 1_500), finished(B, 7, 2_000), finished(A, 9, 1_000), finished(C, 11, 100)]

    assert Slowest.report(tests, 2) ==
             """

             Slowest modules, by the sum of their tests' own time:
                 2.5s     2 tests  A
                 2.0s     1 tests  B

             Slowest tests:
                 2.0s  test/a_test.exs:7
                 1.5s  test/a_test.exs:3\
             """
  end
end
