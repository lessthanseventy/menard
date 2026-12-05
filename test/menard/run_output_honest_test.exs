defmodule Menard.RunOutputHonestTest do
  use ExUnit.Case, async: true

  alias Menard.Run.Output

  test "scrub replaces invalid bytes anywhere in a reply, so the JSON encode of a red e2e run holds" do
    out = "FAIL  plan board\n      | bad \xFF byte\n"
    reply = Output.scrub(%{ok: false, failures: Output.e2e_failures(out), tail: Output.tail(out), n: 1})

    assert [%{screen: "bad � byte"}] = reply.failures
    assert reply.tail =~ "bad � byte"
    assert is_binary(JSON.encode!(reply))
  end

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

  test "log lines after a failure's stacktrace are not its message, and left/right keep every line" do
    out = """
      1) test match (MyTest)
         test/my_test.exs:133
         match (=) failed
         code:  assert [a] = x
         left:  [a]
         right: [
                  1,
                  2
                ]
         stacktrace:
           test/my_test.exs:133: (test)

    09:00:00.000 [error] GenServer #PID<0.1.0> terminating
    ** (EXIT) no process: the process is not alive
        (elixir 1.18) lib/gen_server.ex:1: GenServer.call/3

    Finished in 0.1 seconds
    1 test, 1 failure
    """

    assert [%{message: message, left: "[a]", right: right}] = Output.parse_test(out, 2).failures
    assert message == "match (=) failed"
    assert right == "[\n  1,\n  2\n]"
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

  test "a setup_all's message and location come only from its own block, not a log line after it" do
    out = """
      1) MyTest: failure on setup_all callback, all tests have been invalidated
         ** (RuntimeError) boom
         stacktrace:
           lib/my.ex:3: My.boom/0

    09:00:00.000 [error] GenServer #PID<0.1.0> terminating
    ** (EXIT) no process: the process is not alive
        other/late_test.exs:9: Late.call/0

    Finished in 0.1 seconds
    1 test, 0 failures, 1 invalid
    """

    assert [%{name: "setup_all", message: message} = failure] = Output.parse_test(out, 2).failures
    assert message =~ "boom"
    refute message =~ "EXIT"
    refute Map.has_key?(failure, :at)
  end

  test "a setup_all's assertion with no ** of its own does not take a later log's ** (EXIT)" do
    out = """
      1) MyTest: failure on setup_all callback, all tests have been invalidated
         Assertion with == failed
         code:  assert 1 == 2
         left:  1
         right: 2

    09:00:00.000 [error] GenServer #PID<0.1.0> terminating
    ** (EXIT) no process: the process is not alive

    Finished in 0.1 seconds
    1 test, 0 failures, 1 invalid
    """

    assert [%{name: "setup_all", message: message}] = Output.parse_test(out, 2).failures
    assert message == "setup_all failed, so none of the module's tests ran: Assertion with == failed"
  end

  test "a captured log shaped like a failure or a summary is neither" do
    out = """
    ..
      1) test real (MyTest)
         test/my_test.exs:4
         Assertion with == failed
         code:  assert 1 == 2
         left:  1
         right: 2
         stacktrace:
           test/my_test.exs:5: (test)
         The following output was logged:
         1) test nested (Other)
         2 tests, 9 failures

    Finished in 0.1 seconds
    2 tests, 1 failure
    """

    check = Output.parse_check(out, 2, [], ".")
    assert %{tests: 2, failed: 1, failures: [%{name: "real", at: "test/my_test.exs:4"}]} = check
    assert %{tests: 2, failed: 1, failures: [%{name: "real"}]} = Output.parse_test(out, 2)
  end

  @tag :tmp_dir
  test "a dependency's warning is its own even where the project has that path", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "deps/styler"))
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "lib/a.ex"), "defmodule A do\nend\n")

    out = """
    ==> styler
    Compiling 2 files (.ex)
        warning: dep thing
        │
        └─ lib/a.ex:1:1

    Generated styler app
    Compiling 1 file (.ex)
        warning: project thing
        │
        └─ lib/a.ex:1:1

    Generated shop app
    """

    assert [%{message: "project thing", at: "lib/a.ex:1"}] = Output.diagnostics(out, dir)
  end

  @tag :tmp_dir
  test "a warning printed after ExUnit's progress dots is still found", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "test/a_test.exs"), "x\n")

    out = """
    ............    warning: incompatible types given to A.f/1:

            A.f([])

        └─ test/a_test.exs:10:35: ATest."test x"/1

    ...........
    """

    assert [%{kind: "warning", at: "test/a_test.exs:10", message: "incompatible types" <> _}] =
             Output.diagnostics(out, dir)
  end

  test "a source lookup survives a path with a colon" do
    assert %{failures: [%{at: "weird:dir/a_test.exs:3"}]} =
             Output.with_sources(
               %{failures: [%{kind: "test", at: "weird:dir/a_test.exs:3"}]},
               "."
             )
  end
end
