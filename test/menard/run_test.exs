defmodule Menard.RunTest do
  # The test verb's answer is the shit you care about (Andrew): counts, and per failure its name,
  # where, the assertion and its two sides — never a page of migration logs.
  use ExUnit.Case, async: true

  alias Menard.Run
  alias Menard.Run.Flaky
  alias Menard.Run.Output
  alias Menard.Test.Host

  @tag :tmp_dir
  test "a run whose lock it cannot take says why, and runs nothing", %{tmp_dir: dir} do
    Host.mix_project(dir, :locked)
    build = Path.join(dir, "_build")
    File.mkdir_p!(build)
    File.chmod!(build, 0o555)
    on_exit(fn -> File.chmod(build, 0o755) end)

    assert %{ok: false, failures: [%{message: why}]} = Run.result(dir, "test", [])
    assert why =~ "cannot take the run lock"
    assert why =~ "Nothing ran"
  end

  # Most of this module's tests run a real `check` (compile+format+test) in a tmp mix project —
  # genuine subprocess work, not CPU-bound test logic. Timed at 15.1s alone, same as bin_test.exs's
  # documented "28s cold at load average 17, past ExUnit's 60s default" (1ff3ab2): under this box's
  # concurrent-session load, 60s isn't enough headroom and times out mid-`os.find_executable`.
  @moduletag timeout: 150_000
  @moduletag :tmp_dir

  @out """
  18:53:59.922 [debug] QUERY OK source="event" db=0.2ms idle=0.0ms
  DELETE FROM "event" AS e0 []
  Running ExUnit with seed: 1, max_cases: 40

  ..

    1) test move/2 refuses another workspace (Server.ChannelsTest)
       test/server/channels_test.exs:40
       Assertion with == failed
       code:  assert moved.channel_id == infra.id
       left:  3
       right: 4
       stacktrace:
         test/server/channels_test.exs:44: (test)

    2) test deleting rehomes (Server.ChannelsTest)
       test/server/channels_test.exs:50
       ** (Exqlite.Error) FOREIGN KEY constraint failed
       DELETE FROM "workspace" AS w0
       stacktrace:
         (ecto_sql 3.14.0) lib/ecto/adapters/sql.ex:1121: Ecto.Adapters.SQL.raise_sql_call_error/1

  Finished in 0.5 seconds (0.1s async, 0.4s sync)
  Result: 3/5 passed
  Failed: 2 tests
  """

  test "parses counts and each failure's name, location, assertion and error" do
    r = Output.parse_test(@out, 2)
    assert %{tests: 5, failed: 2, ok: false} = r

    # an assertion and an exception, one shape: kind, message, at — then what only a test has
    assert [
             %{
               kind: "test",
               message: "Assertion with == failed",
               at: "test/server/channels_test.exs:40",
               name: "move/2 refuses another workspace",
               module: "Server.ChannelsTest",
               code: "assert moved.channel_id == infra.id",
               left: "3",
               right: "4"
             },
             %{
               kind: "test",
               message: "(Exqlite.Error) FOREIGN KEY constraint failed\nDELETE FROM \"workspace\" AS w0",
               at: "test/server/channels_test.exs:50",
               name: "deleting rehomes"
             }
           ] = r.failures

    # the tail is the summary, not the logs
    assert r.tail == "Finished in 0.5 seconds (0.1s async, 0.4s sync)\nResult: 3/5 passed\nFailed: 2 tests"
  end

  # The test's own source, so the reader sees the assertion in context without opening the file.
  test "with_sources/2 attaches each failing test's body, read from the file under the root", %{tmp_dir: tmp} do
    File.mkdir_p!(Path.join(tmp, "test/server"))

    # the failure says line 40: pad so the test's `test` line IS line 40
    File.write!(
      Path.join(tmp, "test/server/channels_test.exs"),
      String.duplicate("\n", 38) <>
        "defmodule X do\n  test \"move/2 refuses another workspace\" do\n    assert moved.channel_id == infra.id\n  end\nend\n"
    )

    r = @out |> Output.parse_test(2) |> Output.with_sources(tmp)
    [first | _] = r.failures

    assert first.source ==
             "  test \"move/2 refuses another workspace\" do\n    assert moved.channel_id == infra.id\n  end"
  end

  test "a warning written over several lines is its whole message, not its first line" do
    out = """
    Compiling 1 file (.ex)
        warning: comparison between distinct types found:

            x == :a

        given types:

            integer() == :a

        │
      3 │     x == :a
        │       ~
        │
        └─ lib/a.ex:3:7: A.go/1

    """

    assert [%{kind: "warning", message: message, at: "lib/a.ex:3"}] = Output.parse_test(out, 1).failures

    assert message ==
             "comparison between distinct types found:\n\n    x == :a\n\ngiven types:\n\n    integer() == :a"
  end

  test "a .formatter.exs that computes its inputs is evaluated in its own directory", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "lib/only_here.ex"), "defmodule OnlyHere do\nend\n")
    File.write!(Path.join(dir, ".formatter.exs"), ~s|[inputs: Path.wildcard("lib/*.ex")]\n|)

    assert Run.read_formatter_inputs(dir) == {:ok, [Path.join(dir, "lib/only_here.ex")]}
  end

  test "a .formatter.exs evaluated in a VM of its own is evaluated once for the files it takes", %{
    tmp_dir: dir
  } do
    File.mkdir_p!(Path.join(dir, "lib"))
    a = Path.join(dir, "lib/a.ex")
    File.write!(a, "defmodule A do\nend\n")
    dot = Path.join(dir, ".formatter.exs")
    counted = ~s|File.write!("evaluated", "x", [:append])\n[inputs: Path.wildcard("lib/*.ex")]\n|
    File.write!(dot, counted)
    File.touch!(dot, System.os_time(:second) - 60)
    evaluations = fn -> dir |> Path.join("evaluated") |> File.read!() |> byte_size() end

    assert Run.formatter_takes(dir, a) == {:ok, true}
    assert Run.formatter_takes(dir, a) == {:ok, true}
    assert evaluations.() == 1

    # a file made since is in no kept answer: a no is asked again
    b = Path.join(dir, "lib/b.ex")
    File.write!(b, "defmodule B do\nend\n")
    assert Run.formatter_takes(dir, b) == {:ok, true}
    assert evaluations.() == 2

    assert Run.formatter_takes(dir, Path.join(dir, "elsewhere/c.ex")) == {:ok, false}
    assert evaluations.() == 3

    File.write!(dot, String.replace(counted, "lib/*.ex", "lib/b*.ex"))
    File.touch!(dot, System.os_time(:second) - 30)
    assert Run.formatter_takes(dir, a) == {:ok, false}
  end

  test "a file a .formatter.exs evaluated in a VM of its own does not take is asked of once", %{
    tmp_dir: dir
  } do
    File.mkdir_p!(Path.join(dir, "lib"))
    File.mkdir_p!(Path.join(dir, "elsewhere"))
    taken = Path.join(dir, "lib/a.ex")
    out = Path.join(dir, "elsewhere/c.ex")
    other = Path.join(dir, "elsewhere/d.ex")
    for file <- [taken, out], do: File.write!(file, "defmodule A do\nend\n")
    dot = Path.join(dir, ".formatter.exs")
    File.write!(dot, ~s|File.write!("evaluated", "x", [:append])\n[inputs: Path.wildcard("lib/*.ex")]\n|)
    File.touch!(dot, System.os_time(:second) - 60)
    evaluations = fn -> dir |> Path.join("evaluated") |> File.read!() |> byte_size() end

    assert Run.formatter_takes(dir, out) == {:ok, false}
    assert Run.formatter_takes(dir, out) == {:ok, false}
    assert evaluations.() == 1

    File.write!(other, "defmodule D do\nend\n")
    assert Run.formatter_takes(dir, other) == {:ok, false}
    assert Run.formatter_takes(dir, out) == {:ok, false}
    assert Run.formatter_takes(dir, other) == {:ok, false}
    assert evaluations.() == 2

    # an answer is for a file that was there: one gone when the inputs were last read is asked again
    assert Run.formatter_takes(dir, taken) == {:ok, true}
    File.rm!(taken)
    made = Path.join(dir, "elsewhere/e.ex")
    File.write!(made, "defmodule E do\nend\n")
    assert Run.formatter_takes(dir, made) == {:ok, false}
    File.write!(taken, "defmodule A do\nend\n")
    assert Run.formatter_takes(dir, taken) == {:ok, true}

    unmade = Path.join(dir, "lib/f.ex")
    assert Run.formatter_takes(dir, unmade) == {:ok, false}
    File.write!(unmade, "defmodule F do\nend\n")
    assert Run.formatter_takes(dir, unmade) == {:ok, true}
  end

  test "a run stopped at its deadline says so, not an error some test logged on the way" do
    out = """
    Compiling 1 file (.ex)
    ** (RuntimeError) a line a test's log printed

    menard: mix test did not finish in 30s, and was stopped
    """

    assert [%{kind: "timeout", message: "mix test did not finish in 30s, and was stopped"}] =
             Output.parse_test(out, 124).failures
  end

  test "a run killed at its deadline after a test failed still reports the timeout" do
    out = """
      1) test a (T)
         test/t_test.exs:3
         Assertion with == failed

    menard: mix test did not finish in 30s, and was stopped
    """

    failures = Output.parse_test(out, 124).failures

    assert [%{kind: "timeout"}] = Enum.filter(failures, &(&1.kind == "timeout"))
    assert Enum.any?(failures, &(&1.kind == "test"))
  end

  test "a run killed with a test failed and another running, as the formatter saw it, has one timeout after the failure" do
    held = %{
      tests: 1,
      failed: 1,
      failures: [%{kind: "test", name: "fails", at: "test/t_test.exs:3", message: "boom"}],
      running: [%{name: "a", at: "test/t_test.exs:9"}]
    }

    out = "menard: mix test did not finish in 30s, and was stopped\n"
    reply = Output.parse_test(out, 124, held)

    assert [%{kind: "test", name: "fails"}, %{kind: "timeout"}] = reply.failures
    assert Flaky.timed_out?(reply)
  end

  test "a warning mix prints with no place is not given the next diagnostic's" do
    out = """
    warning: Mix.Config is deprecated. Use Config instead
    Compiling 1 file (.ex)
        error: undefined variable "x"
        │
      3 │     x
        │     ^
        │
        └─ lib/a.ex:3:5: A.go/0

    """

    assert [%{kind: "error", message: ~s(undefined variable "x"), at: "lib/a.ex:3"}] =
             Output.parse_test(out, 1).failures
  end

  test "a green run has no failures and a one-line tail" do
    r = Output.parse_test("....\n\nFinished in 0.1 seconds (0.1s async, 0.0s sync)\nResult: 4 passed\n", 0)
    assert %{ok: true, tests: 4, failed: 0, failures: []} = r
    assert r.tail == "Finished in 0.1 seconds (0.1s async, 0.0s sync)\nResult: 4 passed"
  end

  test "a test file that does not compile: the tail is the compiler's errors, not the stack trace" do
    out = """
    Compiling 1 file (.ex)
        error: undefined function thread/1 (expected Console.Panel.RailTest to define such a function)
        │
     79 │       rows = rows(thread(%{title: "build"}))
        │                   ^
        │
        └─ test/console/panel/rail_test.exs:79:19: Console.Panel.RailTest."test x"/1


    == Compilation error in file test/console/panel/rail_test.exs ==
    ** (CompileError) test/console/panel/rail_test.exs: cannot compile module Console.Panel.RailTest (errors have been logged)
        (elixir 1.20.4) lib/kernel/parallel_compiler.ex:667: Kernel.ParallelCompiler.require_file/2
        (elixir 1.20.4) lib/kernel/parallel_compiler.ex:550: anonymous fn/5 in Kernel.ParallelCompiler.spawn_workers/8
    """

    r = Output.parse_test(out, 1)
    refute r.ok
    assert r.tail =~ "error: undefined function thread/1"
    assert r.tail =~ "rail_test.exs:79:19"
    refute r.tail =~ "parallel_compiler"

    # and the error is a failure, the same shape as any other
    assert [
             %{
               kind: "error",
               at: "test/console/panel/rail_test.exs:79",
               message: "undefined function thread/1" <> _
             }
           ] =
             r.failures
  end

  describe "a repo with no mix.exs" do
    # outside menard's own repo: mise walks up, and menard has a `check` task of its own
    setup do
      dir = Path.join(System.tmp_dir!(), "menard-task-#{System.pid()}-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(dir, ".mise/tasks"))
      File.write!(Path.join(dir, "a.nix"), "{ a = 1; }\n")
      on_exit(fn -> File.rm_rf!(dir) end)
      %{dir: dir}
    end

    defp mise_task(dir, name, body) do
      path = Path.join(dir, ".mise/tasks/#{name}")
      File.write!(path, "#!/bin/sh\n#{body}\n")
      File.chmod!(path, 0o755)
    end

    test "check runs its mise task, and red is its tail", %{dir: dir} do
      mise_task(dir, "check", "echo gate-said-no; exit 3")

      assert %{ok: false, exit: 3, ran: "mise run check", failures: [%{message: message}], tail: tail} =
               Menard.Run.result(dir, "check", [])

      assert tail =~ "gate-said-no"
      assert message =~ "mise task check failed"
    end

    test "check in a repo with no mix.exs lists a prefixed e2e FAIL by name", %{dir: dir} do
      mise_task(dir, "check", ~S"""
      echo "[e2e] FAIL  plan board"
      echo "[e2e]       | row one"
      echo "[e2e] ERROR task failed"
      exit 1
      """)

      assert %{ok: false, failures: [%{kind: "e2e", name: "plan board", screen: "row one"}]} =
               Menard.Run.result(dir, "check", [])
    end

    test "check in a zig repo with a mise check task lists each prefixed e2e FAIL once", %{dir: dir} do
      File.write!(Path.join(dir, "build.zig"), "")

      mise_task(dir, "check", ~S"""
      echo "[e2e] FAIL  plan board"
      echo "[e2e]       | row one"
      echo "[e2e] FAIL  second step"
      echo "[e2e] ERROR task failed"
      exit 1
      """)

      assert %{ok: false, failures: [%{kind: "e2e", name: "plan board"}, %{kind: "e2e", name: "second step"}]} =
               Menard.Run.result(dir, "check", [])
    end

    test "a zig repo's real red gate, its e2e step failing inside it, lists that step once", %{dir: dir} do
      File.write!(Path.join(dir, "build.zig"), "")
      log = Path.expand("test/fixtures/mise_check/zig_e2e_red.log")
      mise_task(dir, "check", "cat '#{log}'\nexit 1")

      assert %{
               ok: false,
               failures: [%{kind: "e2e", name: "whose button says landing… until babylon answers"}]
             } =
               Menard.Run.result(dir, "check", [])
    end

    test "a red mise task with no failures parsed names the task from its ERROR line", %{dir: dir} do
      mise_task(dir, "check", ~S"""
      echo "[lint] looked"
      echo "[lint] ERROR task failed"
      exit 1
      """)

      assert %{ok: false, failures: [%{kind: "error", message: message}]} =
               Menard.Run.result(dir, "check", [])

      assert message =~ "mise task lint failed"
    end

    test "e2e runs its mise task, and each FAIL line is a failure with its screen", %{dir: dir} do
      mise_task(dir, "e2e", ~S"""
      echo "ok    first step"
      echo "FAIL  the strip shows"
      echo "      | row one"
      echo "      | row two"
      echo "FAIL  second step"
      echo "      | other"
      exit 1
      """)

      assert %{
               ok: false,
               ran: "mise run e2e",
               failures: [
                 %{kind: "e2e", name: "the strip shows", screen: "row one\nrow two"},
                 %{kind: "e2e", name: "second step", screen: "other"}
               ]
             } = Menard.Run.result(dir, "e2e", [])
    end

    # without --only it is unset: Menard.RunE2eEnvTest, which sets E2E_ONLY and so runs alone
    test "e2e --only REGEX runs its task with E2E_ONLY set", %{dir: dir} do
      mise_task(dir, "e2e", ~S|echo "only=[${E2E_ONLY-unset}] args=[$*]"|)

      assert %{ok: true, tail: tail} = Menard.Run.result(dir, "e2e", ["--only", "click"])
      assert tail =~ "only=[click] args=[]"
    end

    test "e2e with no such task refuses at once, in a mix project too", %{dir: dir} do
      File.write!(Path.join(dir, "mix.exs"), "")

      assert %{ok: false, failures: [], tail: tail} = Menard.Run.result(dir, "e2e", [])
      assert tail =~ "no mise task e2e"
    end

    test "the CLI takes the e2e verb, not the usage line", %{dir: dir} do
      out =
        ExUnit.CaptureIO.capture_io(fn ->
          catch_exit(Mix.Tasks.Menard.Run.run(["--in", dir, "e2e"]))
        end)

      assert out =~ "no mise task e2e"
    end

    test "e2e with no such task in a zig repo refuses, not a zig build", %{dir: dir} do
      File.write!(Path.join(dir, "build.zig"), "")

      assert %{ok: false, failures: [], tail: tail} = Menard.Run.result(dir, "e2e", [])
      assert tail =~ "no mise task e2e"
    end

    test "no such task is said in menard's words, not mix's", %{dir: dir} do
      assert %{ok: false, failures: [], tail: tail} = Menard.Run.result(dir, "compile", [])
      assert tail =~ "no mix.exs in #{dir}, and no mise task compile"
      refute tail =~ "Mix.Project"
    end

    test "a config mise will not read is mise's answer, not a missing task", %{dir: dir} do
      # tasks alone need no trust; an env does
      File.write!(Path.join(dir, "mise.toml"), "[env]\nA = \"1\"\n\n[tasks.check]\nrun = \"true\"\n")

      assert %{ok: false, failures: [], tail: tail} = Menard.Run.result(dir, "check", [])
      assert tail =~ "not trusted"
      refute tail =~ "no mise task"
    end

    @tag skip: !System.find_executable("flock") && "needs flock"
    test "a zig project's task stuck on a lock no one lets go is ended, and the holder named", %{dir: dir} do
      File.write!(Path.join(dir, "build.zig"), "")
      lock = Path.join(dir, "lock")
      holder = Port.open({:spawn_executable, System.find_executable("flock")}, args: [lock, "sleep", "60"])
      {:os_pid, pid} = Port.info(holder, :os_pid)
      mise_task(dir, "test", ~s(sleep 1; flock "#{lock}" true))

      assert %{ok: false, ran: "mise run test", failures: [%{kind: "lock", message: message}]} =
               Menard.Run.result(dir, "test", [], stuck_ms: 1_000)

      assert message =~ "held by pid #{pid}"
      System.cmd("pkill", ["-P", "#{pid}"])
    end

    test "edit's then runs the task, and hands it no mix test flags", %{dir: dir} do
      mise_task(dir, "test", ~s(echo "ran with [$*]"))

      assert {:ok, %{run: %{ok: true, ran: "mise run test", tail: tail}}} =
               Menard.Verbs.call(Menard.Verbs.Edit, %{
                 root: dir,
                 then: "test",
                 edits: [%{file: "a.nix", old: "a = 1", new: "a = 2"}]
               })

      assert tail =~ "ran with []"
    end
  end

  test "format works on a host whose mix.exs does not parse, and says what changed", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "mix.exs"), "defmodule Broken do\n  this does not parse (\n")
    File.write!(Path.join(dir, ".formatter.exs"), "[inputs: [\"*.ex\"]]")
    messy = Path.join(dir, "messy.ex")
    clean = Path.join(dir, "clean.ex")
    File.write!(messy, "defmodule M do\n  def   go, do: 1\nend\n")
    File.write!(clean, "defmodule C do\nend\n")

    assert %{ok: true, changed: [^messy]} = Menard.Run.result(dir, "format", ["messy.ex", "clean.ex"])
    assert File.read!(messy) =~ "def go, do: 1"
  end

  test "a MatchError keeps the value it could not match" do
    # a MatchError's value is on the lines after its `**` line, and it is the whole point of the error
    out = """
    Running ExUnit with seed: 1, max_cases: 40

      1) test reads the config (App.ConfigTest)
         test/app/config_test.exs:7
         ** (MatchError) no match of right hand side value:

             {:error, :enoent}

         code: {:ok, config} = App.Config.read()
         stacktrace:
           test/app/config_test.exs:8: (test)

    Finished in 0.01 seconds
    1 test, 1 failure
    """

    assert [%{message: message}] = Output.parse_test(out, 2).failures
    assert message =~ "(MatchError) no match of right hand side value:"
    assert message =~ "{:error, :enoent}"
    refute message =~ "code:"
  end

  test "format with no files formats the project's formatter inputs", %{tmp_dir: dir} do
    # with no files named, what the project's own `mix format` would format: its inputs
    File.write!(Path.join(dir, "mix.exs"), "defmodule Broken do\n  this does not parse (\n")
    File.write!(Path.join(dir, ".formatter.exs"), "[inputs: [\"lib/**/*.ex\"]]")
    File.mkdir_p!(Path.join(dir, "lib/deep"))
    messy = Path.join(dir, "lib/deep/messy.ex")
    File.write!(messy, "defmodule M do\n  def   go, do: 1\nend\n")

    assert %{ok: true, changed: [^messy]} = Menard.Run.result(dir, "format", [])
  end

  test "format of a file that is not there, or under a .formatter.exs that raises, is a failure said", %{
    tmp_dir: dir
  } do
    assert %{ok: false, failures: [%{kind: "format", at: "lib/nope.ex", message: message}]} =
             Menard.Run.result(dir, "format", ["lib/nope.ex"])

    assert message =~ "no such file"

    File.write!(Path.join(dir, ".formatter.exs"), ~s|[inputs: File.read!("no_such")]|)

    assert %{ok: false, failures: [%{kind: "format", at: ".formatter.exs", message: message}]} =
             Menard.Run.result(dir, "format", [])

    assert message =~ "no_such"
    assert {:error, _why} = Menard.Run.read_formatter_inputs(dir)
  end

  test "format with no files formats a subdirectory's inputs too (Phoenix's migrations)", %{tmp_dir: dir} do
    # `subdirectories:` was ignored: `run format` skipped the migrations, and `run check` failed on them
    File.write!(
      Path.join(dir, ".formatter.exs"),
      ~s|[inputs: ["lib/**/*.ex"], subdirectories: ["priv/*/migrations"]]|
    )

    migrations = Path.join(dir, "priv/repo/migrations")
    File.mkdir_p!(migrations)
    File.write!(Path.join(migrations, ".formatter.exs"), ~s|[inputs: ["*.exs"]]\n|)
    messy = Path.join(migrations, "20260101_add.exs")
    File.write!(messy, "defmodule M do\n  def   change, do: 1\nend\n")

    assert %{ok: true, changed: [^messy]} = Menard.Run.result(dir, "format", [])
  end

  test "format with no files says a subdirectory's .formatter.exs that does not evaluate", %{tmp_dir: dir} do
    File.write!(
      Path.join(dir, ".formatter.exs"),
      ~s|[inputs: ["lib/**/*.ex"], subdirectories: ["priv/*/migrations"]]|
    )

    migrations = Path.join(dir, "priv/repo/migrations")
    File.mkdir_p!(migrations)
    File.write!(Path.join(migrations, ".formatter.exs"), ~s|raise "boom in the sub formatter"|)

    assert %{ok: false, failures: [%{kind: "format", at: ".formatter.exs", message: message}]} =
             Menard.Run.result(dir, "format", [])

    assert message == "priv/repo/migrations/.formatter.exs: boom in the sub formatter"
    assert Menard.Run.formatter_inputs(dir) == []
  end

  test "lean keeps what a reader looks for: ok and the counts when green, the failures and seed when red" do
    green =
      Output.parse_test(
        "Running ExUnit with seed: 7, max_cases: 4\n\n..\nFinished in 0.1 seconds\n2 tests, 0 failures\n",
        0
      )

    assert Run.lean(Map.put(green, :fetched, [])) == %{ok: true, v: 1, tests: 2, failed: 0, failures: []}

    red = Output.parse_test(@out, 2)
    lean = Run.lean(red)
    assert %{ok: false, exit: 2, tests: 5, failed: 2, seed: 1, failures: [_, _]} = lean
    # the failures say what broke; the tail and a single run's count say nothing more
    refute Map.has_key?(lean, :tail) or Map.has_key?(lean, :runs)

    # a flake hunt keeps how many runs passed before the failure
    assert %{runs: 3} = Run.lean(%{red | runs: 3})

    # check has no counts: its tail is the summary, green or not
    assert %{ok: true, tail: "619 tests, 0 failures", failures: []} =
             Run.lean(%{ok: true, exit: 0, failures: [], tail: "619 tests, 0 failures", fetched: []})

    # red with nothing parsed: the tail is all there is
    assert %{tail: "boom"} = Run.lean(%{ok: false, exit: 1, failures: [], tail: "boom", fetched: []})
  end

  test "a green compile is ok and nothing else" do
    assert Run.lean(%{ok: true, exit: 0, failures: [], tail: "", fetched: []}) == %{
             ok: true,
             v: 1,
             failures: []
           }
  end

  test "at is relative to the project, whichever way mix printed it", %{tmp_dir: dir} do
    # run under a precommit alias, ExUnit printed absolute paths; `run test` printed relative ones
    result = %{
      failures: [
        %{kind: "test", at: Path.join(dir, "test/a_test.exs") <> ":4"},
        %{kind: "warning", at: Path.join(dir, "lib/a.ex") <> ":2"},
        %{kind: "format", at: "lib/b.ex"}
      ]
    }

    assert ["test/a_test.exs:4", "lib/a.ex:2", "lib/b.ex"] =
             Enum.map(Output.with_sources(result, dir).failures, & &1.at)
  end

  test "a green run still answers with the warnings its compile printed" do
    # ok with no failures over an unused alias the project's warnings-as-errors gate fails on
    out = """
    Compiling 1 file (.ex)
        warning: unused alias Money
        │
      5 │   alias Shop.Money
        │   ~
        │
        └─ lib/shop/cart.ex:5:3

    Generated shop app
    Running ExUnit with seed: 1, max_cases: 8

    ....
    Finished in 0.1 seconds (0.1s async, 0.0s sync)
    4 tests, 0 failures
    """

    r = Output.parse_test(out, 0)
    assert r.ok
    assert r.failures == [%{kind: "warning", message: "unused alias Money", at: "lib/shop/cart.ex:5"}]
  end

  @tag :tmp_dir
  test "a dependency's warnings are not the project's failures", %{tmp_dir: dir} do
    # a dep's warnings would be the project's `failures`, with `ok: true` over a non-empty list
    File.mkdir_p!(Path.join(dir, "lib/shop"))
    File.write!(Path.join(dir, "lib/shop/cart.ex"), "defmodule Shop.Cart do\nend\n")

    out = """
    ==> doctest_formatter
    Compiling 3 files (.ex)
        warning: the following conditional expression:
        │
     44 │       if x, do: 1
        │
        └─ lib/doctest_formatter/parser.ex:44:7

    ==> shop
    Compiling 1 file (.ex)
        warning: unused alias Money
        │
      5 │   alias Shop.Money
        │   ~
        │
        └─ lib/shop/cart.ex:5:3

    Running ExUnit with seed: 1, max_cases: 8

    ....
    Finished in 0.1 seconds (0.1s async, 0.0s sync)
    4 tests, 0 failures
    """

    r = Output.parse_test(out, 0, nil, dir)
    assert r.ok
    assert r.failures == [%{kind: "warning", message: "unused alias Money", at: "lib/shop/cart.ex:5"}]
  end

  test "mix refusing its arguments answers with why, not the tail of its usage" do
    # a refused `--doctest` must not answer the last lines of the option list
    options = Enum.map_join(1..30, "\n", &"  --option-#{&1}, --no-option-#{&1}")

    out =
      "** (Mix) Could not invoke task \"test\": 1 error found!\n--doctest : Unknown option\n\nSupported options:\n#{options}\n"

    r = Output.parse_test(out, 1)
    refute r.ok
    assert [%{kind: "error", message: message}] = r.failures
    assert message =~ "--doctest : Unknown option"
    refute message =~ "option-30"
  end

  test "a compile error raised as an exception is a failure with its file and line" do
    # not `failures: []` and a raw tail
    out = """
    Compiling 9 files (.ex)

    == Compilation error in file lib/shop/cart.ex ==
    ** (ArgumentError) cannot set attribute @doc inside function/macro
        (elixir 1.19.4) lib/kernel.ex:3769: Kernel.do_at/5
        (elixir 1.19.4) expanding macro: Kernel.@/1
        lib/shop/cart.ex:285: Shop.Cart.discount/1
    """

    assert [%{kind: "error", at: "lib/shop/cart.ex:285", message: message}] =
             Output.parse_test(out, 1).failures

    assert message =~ "cannot set attribute @doc inside function/macro"
  end

  @kinds File.read!(Path.expand("../fixtures/ex_unit/kinds.txt", __DIR__))

  test "a failing doctest, a property and a setup_all are failures too, and count" do
    # real `mix test` output (Elixir 1.19): only `N) test …` parsed, so these came back ok: false,
    # failures: [] and the hooks had nothing to act on
    r = Output.parse_test(@kinds, 2)

    assert [
             %{kind: "test", name: "ints are small", module: "BenchTest", at: "test/bench_test.exs:10"} =
               property,
             %{kind: "test", name: "plain", code: "assert 1 + 1 == 3", left: "2", right: "3"},
             %{kind: "test", name: "Bench.one/0 (1)", at: "test/bench_test.exs:4", code: "Bench.one() === 2"},
             %{kind: "test", name: "setup_all", module: "SetupAllTest", message: setup_all}
           ] = r.failures

    assert property.message =~ "Generated: 5"
    assert setup_all =~ "(File.Error) could not read file"
    # 1 doctest, 1 property, 2 tests: 3 failures and 1 invalid
    assert {r.tests, r.failed} == {4, 4}
    # and a run that left tests out says so after the counts
    assert %{tests: 1, failed: 0} =
             Output.parse_test("Finished in 0.9 seconds\n1 test, 0 failures (22 excluded)\n", 0)
  end

  test "a host that colours its output through a pipe still has its failures read", %{tmp_dir: dir} do
    # `config :elixir, :ansi_enabled, true` colours ExUnit's report even into menard's pipe, and every
    # pattern missed the `code:`, `left:` and the location between the escapes
    Host.mix_project(dir, :colour)

    File.mkdir_p!(Path.join(dir, "config"))
    File.write!(Path.join(dir, "config/config.exs"), "import Config\nconfig :elixir, :ansi_enabled, true\n")
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(
      Path.join(dir, "test/colour_test.exs"),
      "defmodule ColourTest do\n  use ExUnit.Case\n\n  test \"red\" do\n    assert 1 + 1 == 3\n  end\nend\n"
    )

    r = Menard.Run.result(dir, "test", [])
    refute r.ok

    assert [
             %{
               kind: "test",
               name: "red",
               at: "test/colour_test.exs:4",
               code: "assert 1 + 1 == 3",
               left: "2",
               right: "3"
             }
           ] =
             r.failures

    assert {r.tests, r.failed} == {1, 1}
  end

  test "a verb called past the doors (deps' compile) leaves nothing behind in its caller", %{tmp_dir: dir} do
    # the deadline and the log lived in the process dictionary: a call that did not go through the
    # door that clears them left its log for the MCP server's next call to append to
    Host.mix_project(dir, :left)

    before = Process.get()
    assert %{ok: true, log: log} = Menard.Run.result(dir, "compile", [])
    assert File.read!(log) =~ "$ mix compile"
    assert Process.get() == before
  end

  test "two projects keep their logs apart, however long the path they share", %{tmp_dir: dir} do
    [one, two] =
      for name <- ["a", "b"] do
        project = Path.join(dir, name)
        File.mkdir_p!(project)
        Host.mix_project(project, String.to_atom("logs_" <> name))
        assert %{ok: true, log: log} = Menard.Run.result(project, "compile", [])
        Path.dirname(log)
      end

    assert one != two
  end

  test "run test reads each failure as ExUnit holds it, not as the prose it prints", %{tmp_dir: dir} do
    # read from the CLI's prose, a `left:` that did not fit one line came back as its first line, "%{"
    Host.mix_project(dir, :held)

    File.mkdir_p!(Path.join(dir, "lib"))

    File.write!(
      Path.join(dir, "lib/held.ex"),
      ~s|defmodule Held do\n  @doc """\n      iex> Held.one()\n      2\n  """\n  def one, do: 1\nend\n|
    )

    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(Path.join(dir, "test/held_test.exs"), """
    defmodule HeldTest do
      use ExUnit.Case
      doctest Held

      test "big" do
        assert Map.new(1..12, &{&1, String.duplicate("x", 12)}) == %{}
      end
    end

    defmodule HeldSetupTest do
      use ExUnit.Case

      setup_all do
        File.read!("/nonexistent/menard-held")
        :ok
      end

      test "never runs", do: :ok
    end

    defmodule HeldMatchTest do
      use ExUnit.Case

      test "shape" do
        assert {:ok, _} = Function.identity({:error, 1})
      end
    end
    """)

    r = Menard.Run.result(dir, "test", ["--seed", "0"])
    refute r.ok
    assert {r.tests, r.failed} == {4, 4}
    # a match's left is its pattern, as written
    assert %{left: "{:ok, _}", right: "{:error, 1}"} = Enum.find(r.failures, &(&1.name == "shape"))

    assert [
             %{
               name: "Held.one/0 (1)",
               module: "HeldTest",
               at: "test/held_test.exs:3",
               code: "Held.one() === 2"
             } =
               doctest,
             %{name: "big", at: "test/held_test.exs:5", left: left, right: "%{}"},
             %{name: "setup_all", module: "HeldSetupTest", at: "test/held_test.exs:14", message: setup_all}
           ] = r.failures |> Enum.reject(&(&1.name == "shape")) |> Enum.sort_by(& &1.name)

    # the whole value, every line of it
    assert left =~ ~s|12 => "xxxxxxxxxxxx"|
    assert setup_all =~ "(File.Error) could not read file"
    # a doctest's source is its `doctest` line, not every line down to the next `end`
    assert doctest.source == "  doctest Held"
  end

  test "run test says how many tests were skipped, not only how many ran", %{tmp_dir: dir} do
    # a `@tag skip:` test left the counts without a word: 5 tests, 3 skipped, answered as `tests: 2`
    Host.mix_project(dir, :skips)

    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(Path.join(dir, "test/skips_test.exs"), """
    defmodule SkipsTest do
      use ExUnit.Case

      test "runs", do: :ok

      @tag skip: "no toolchain"
      test "skips", do: :ok
    end
    """)

    assert dir |> Menard.Run.result("test", []) |> Run.lean() |> Map.drop([:waited_s, :log]) == %{
             ok: true,
             v: 1,
             failures: [],
             tests: 1,
             failed: 0,
             skipped: 1
           }
  end

  test "ExUnit's prose says how many skipped, the way the formatter counts them" do
    # 1.19 counts a skipped test in `N tests`, 1.20 leaves it out of `passed`: `tests` is what ran
    # either way, as the formatter counts it. An excluded test is the project's own filter, not counted.
    old = Output.parse_test("Finished in 0.02 seconds\n3 tests, 1 failure, 1 skipped (1 excluded)\n", 2)

    new =
      Output.parse_test(
        "Finished in 0.01 seconds\n\nResult: 1/2 passed, 1 skipped, 1 excluded\nFailed: 1 test\n",
        2
      )

    assert {old.tests, old.failed, old.skipped} == {2, 1, 1}
    assert {new.tests, new.failed, new.skipped} == {2, 1, 1}
  end

  test "ExUnit's prose says how many were excluded, and none run is no green" do
    out =
      "Running ExUnit with seed: 1, max_cases: 8\n\n\nFinished in 0.1 seconds\n0 tests, 0 failures (150 excluded)\n\nAll tests have been excluded.\n"

    assert %{ok: false, tests: 0, excluded: 150, failures: [%{kind: "excluded"}]} = Output.parse_test(out, 0)

    out =
      "Running ExUnit with seed: 1, max_cases: 8\n\n.\nFinished in 0.1 seconds\n1 test, 0 failures (3 excluded)\n"

    assert %{ok: true, tests: 1, excluded: 3, failures: []} = Output.parse_test(out, 0)
  end

  test "a test file's compile errors printed after the seed line are its failures" do
    # 1.19 on prints the seed first, then loads the test files: their compile errors come after it
    out = """
    Running ExUnit with seed: 335079, max_cases: 40

        error: undefined variable "dir"
        │
     753 │     Host.mix_project(dir, :excludes)
        │                      ^^^
        │
        └─ test/menard/run_test.exs:753:22: Menard.RunTest."test x"/1


    == Compilation error in file test/menard/run_test.exs ==
    ** (CompileError) test/menard/run_test.exs: cannot compile module Menard.RunTest (errors have been logged)
    """

    assert [%{kind: "error", at: "test/menard/run_test.exs:753", message: ~s(undefined variable "dir")}] =
             Output.parse_test(out, 1).failures
  end

  test "a run that excludes every test it was given is red, and says which tags to include", %{tmp_dir: dir} do
    Host.mix_project(dir, :excludes)

    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start(exclude: [:slow])\n")

    File.write!(Path.join(dir, "test/slow_test.exs"), """
    defmodule SlowTest do
      use ExUnit.Case
      @moduletag :slow

      test "one", do: :ok
      test "two", do: :ok
    end
    """)

    File.write!(Path.join(dir, "test/fast_test.exs"), """
    defmodule FastTest do
      use ExUnit.Case

      test "runs", do: :ok
      @tag :slow
      test "waits", do: :ok
    end
    """)

    assert %{ok: false, tests: 0, excluded: 2, failures: [%{kind: "excluded", message: message}]} =
             Run.lean(Run.result(dir, "test", ["test/slow_test.exs"]))

    assert message =~ "no test ran"
    assert message =~ "--include slow"

    assert dir |> Run.result("test", ["test/fast_test.exs"]) |> Run.lean() |> Map.drop([:waited_s, :log]) ==
             %{
               ok: true,
               failures: [],
               v: 1,
               tests: 1,
               failed: 0,
               excluded: 1
             }
  end

  test "run test FILE:LINE names the test the line ran, green as red", %{tmp_dir: dir} do
    # ExUnit's line rule runs the closest test at or before the line: a line that has drifted runs
    # another test, and a green of counts alone says nothing of which
    Host.mix_project(dir, :ranline)
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(Path.join(dir, "test/l_test.exs"), """
    defmodule LTest do
      use ExUnit.Case

      test "first" do
        assert true
      end

      test "second" do
        assert true
      end
    end
    """)

    assert %{ok: true, tests: 1, ran: [%{name: "first", at: "test/l_test.exs:4"}]} =
             Run.lean(Run.result(dir, "test", ["test/l_test.exs:7"]))

    assert %{ok: true, tests: 2} = reply = Run.lean(Run.result(dir, "test", ["test/l_test.exs"]))
    refute Map.has_key?(reply, :ran)
  end

  test "run test --slowest N answers with the N slowest tests, not only the counts", %{tmp_dir: dir} do
    Host.mix_project(dir, :slowest)

    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(Path.join(dir, "test/slow_test.exs"), """
    defmodule SlowTest do
      use ExUnit.Case

      test "quick", do: :ok

      test "sleeps" do
        Process.sleep(60)
      end
    end
    """)

    assert %{ok: true, slowest: [%{name: "sleeps", at: "test/slow_test.exs:6", ms: ms}]} =
             Run.lean(Run.result(dir, "test", ["--slowest", "1"]))

    assert ms >= 60
  end

  @tag :tmp_dir
  test "a file:line run does not count the tests its own line left out as excluded", %{tmp_dir: dir} do
    Host.mix_project(dir, :lines)
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(
      Path.join(dir, "test/two_test.exs"),
      "defmodule TwoTest do\n  use ExUnit.Case\n\n  test \"one\", do: :ok\n\n  test \"two\", do: :ok\nend\n"
    )

    assert dir |> Run.result("test", ["test/two_test.exs:4"]) |> Run.lean() |> Map.drop([:waited_s, :log]) ==
             %{
               ok: true,
               failures: [],
               v: 1,
               tests: 1,
               failed: 0,
               ran: [%{name: "one", at: "test/two_test.exs:4"}]
             }
  end

  test "past the first few failures, each is where, what and its left and right cut short: the log has the rest" do
    # 12 failures, each its test's source and an inspected struct, are a page. The first few whole;
    # past them, where and what, its message's first line, and the values a fix reads first
    failure = fn n ->
      %{
        kind: "test",
        name: "t#{n}",
        at: "test/a_test.exs:#{n}",
        message: "boom #{n}\nmore",
        source: "test",
        right: "%{}"
      }
    end

    long = Map.merge(failure.(5), %{right: String.duplicate("x", 500), left: String.duplicate("y", 250)})
    failures = Enum.map(1..4, failure) ++ [long]
    lean = Run.lean(%{ok: false, exit: 2, tests: 5, failed: 5, failures: failures, log: "/l"})

    assert [%{source: "test"}, %{source: "test"}, %{source: "test"}, fourth, fifth] = lean.failures

    assert fourth == %{
             kind: "test",
             name: "t4",
             at: "test/a_test.exs:4",
             file: "test/a_test.exs",
             line: 4,
             message: "boom 4",
             right: "%{}"
           }

    assert fifth.name == "t5"
    assert fifth.right == String.duplicate("x", 200) <> "\n… 300 more characters, in the log"
    assert fifth.left == String.duplicate("y", 200) <> "\n… 50 more characters, in the log"
    assert lean.log == "/l"
  end

  test "a failure whose message is a page of inspected value is cut, and says the log has it" do
    # a KeyError prints the whole map it missed in: three of those were a 15,000 character reply
    long = "(KeyError) key :a not found in:\n" <> String.duplicate("x", 5_000)
    failure = %{kind: "test", name: "t", at: "test/a_test.exs:1", message: long, left: long, right: "1"}

    assert %{failures: [cut]} = Run.lean(%{ok: false, exit: 2, failures: [failure], log: "/l"})
    assert String.starts_with?(cut.message, "(KeyError) key :a not found in:\n")
    assert String.ends_with?(cut.message, "… 3032 more characters, in the log")
    assert String.length(cut.message) < 2_100
    assert String.length(cut.left) < 2_100
    assert cut.right == "1"
  end

  test "a non-ASCII message over 2,000 bytes but within 2,000 characters is not cut" do
    text = String.duplicate("é", 1_500)
    failure = %{kind: "test", name: "t", at: "test/a_test.exs:1", message: text, left: "1", right: "2"}

    assert %{failures: [out]} = Run.lean(%{ok: false, exit: 2, failures: [failure], log: "/l"})
    assert out.message == text
  end

  @tag :tmp_dir
  test "run test --slowest-modules N answers with the N test files that took longest, their tests counted", %{
    tmp_dir: dir
  } do
    # what a suite's time goes to, by file: 1,080 tests' times were no way to read it
    Host.mix_project(dir, :modules)
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(
      Path.join(dir, "test/slow_test.exs"),
      "defmodule SlowTest do\n  use ExUnit.Case\n  test \"a\", do: Process.sleep(60)\n  test \"b\", do: Process.sleep(60)\nend\n"
    )

    File.write!(
      Path.join(dir, "test/quick_test.exs"),
      "defmodule QuickTest do\n  use ExUnit.Case\n  test \"c\", do: :ok\nend\n"
    )

    assert %{slowest_modules: [%{file: "test/slow_test.exs", tests: 2, ms: ms}]} =
             Run.lean(Run.result(dir, "test", ["--slowest-modules", "1"]))

    assert ms >= 120
  end

  @tag :tmp_dir
end
