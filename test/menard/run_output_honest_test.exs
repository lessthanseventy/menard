defmodule Menard.RunOutputHonestTest do
  use ExUnit.Case, async: true

  alias Menard.Run.Output

  test "a green exit with no counts in its output says it parsed nothing" do
    assert %{ok: true, tests: nil, parsed: false} = Output.parse_test("compiled\n", 0)
    assert %{ok: true, tests: nil, parsed: false} = Output.parse_check("compiled\n", 0, [], ".")
  end

  test "counts that were read leave `parsed` out" do
    out = "Finished in 0.1 seconds\nResult: 4 passed\n"
    refute Map.has_key?(Output.parse_test(out, 0), :parsed)
    refute Map.has_key?(Output.parse_check(out, 0, [], "."), :parsed)
  end

  test "a red exit with no `** (` line and no frame still says something failed" do
    out = "warning: something odd\n  no frame here\n"
    red = Output.parse_check(out, 1, [], ".")
    assert %{ok: false, failures: [%{kind: "error", message: message}]} = Output.explain_red(red, out)

    assert message =~ "something odd"
  end

  test "a failure in a custom-pattern test file keeps its location" do
    out = """
      1) test it (MyTest)
         test/spec/it_spec.exs:7
         Assertion with == failed
         code:  assert 1 == 2
         left:  1
         right: 2

    Finished in 0.1 seconds
    1 test, 1 failure
    """

    assert [%{at: "test/spec/it_spec.exs:7"}] = Output.parse_test(out, 2).failures
  end

  test "a setup_all's location is its test file, not the project frame it raised in" do
    out = """
      1) MyTest: failure on setup_all callback, all tests have been invalidated
         ** (RuntimeError) boom
         stacktrace:
           lib/my.ex:3: My.boom/0
           test/spec/it_spec.exs:5: MyTest.__ex_unit_setup_all_0/1

    Finished in 0.1 seconds
    1 test, 0 failures, 1 invalid
    """

    assert [%{name: "setup_all", at: "test/spec/it_spec.exs:5"}] = Output.parse_test(out, 2).failures
  end

  test "a source lookup survives a path with a colon" do
    assert %{failures: [%{at: "weird:dir/a_test.exs:3"}]} =
             Output.with_sources(
               %{failures: [%{kind: "test", at: "weird:dir/a_test.exs:3"}]},
               "."
             )
  end
end
