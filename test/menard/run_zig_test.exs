defmodule Menard.RunZigTest do
  # A repo with a build.zig and no mix.exs runs through `zig build`, and what zig printed is read
  # as mix's is: the counts, each failure's file, line and message, and no command dump.
  use ExUnit.Case, async: true

  alias Menard.Run.Zig

  @moduletag tier: :zig_runner

  # one `zig init` with its build runner compiled, copied into each test: a fresh project's first
  # build compiles build.zig (~3 s of CPU). No test step has run in it, so no test's run is cached.
  setup_all do
    if System.find_executable("zig") do
      dir = Path.join(System.tmp_dir!(), "menard-zigt-#{System.pid()}-#{System.unique_integer([:positive])}")
      template = Path.join(dir, "native")
      File.mkdir_p!(template)
      on_exit(fn -> File.rm_rf!(dir) end)
      {_, 0} = System.cmd("zig", ["init"], cd: template, stderr_to_stdout: true)
      {_, 0} = System.cmd("zig", ["build", "--help"], cd: template, stderr_to_stdout: true)
      %{zig_template: template}
    else
      :ok
    end
  end

  @failed """
  test
  +- run test 1 pass, 2 fail (3 total)
  error: 'root.test.sum is wrong' failed:
         expected 5, found 4
         /opt/zig/lib/std/testing.zig:93:17: 0x1254aa4 in expectEqualInner__func_962 (std.zig)
                         return error.TestExpectedEqual;
                         ^
         /opt/zig/lib/std/testing.zig:57:5: 0x1254b2b in expectEqual (root.zig)
             return expectEqualInner(T, expected, actual);
             ^
         /work/app/src/root.zig:21:5: 0x1254b72 in test.sum is wrong (root.zig)
             try std.testing.expectEqual(@as(i32, 5), add(2, 2));
             ^
  error: 'root.test.boom' failed:
         /work/app/src/root.zig:25:5: 0x1254a5c in test.boom (root.zig)
             return error.Boom;
             ^
  failed command: ./.zig-cache/o/db6b21cbfef0845330cdb384881bdfad/test --cache-dir=./.zig-cache --seed=0xdca2099d --listen=-

  Build Summary: 3/5 steps succeeded (1 failed); 3/5 tests passed (2 failed)
  test transitive failure
  +- run test 1 pass, 2 fail (3 total)
  |  +- compile test debug native success 654ms MaxRSS:143M
  +- run test 2 pass (2 total) 10ms MaxRSS:4M
     +- compile test debug native success 668ms MaxRSS:143M
  """

  @broken """
  test
  +- run test
     +- compile test debug native 1 errors
  src/root.zig:30:12: error: use of undeclared identifier 'y'
      return y;
             ^
  error: 1 compilation errors
  failed command: /opt/zig/zig test -Mroot=src/root.zig --cache-dir .zig-cache --global-cache-dir /home/me/.cache/zig --build-root . --name test --listen=-

  test
  +- run test
     +- compile test debug native 1 errors
  src/root.zig:30:12: error: use of undeclared identifier 'y'
      return y;
             ^
  error: 1 compilation errors
  failed command: /opt/zig/zig test -Odebug --dep app -Mroot=src/main.zig -Mapp=src/root.zig --cache-dir .zig-cache --listen=-

  Build Summary: 0/5 steps succeeded (2 failed)
  test transitive failure
  +- run test transitive failure
  |  +- compile test debug native 1 errors
  +- run test transitive failure
     +- compile test debug native 1 errors
  """

  test "failed tests: the counts, and each test's name, place and message" do
    assert %{ok: false, tests: 5, failed: 2, failures: [sum, boom]} = Zig.parse(@failed, 1, "/work/app")

    assert sum == %{
             kind: "test",
             name: "root.test.sum is wrong",
             at: "src/root.zig:21",
             message: "expected 5, found 4",
             code: "try std.testing.expectEqual(@as(i32, 5), add(2, 2));"
           }

    assert boom == %{
             kind: "test",
             name: "root.test.boom",
             at: "src/root.zig:25",
             message: "return error.Boom;"
           }
  end

  test "a test that failed without output is a failure with its name and its declaration's line" do
    dir =
      Path.join(System.tmp_dir!(), "menard-zig-silent-#{System.pid()}-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(dir, "src"))
    on_exit(fn -> File.rm_rf!(dir) end)

    File.write!(
      Path.join(dir, "src/draw.zig"),
      "const std = @import(\"std\");\n\ntest \"no output\" {\n    return error.Nope;\n}\n"
    )

    out = """
    test
    +- run test 227 pass, 1 fail (228 total)
    error: 'draw.test.no output' failed without output
    Build Summary: 3/5 steps succeeded (1 failed); 227/228 tests passed (1 failed)
    """

    assert %{ok: false, tests: 228, failed: 1, failures: [failure]} = Zig.parse(out, 1, dir)

    assert failure == %{
             kind: "test",
             name: "draw.test.no output",
             at: "src/draw.zig:3",
             message: "failed without output"
           }
  end

  test "a test that crashed is a failure of its own, and counted in failed" do
    out = """
    test
    +- run test 337 pass, 4 fail, 6 crash (347 total)
    error: 'draw.test.overflow' terminated with signal ABRT with stderr:
    thread 4242 panic: integer overflow
    /opt/zig/lib/std/debug.zig:409:14: 0x1034a5d in panicExtra (std.zig)
        @trap();
        ^
    /work/app/src/draw.zig:1790:25: 0x10a5f7b in test.overflow (draw.zig)
        x += 1;
            ^
    error: 'draw.test.bare' terminated with signal SEGV
    error: 'root.test.sum is wrong' failed:
           expected 5, found 4
           /work/app/src/root.zig:21:5: 0x1254b72 in test.sum is wrong (root.zig)
               try std.testing.expectEqual(@as(i32, 5), add(2, 2));
               ^
    failed command: ./.zig-cache/o/abc/test --listen=-

    Build Summary: 3/5 steps succeeded (1 failed); 337/347 tests passed (4 failed, 6 crashed)
    """

    assert %{ok: false, tests: 347, failed: 10, failures: [_sum, overflow, bare]} =
             Zig.parse(out, 1, "/work/app")

    assert overflow == %{
             kind: "crash",
             name: "draw.test.overflow",
             at: "src/draw.zig:1790",
             message: "signal ABRT: integer overflow"
           }

    assert bare == %{kind: "crash", name: "draw.test.bare", message: "signal SEGV"}
  end

  test "a crash's stderr indented as a failed test's is still read for its panic and place" do
    out = """
    error: 'draw.test.overflow' terminated with signal ABRT with stderr:
           thread 4242 panic: integer overflow
           /work/app/src/draw.zig:1790:25: 0x10a5f7b in test.overflow (draw.zig)
               x += 1;
    Build Summary: 3/5 steps succeeded (1 failed); 9/10 tests passed (1 crashed)
    """

    assert %{failed: 1, failures: [crash]} = Zig.parse(out, 1, "/work/app")
    assert crash.at == "src/draw.zig:1790"
    assert crash.message == "signal ABRT: integer overflow"
  end

  test "a compile error is said once, with its place, and no command line" do
    reply = Zig.parse(@broken, 1, "/work/app")

    assert reply.failures == [
             %{kind: "compile", at: "src/root.zig:30", message: "use of undeclared identifier 'y'"}
           ]

    refute inspect(reply) =~ "failed command"
  end

  test "green: the counts; cached, the steps and that nothing ran" do
    ran =
      "Build Summary: 5/5 steps succeeded; 3/3 tests passed\ntest success\n+- run test 1 pass (1 total) 6ms\n"

    assert %{ok: true, tests: 3, failed: 0, failures: []} = Zig.parse(ran, 0, "/work/app")

    cached = "Build Summary: 5/5 steps succeeded\ntest success\n+- run test cached\n"
    assert %{ok: true, failures: [], tail: tail} = reply = Zig.parse(cached, 0, "/work/app")
    assert tail =~ "5/5 steps succeeded"
    assert tail =~ "no tests ran"
    # a golden file read at run time is no input zig knows: a changed one keeps the cached pass
    assert tail =~ "stale"
    refute Map.has_key?(reply, :tests)
  end

  test "green with some test steps cached: the reply counts them beside the tests that ran" do
    out =
      "Build Summary: 7/7 steps succeeded; 4/4 tests passed\ntest success\n" <>
        "+- run test 4 pass (4 total) 6ms\n+- run test cached\n+- run test cached\n"

    assert %{ok: true, tests: 4, cached: 2} = Zig.parse(out, 0, "/work/app")

    ran =
      "Build Summary: 5/5 steps succeeded; 3/3 tests passed\ntest success\n+- run test 3 pass (3 total) 6ms\n"

    refute Map.has_key?(Zig.parse(ran, 0, "/work/app"), :cached)
  end

  test "a failure nothing parsed keeps its last lines, without the command" do
    out = "error: no such step: test\nfailed command: /opt/zig/zig build --lots --of --flags\n"

    assert %{ok: false, failures: [%{kind: "build", message: "no such step: test"}]} =
             Zig.parse(out, 1, "/work/app")
  end

  test "zig test's report: the counts, and a failed test's name, place and message" do
    out = """
    1/2 a.test.a ok...OK
    2/2 a.test.a bad...expected 5, found 4
    FAIL (TestExpectedEqual)
    /usr/lib/zig/std/testing.zig:57:5: 0x1254af4 in expectEqual (a.zig)
        return expectEqualInner(T, expected, actual);
        ^
    /work/app/src/a.zig:3:16: 0x1254b3b in test.a bad (a.zig)
    test "a bad" { try std.testing.expectEqual(@as(i32, 5), 4); }
                   ^
    1 passed; 0 skipped; 1 failed.
    error: the following test command failed with exit code 1:
    .zig-cache/o/46c/test --seed=0xab4b7621
    """

    assert %{ok: false, tests: 2, failed: 1, failures: [failure]} =
             Zig.parse_test(out, 1, "/work/app", "src/a.zig")

    assert %{kind: "test", name: "a.test.a bad", at: "src/a.zig:3", message: "expected 5, found 4"} = failure
  end

  test "a file that imports a build module says it can't run alone" do
    out = "src/a.zig:1:19: error: no module named 'app' available within module a\n"

    assert %{ok: false, failures: [%{message: message}]} = Zig.parse_test(out, 1, "/w", "src/a.zig")
    assert message =~ "needs the build's modules"
    refute message =~ "test-filter"
  end

  test "where the build takes a test filter, that file is told of it" do
    out = "src/a.zig:1:19: error: no module named 'app' available within module a\n"

    assert %{failures: [%{message: message}]} = Zig.parse_test(out, 1, "/w", "src/a.zig", true)
    assert message =~ "`run test --test-filter NAME`"
  end

  describe "in a zig project" do
    @describetag skip: !System.find_executable("zig") && "needs zig"
    # zig's first run on a cold global cache, as CI's always is, takes two minutes
    @describetag timeout: 600_000

    setup %{zig_template: template} do
      # outside this repo, whose own mise `test` task a directory under it would answer with
      dir = Path.join(System.tmp_dir!(), "menard-zig-#{System.pid()}-#{System.unique_integer([:positive])}")
      zig = Path.join(dir, "native")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      {_, 0} = System.cmd("cp", ["-a", template, zig])
      %{dir: dir, zig: zig}
    end

    @needs_module ~s|test "needs" {\n    _ = @import("native").bufferedPrint;\n}\n|

    test "run test answers its failed test", %{zig: zig} do
      root = Path.join(zig, "src/root.zig")
      File.write!(root, File.read!(root) <> "\ntest \"menard fails\" {\n    return error.Nope;\n}\n")

      assert %{ok: false, failures: [failure], ran: "zig build test"} = Menard.Run.result(zig, "test", [])
      assert failure.name =~ "menard fails"
      assert failure.at =~ ~r/^src\/root\.zig:\d+$/
      assert failure.message == "return error.Nope;"
    end

    test "run test FILE runs that file's tests alone", %{zig: zig} do
      File.write!(Path.join(zig, "src/a.zig"), ~s|test "a one" {}\ntest "a two" {}\n|)
      File.write!(Path.join(zig, "src/b.zig"), ~s|test "b fails" {\n    return error.Nope;\n}\n|)

      assert %{ok: true, tests: 2, failed: 0, ran: "zig test src/a.zig"} =
               Menard.Run.result(zig, "test", ["src/a.zig"])

      assert %{ok: false, tests: 1, failed: 1, failures: [%{name: "b.test.b fails", at: "src/b.zig:2"}]} =
               Menard.Run.result(zig, "test", ["src/b.zig:1"])
    end

    test "run test --flaky FILE repeats the file's tests and names one that fails", %{zig: zig} do
      File.write!(Path.join(zig, "src/a.zig"), ~s|test "a one" {}\ntest "a two" {}\n|)
      File.write!(Path.join(zig, "src/b.zig"), ~s|test "b fails" {\n    return error.Nope;\n}\n|)

      assert %{ok: true, runs: 2, results: [%{runs: 2, passes: 2}], failures: []} =
               Menard.Run.result(zig, "test", ["--flaky", "--runs", "2", "src/a.zig"])

      assert %{
               ok: false,
               failures: [%{kind: "flaky", name: "b.test.b fails", at: "src/b.zig:2", message: message}]
             } =
               Menard.Run.result(zig, "test", ["--flaky", "--runs", "2", "src/b.zig"])

      assert message =~ "failed 2 of 2 runs"
    end

    test "run test FILE does not count the build's unfiltered tests as the file's own", %{zig: zig} do
      drop_comma_filters(zig)

      main = Path.join(zig, "src/main.zig")

      File.write!(
        main,
        File.read!(main) <>
          ~s|\ntest {\n    _ = @import("reach.zig");\n}\ntest {\n    _ = @import("reach2.zig");\n}\n|
      )

      File.write!(
        Path.join(zig, "src/reach.zig"),
        ~s|const n = @import("native");\ntest "menard one" {\n    _ = n;\n}\ntest "menard a, b" {}\n|
      )

      File.write!(
        Path.join(zig, "src/reach2.zig"),
        ~s|const n = @import("native");\ntest "menard two" {\n    _ = n;\n}\n|
      )

      # another file first, sources unchanged after: a baseline shared between files would be a
      # cached pass with no count here, and reach.zig's unfiltered tests would hide its lost name
      assert %{ok: true} = Menard.Run.result(zig, "test", ["src/reach2.zig"])

      assert %{ok: false, failures: [%{kind: "build", message: message}]} =
               Menard.Run.result(zig, "test", ["src/reach.zig"])

      assert message =~ "src/reach.zig names 2 tests and the build's filter ran 1"
    end

    test "run test FILE says so when the build ran fewer tests than the file names, a name with a comma lost",
         %{zig: zig} do
      drop_comma_filters(zig)

      main = Path.join(zig, "src/main.zig")
      File.write!(main, File.read!(main) <> ~s|\ntest {\n    _ = @import("reach.zig");\n}\n|)

      File.write!(
        Path.join(zig, "src/reach.zig"),
        ~s|const n = @import("native");\ntest "menard one" {\n    _ = n;\n}\ntest "menard a, b" {\n    return error.Nope;\n}\ntest "menard c, d" {}\n|
      )

      assert %{ok: false, failures: [%{kind: "build", message: message}]} =
               Menard.Run.result(zig, "test", ["src/reach.zig"])

      assert message =~ ~r/src\/reach\.zig names 3 tests and the build's filter ran 1:/
    end

    test "run test --flaky repeats a file that runs through the build, each run past zig's cache", %{zig: zig} do
      build = Path.join(zig, "build.zig")

      File.write!(
        build,
        build
        |> File.read!()
        |> String.replace(
          "const exe_tests = b.addTest(.{",
          """
          const filters = b.option([]const []const u8, "test-filter", "run the tests of this name") orelse &.{};
              const exe_tests = b.addTest(.{
                  .filters = filters,
          """
        )
      )

      main = Path.join(zig, "src/main.zig")
      File.write!(main, File.read!(main) <> ~s|\ntest {\n    _ = @import("reach.zig");\n}\n|)

      File.write!(
        Path.join(zig, "src/reach.zig"),
        ~s|const n = @import("native");\ntest "menard reach" {\n    _ = n;\n}\n|
      )

      # the project's own cache now holds this pass, as it does after babylon's gate
      assert %{ok: true} = Menard.Run.result(zig, "test", ["src/reach.zig"])

      assert %{ok: true, runs: 2, results: [%{runs: 2, passes: 2}], failures: []} =
               Menard.Run.result(zig, "test", ["--flaky", "--runs", "2", "src/reach.zig"])

      File.write!(
        Path.join(zig, "src/reach.zig"),
        ~s|const n = @import("native");\ntest "menard reach" {\n    _ = n;\n    return error.Nope;\n}\n|
      )

      assert %{ok: false, failures: [%{kind: "flaky", message: "failed 2 of 2 runs" <> _}]} =
               Menard.Run.result(zig, "test", ["--flaky", "--runs", "2", "src/reach.zig"])
    end

    test "--test-filter, where build.zig declares no such option, is refused before any build", %{zig: zig} do
      assert %{ok: false, failures: [%{kind: "build", message: message}]} =
               Menard.Run.result(zig, "test", ["--test-filter", "menard"])

      assert message =~ "build.zig declares no test-filter option"

      File.write!(Path.join(zig, "src/needs.zig"), @needs_module)
      started = System.monotonic_time(:millisecond)

      assert %{ok: false, tests: 0, failures: [%{message: alone}]} =
               Menard.Run.result(zig, "test", ["src/needs.zig"])

      assert alone =~ "src/needs.zig imports the build's modules"
      assert alone =~ "run the whole suite (`run test` with no file)"
      assert System.monotonic_time(:millisecond) - started < 5_000
    end

    test "a file importing a build module through another file is judged by that import", %{zig: zig} do
      File.write!(Path.join(zig, "src/outer.zig"), ~s|const inner = @import("needs.zig");\ntest "o" {}\n|)
      File.write!(Path.join(zig, "src/needs.zig"), @needs_module)

      assert %{ok: false, failures: [%{message: "src/outer.zig imports the build's modules" <> _}]} =
               Menard.Run.result(zig, "test", ["src/outer.zig"])
    end

    test "--test-filter NAME runs the build's tests of that name, where build.zig declares the option",
         %{zig: zig} do
      build = Path.join(zig, "build.zig")

      File.write!(
        build,
        build
        |> File.read!()
        |> String.replace(
          "const mod_tests = b.addTest(.{",
          """
          const filters = b.option([]const []const u8, "test-filter", "run the tests of this name") orelse &.{};
              const mod_tests = b.addTest(.{
                  .filters = filters,
          """
        )
      )

      root = Path.join(zig, "src/root.zig")

      File.write!(
        root,
        File.read!(root) <> ~s|\ntest "menard fails" {\n    return error.Nope;\n}\ntest "menard other" {}\n|
      )

      assert %{ok: true, failures: [], ran: "zig build test -Dtest-filter=menard other"} =
               Menard.Run.result(zig, "test", ["--test-filter", "menard other"])

      assert %{ok: false, failures: [%{name: name}]} =
               Menard.Run.result(zig, "test", ["--test-filter", "menard fails"])

      assert name =~ "menard fails"

      # `build.zig`'s exe tests take the filter too, and main.zig's test root reaches reach.zig
      File.write!(
        build,
        String.replace(
          File.read!(build),
          "const exe_tests = b.addTest(.{",
          "const exe_tests = b.addTest(.{\n        .filters = filters,"
        )
      )

      main = Path.join(zig, "src/main.zig")
      File.write!(main, File.read!(main) <> ~s|\ntest {\n    _ = @import("reach.zig");\n}\n|)

      File.write!(
        Path.join(zig, "src/reach.zig"),
        ~s|const n = @import("native");\ntest "menard reach one" {\n    _ = n;\n}\ntest "menard reach two" {}\npub fn reachDecl() void {}\ntest reachDecl {}\n|
      )

      assert %{
               ok: true,
               ran:
                 "zig build test -Dtest-filter=menard reach one -Dtest-filter=menard reach two -Dtest-filter=reachDecl"
             } = first = Menard.Run.result(zig, "test", ["src/reach.zig"])

      refute Map.has_key?(first, :cached)

      # run again with nothing changed: zig's cache says no count, and the answer is ok, cached
      assert %{ok: true, cached: true} = Menard.Run.result(zig, "test", ["src/reach.zig"])

      # no test block imports it
      File.write!(
        Path.join(zig, "src/orphan.zig"),
        ~s|const n = @import("native");\ntest "menard orphan" {\n    _ = n;\n}\n|
      )

      assert %{ok: false, failures: [%{message: "the build's tests do not include src/orphan.zig" <> _}]} =
               Menard.Run.result(zig, "test", ["src/orphan.zig"])

      # imported from runtime code only, beside main.zig's unnamed test: refused all the same
      File.write!(
        Path.join(zig, "src/late.zig"),
        ~s|const n = @import("native");\ntest "menard late" {\n    _ = n;\n}\n|
      )

      File.write!(main, File.read!(main) <> ~s|\npub const late = @import("late.zig");\n|)

      assert %{ok: false, failures: [%{message: "the build's tests do not include src/late.zig" <> _}]} =
               Menard.Run.result(zig, "test", ["src/late.zig"])

      # a test block of a file nothing reaches does not reach what it imports
      File.write!(Path.join(zig, "src/unlinked.zig"), ~s|test {\n    _ = @import("beyond.zig");\n}\n|)

      File.write!(
        Path.join(zig, "src/beyond.zig"),
        ~s|const n = @import("native");\ntest "menard beyond" {\n    _ = n;\n}\n|
      )

      assert %{ok: false, failures: [%{message: "the build's tests do not include src/beyond.zig" <> _}]} =
               Menard.Run.result(zig, "test", ["src/beyond.zig"])

      # a module whose tests run under another step is no root of the test step
      File.write!(Path.join(zig, "src/mock.zig"), ~s|test {\n    _ = @import("mocked.zig");\n}\n|)

      File.write!(
        Path.join(zig, "src/mocked.zig"),
        ~s|const n = @import("native");\ntest "menard mocked" {\n    _ = n;\n}\n|
      )

      File.write!(
        build,
        File.read!(build) <>
          ~s|\npub fn mockStep(b: *std.Build) void {\n    const m = b.createModule(.{ .root_source_file = b.path("src/mock.zig") });\n    const s = b.step("mock", "mock");\n    s.dependOn(\&b.addRunArtifact(b.addTest(.{ .root_module = m })).step);\n}\n|
      )

      assert %{ok: false, failures: [%{message: "the build's tests do not include src/mocked.zig" <> _}]} =
               Menard.Run.result(zig, "test", ["src/mocked.zig"])

      # same basename, other folder: reach.zig's own folder is not ui/'s
      File.mkdir_p!(Path.join(zig, "src/ui"))

      File.write!(
        Path.join(zig, "src/ui/reach.zig"),
        ~s|const n = @import("native");\ntest "menard ui reach" {\n    _ = n;\n}\n|
      )

      assert %{ok: false, failures: [%{message: "the build's tests do not include src/ui/reach.zig" <> _}]} =
               Menard.Run.result(zig, "test", ["src/ui/reach.zig"])

      # the refusal is read from files alone: no slot, no build
      started = System.monotonic_time(:millisecond)
      Menard.Run.result(zig, "test", ["src/ui/reach.zig"])
      assert System.monotonic_time(:millisecond) - started < 1_000

      assert %{ok: false, failures: [%{message: flags}]} =
               Menard.Run.result(zig, "test", ["src/reach.zig", "-O", "ReleaseFast"])

      assert flags =~ "takes none of -O ReleaseFast"

      # roots build.zig's text does not tell: refused as unknown, not as "not included"
      File.write!(build, String.replace(File.read!(build), ~s|b.step("test"|, ~s|b.step("tests"|))

      assert %{ok: false, failures: [%{message: unknown}]} =
               Menard.Run.result(zig, "test", ["src/reach.zig"])

      assert unknown =~ "does not say which files the test step's tests are rooted at"
    end

    test "a .zon import is a path, so the file runs alone", %{zig: zig} do
      File.write!(Path.join(zig, "src/data.zon"), ".{ .a = 1 }\n")

      File.write!(
        Path.join(zig, "src/ver.zig"),
        ~s|const z: struct { a: u8 } = @import("data.zon");\ntest "ver" {\n    _ = z;\n}\n|
      )

      assert %{ok: true, ran: "zig test src/ver.zig"} = Menard.Run.result(zig, "test", ["src/ver.zig"])
    end

    test "an edit's then: test runs the tests of the zig project the file is in", %{dir: dir} do
      File.write!(Path.join(dir, "native/src/more.zig"), "const a = 1;\n")

      assert {:ok, %{run: %{ran: "zig build test", dir: "native"}}} =
               Menard.Verbs.call(Menard.Verbs.Edit, %{
                 root: dir,
                 edits: [%{file: "native/src/more.zig", old: "const a = 1;", new: "const a = 2;"}],
                 then: "test"
               })
    end
  end

  describe "reap" do
    test "kills a process left in a deleted menard-zigc dir, and only that" do
      dir =
        Path.join(System.tmp_dir!(), "menard-zigc-reap-#{System.pid()}-#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)

      port =
        Port.open({:spawn_executable, System.find_executable("sh")}, [
          :exit_status,
          env: [{~c"MENARD_RUN", ~c"1"}],
          args: ["-c", ~s(cd "$1" && rm -rf "$1" && exec sleep 300), "sh", dir]
        ])

      {:os_pid, pid} = Port.info(port, :os_pid)

      unmarked_dir = dir <> "-theirs"
      File.mkdir_p!(unmarked_dir)

      theirs =
        Port.open({:spawn_executable, System.find_executable("sh")}, [
          :exit_status,
          env: [{~c"MENARD_RUN", false}],
          args: ["-c", ~s(cd "$1" && rm -rf "$1" && exec sleep 300), "sh", unmarked_dir]
        ])

      {:os_pid, theirs_pid} = Port.info(theirs, :os_pid)
      other = Port.open({:spawn_executable, System.find_executable("sleep")}, [:exit_status, args: ["300"]])
      {:os_pid, other_pid} = Port.info(other, :os_pid)

      assert wait_until(fn ->
               match?({:ok, <<_::binary>>}, File.read_link("/proc/#{pid}/cwd")) and deleted?(pid)
             end)

      assert wait_until(fn -> deleted?(theirs_pid) end)

      reaped = Zig.reap()
      assert pid in reaped
      refute theirs_pid in reaped
      assert_receive {^port, {:exit_status, _}}, 5_000
      refute other_pid in Zig.reap()
      Port.close(other)
      Port.close(theirs)
      System.cmd("kill", ["#{other_pid}"], stderr_to_stdout: true)
      System.cmd("kill", ["#{theirs_pid}"], stderr_to_stdout: true)
    end

    @tag :tmp_dir
    test "kills a zig compiler whose build runner is gone, not one whose runner is there", %{tmp_dir: dir} do
      zig = Path.join(dir, "zig")
      File.ln_s!(System.find_executable("sh"), zig)
      pid_file = Path.join(dir, "pid")

      spawn_orphan = fn env, file ->
        {_, 0} =
          System.cmd(
            "sh",
            [
              "-c",
              ~s("$1" -c "sleep 300; :" zig --listen=- </dev/null >/dev/null 2>&1 & echo $! >"$2"),
              "sh",
              zig,
              file
            ],
            env: env
          )

        file |> File.read!() |> String.trim() |> String.to_integer()
      end

      orphan = spawn_orphan.([{"MENARD_RUN", "1"}], pid_file)
      theirs = spawn_orphan.([{"MENARD_RUN", nil}], Path.join(dir, "theirs"))

      runner =
        Port.open({:spawn_executable, zig}, [:exit_status, args: ["-c", "sleep 300; :", "zig", "--listen=-"]])

      {:os_pid, child} = Port.info(runner, :os_pid)

      reaped = Zig.reap()
      assert orphan in reaped
      refute theirs in reaped
      refute child in reaped
      Port.close(runner)
      System.cmd("kill", ["#{child}"], stderr_to_stdout: true)
      System.cmd("kill", ["#{theirs}"], stderr_to_stdout: true)
    end
  end

  describe "watch_locks" do
    @describetag skip: !System.find_executable("flock") && "needs flock"

    @tag :tmp_dir
    test "ends a wait on a lock whose holder does no work, and names the holder", %{tmp_dir: dir} do
      lock = Path.join(dir, "lock")
      holder = hold(lock, ["sleep", "300"])

      {micros, {{_, status}, [failure]}} =
        :timer.tc(fn ->
          Zig.watch_locks(dir, fn -> System.cmd("flock", [lock, "true"], cd: dir) end, 1_000)
        end)

      assert status != 0
      assert failure.kind == "lock"
      assert failure.message =~ "held by pid #{holder} (flock"
      assert micros < 5_000_000
      System.cmd("pkill", ["-P", "#{holder}"])
    end

    @tag :tmp_dir
    test "keeps waiting on a lock whose holder is working", %{tmp_dir: dir} do
      lock = Path.join(dir, "lock")
      hold(lock, ["timeout", "3", "sh", "-c", "while :; do :; done"])

      assert {{_, 0}, []} =
               Zig.watch_locks(dir, fn -> System.cmd("flock", [lock, "true"], cd: dir) end, 1_000)
    end
  end

  # a build whose test-filter option drops every name with a comma, as a filter that cannot carry one
  defp drop_comma_filters(zig) do
    build = Path.join(zig, "build.zig")

    File.write!(
      build,
      build
      |> File.read!()
      |> String.replace(
        "const mod_tests = b.addTest(.{",
        """
        const all = b.option([]const []const u8, "test-filter", "run the tests of this name") orelse &.{};
            var kept: std.ArrayList([]const u8) = .empty;
            for (all) |f| {
                if (std.mem.indexOfScalar(u8, f, ',') == null) kept.append(b.allocator, f) catch @panic("oom");
            }
            const mod_tests = b.addTest(.{
                .filters = kept.items,
        """
      )
      |> String.replace(
        "const exe_tests = b.addTest(.{",
        "const exe_tests = b.addTest(.{\n        .filters = kept.items,"
      )
    )
  end

  defp hold(lock, command) do
    port =
      Port.open({:spawn_executable, System.find_executable("flock")}, [:exit_status, args: [lock | command]])

    {:os_pid, pid} = Port.info(port, :os_pid)
    assert wait_until(fn -> File.read!("/proc/locks") =~ ~r/FLOCK\s+ADVISORY\s+WRITE #{pid} / end)
    pid
  end

  defp deleted?(pid), do: File.read_link!("/proc/#{pid}/cwd") =~ "(deleted)"

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(50) && wait_until(fun, tries - 1)
    end
  end

  describe "build in a zig project" do
    @describetag skip: !System.find_executable("zig") && "needs zig"
    @describetag timeout: 120_000

    test "run build makes the real binary, and says where a compile error is" do
      dir = Path.join(System.tmp_dir!(), "menard-zigb-#{System.pid()}-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(dir, "src"))
      on_exit(fn -> File.rm_rf!(dir) end)

      File.write!(Path.join(dir, "build.zig"), """
      const std = @import("std");
      pub fn build(b: *std.Build) void {
          const exe = b.addExecutable(.{
              .name = "app",
              .root_module = b.createModule(.{
                  .root_source_file = b.path("src/main.zig"),
                  .target = b.graph.host,
              }),
          });
          b.installArtifact(exe);
      }
      """)

      File.write!(Path.join(dir, "src/main.zig"), "pub fn main() void {}\n")
      assert %{ok: true, ran: "zig build"} = Menard.Run.result(dir, "build", [])
      assert File.exists?(Path.join(dir, "zig-out/bin/app"))

      File.write!(Path.join(dir, "src/main.zig"), "pub fn main() void { nope; }\n")
      assert %{ok: false, failures: [%{at: "src/main.zig:1"}]} = Menard.Run.result(dir, "build", [])
    end
  end

  describe "compile in a zig project is a fast check" do
    @describetag skip: !System.find_executable("zig") && "needs zig"
    @describetag timeout: 30_000

    setup do
      dir = Path.join(System.tmp_dir!(), "menard-zigc-#{System.pid()}-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(dir, "src"))
      # a build.zig that would hang the test if compile ran it
      File.write!(
        Path.join(dir, "build.zig"),
        "pub fn build(b: *@import(\"std\").Build) void {\n    _ = b;\n    while (true) {}\n}\n"
      )

      File.write!(Path.join(dir, "src/root.zig"), "pub const a = 1;\n")
      on_exit(fn -> File.rm_rf!(dir) end)
      %{dir: dir}
    end

    test "run compile ast-checks the files named, and says where the error is", %{dir: dir} do
      File.write!(Path.join(dir, "src/root.zig"), "pub const a = b;\n")

      # `ran` says no build ran; the build.zig that loops forever is there in case one did
      reply = Menard.Run.result(dir, "compile", ["src/root.zig"])

      assert %{ok: false, ran: "zig ast-check", failures: [failure]} = reply
      assert failure.at == "src/root.zig:1"
      assert failure.message =~ "undeclared identifier"
    end

    test "an edit's then: compile checks the files it wrote, green and red", %{dir: dir} do
      edit = fn old, new ->
        Menard.Verbs.call(Menard.Verbs.Edit, %{
          root: dir,
          edits: [%{file: "src/root.zig", old: old, new: new}],
          then: "compile"
        })
      end

      assert {:ok, %{run: %{ok: true, ran: "zig ast-check"}}} = edit.("pub const a = 1;", "pub const a = 2;")

      assert {:ok, %{run: %{ok: false, failures: [%{at: "src/root.zig:1"}]}}} =
               edit.("pub const a = 2;", "pub const a = nope;")
    end
  end
end
