defmodule Menard.Run.Zig do
  @moduledoc """
  The run verbs in a Zig project (a `build.zig`, no `mix.exs`): `zig build`, and what it printed
  read into the reply every run verb gives. A compile error is its file, line and message, once
  however many steps hit it; a failed test its name, the line in the test, and what it expected.
  The `failed command:` line, every flag and path of it, is in the log only.
  """

  alias Menard.Run.Output
  alias Menard.Run.Progress
  alias Menard.Run.Zig.Roots

  @steps %{"test" => ~w(test), "compile" => [], "build" => [], "check" => ~w(install test)}

  @stuck_ms 10_000

  @doc """
  Kills the processes a menard run left behind, which nothing wants (only those carrying the
  `MENARD_RUN` mark `Menard.host_cmd/3` puts in its child's environment; a zig started by
  anyone else is not touched): a build runner whose working
  directory was a `menard-zigc-*` scratch dir that is now deleted spins forever, and a compiler
  (`--listen=-`) whose build runner was killed is left to init (or systemd's user manager) holding its cache locks, every
  later build that needs them waiting behind it. Answers the OS pids it killed.
  """
  @spec reap() :: [non_neg_integer()]
  def reap do
    for entry <- proc_entries(),
        pid = parse_pid(entry),
        left_behind?(entry),
        {_, 0} <- [System.cmd("kill", ["-KILL", entry], stderr_to_stdout: true)] do
      pid
    end
  end

  @doc """
  Runs `fun`, a zig build in `dir`, as every zig run goes: what earlier runs left behind reaped
  first, and a wait on a lock that would never end, ended (`watch_locks/3`).
  """
  @spec watched(String.t(), (-> result), pos_integer() | nil) :: {result, [map()]} when result: term()
  def watched(dir, fun, stuck_ms \\ nil) do
    reap()
    watch_locks(dir, fun, stuck_ms || @stuck_ms)
  end

  @doc """
  Runs `fun` while watching the processes working in `dir` for a wait on a file lock (zig's cache
  takes one per entry) whose holder, with what it runs and what it waits on in turn, used no CPU
  for `stuck_ms`: that wait would never end, so the waiter is killed and the run ends. Answers
  `fun`'s answer and a `lock` failure for each wait it ended.
  """
  @spec watch_locks(String.t(), (-> result), pos_integer()) :: {result, [map()]} when result: term()
  def watch_locks(dir, fun, stuck_ms) do
    watcher = Task.async(fn -> watch(Path.expand(dir), stuck_ms, %{}, []) end)
    answer = fun.()
    send(watcher.pid, :stop)
    {answer, Task.await(watcher)}
  end

  @doc "`verb` (`test`, `compile`, `build`, `check`) as `zig build` steps in `run.dir`, `args` passed on."
  @spec result(map(), String.t(), [String.t()]) :: map()
  def result(%{dir: dir} = run, verb, args) do
    steps = Map.fetch!(@steps, verb)
    ran = Enum.join(["zig", "build"] ++ steps ++ args, " ")
    left = if at = run.deadline, do: max(at - System.monotonic_time(:millisecond), 1_000)

    {{out, status}, stuck} =
      watched(
        dir,
        fn ->
          Menard.host_cmd(dir, ["zig", "build"] ++ steps ++ ["--summary", "all" | args],
            timeout: left,
            label: ran,
            env: Map.get(run, :env, []),
            slot: Map.get(run, :slot, true),
            slot_env: Map.get(run, :slot_env, [])
          )
        end
      )

    File.write!(run.log, "$ #{ran}\n#{out}\n", [:append])
    reply = out |> parse(status, dir) |> Map.put(:ran, ran)
    if stuck == [], do: reply, else: %{reply | ok: false, failures: stuck ++ reply.failures}
  end

  @doc """
  `test` on named `.zig` files: `zig test FILE` for each (a `:LINE` suffix dropped), the rest of
  `args` passed on, and the counts and failures summed into one reply. A file that imports a
  module the build defines (itself or through a file it imports) can't be `zig test`ed: where
  `build.zig` takes a test filter and a walk from the roots of the test step's `addTest`s, through
  imports in `test` blocks, reaches it, its tests run
  through the build's test step, filtered to the names of its `test "…"` and `test name` blocks
  (a filter matches by substring, so another file's test of a like name runs too, and `tests` is
  the build's count; a pass zig cached says `cached: true` with no count; a green build whose filter
  ran fewer tests than the file names is refused, a test named in the file did not run: the tests
  that run whatever the filter says are taken from the count first, by a run whose filter matches
  nothing). Anywhere else the reply
  refuses at once and names the command to run.
  """
  @spec test_files(map(), [String.t()], [String.t()]) :: map()
  def test_files(run, files, args) do
    files = Enum.map(files, &String.replace(&1, ~r/:\d+$/, ""))

    {replies, stuck} =
      Enum.map_reduce(files, [], fn file, stuck ->
        {reply, more} = test_file(run, file, args)
        {reply, stuck ++ more}
      end)

    ran =
      replies
      |> Enum.zip(files)
      |> Enum.map_join(", ", fn {reply, file} -> Map.get(reply, :ran, "zig test #{file}") end)

    failures = stuck ++ Enum.flat_map(replies, & &1.failures)

    counts =
      for key <- [:tests, :failed],
          into: %{},
          do: {key, replies |> Enum.map(&Map.get(&1, key, 0)) |> Enum.sum()}

    cached = if Enum.any?(replies, &Map.get(&1, :cached)), do: %{cached: true}, else: %{}

    Map.merge(counts, cached)
    |> Map.merge(%{
      ok: Enum.all?(replies, & &1.ok) and stuck == [],
      exit: replies |> Enum.map(& &1.exit) |> Enum.max(fn -> 0 end),
      failures: failures,
      ran: ran
    })
  end

  @doc """
  `test` with `--test-filter NAME` and no file: `zig build test -Dtest-filter=NAME`, the rest of
  `args` passed on, where `build.zig` declares that option. Where it doesn't, nothing runs and the
  reply says so: the build would only refuse the flag.
  """
  @spec test_filtered(map(), [String.t()]) :: map()
  def test_filtered(%{dir: dir} = run, args) do
    if test_filter?(run) do
      result(run, "test", filter_options(args))
    else
      message =
        "build.zig declares no test-filter option, so #{dir}'s tests can't be run by name: " <>
          "run the whole suite (`run test` with no flag)"

      %{ok: false, exit: 1, failures: [%{kind: "build", message: message}]}
    end
  end

  @doc """
  What `zig test FILE` printed, exiting `status`, as a run reply: `ok`, the `failures` (a failed
  test's name, place and message, a compile error's place and message), `tests` and `failed`.
  A file that needs the build's modules is told to run the whole suite, and of `--test-filter`
  too when `filter?`, the build taking one.
  """
  @spec parse_test(String.t(), non_neg_integer(), String.t(), String.t(), boolean()) :: map()
  def parse_test(out, status, dir, file, filter? \\ false) do
    out = String.replace(out, ~r/\e\[[0-9;]*m/, "")
    {tests, failed} = test_counts(out)

    failures =
      case compile_errors(out, dir) do
        [] -> test_failures(String.split(out, "\n"), dir)
        errors -> Enum.map(errors, &needs_build(&1, file, filter?))
      end

    failures = if failures == [] and status != 0, do: build_errors(out), else: failures
    %{ok: status == 0, exit: status, failures: failures, tests: tests, failed: failed}
  end

  @doc """
  `compile` in a Zig project: a fast check, not a build. `zig ast-check` on `args` (the `.zig`
  files changed; every `.zig` file of the project when none), then `zig build check` where
  `build.zig` defines that step. The full build is `run build`'s.
  """
  @spec compile(map(), [String.t()]) :: map()
  def compile(%{dir: dir} = run, args) do
    reap()
    files = if args == [], do: project_files(dir), else: Enum.filter(args, &String.ends_with?(&1, ".zig"))

    {out, status} =
      Enum.reduce(files, {"", 0}, fn file, {out, status} ->
        {more, code} = zig(run, ["ast-check", "--color", "off", file], "zig ast-check")
        {out <> more, max(status, code)}
      end)

    {out, status, ran} =
      if status == 0 and quick_step?(dir) do
        {more, code} = zig(run, ["build", "check"], "zig build check")
        {out <> more, code, "zig ast-check, zig build check"}
      else
        {out, status, "zig ast-check"}
      end

    File.write!(run.log, "$ #{ran}\n#{out}\n", [:append])
    %{ok: status == 0, exit: status, failures: compile_errors(out, dir), ran: ran}
  end

  @doc """
  What `zig build --summary all` printed, exiting `status` in `dir`, as a run reply: `ok`, the
  `failures`, `tests` and `failed` where tests ran (with `cached`, the test steps zig skipped as
  unchanged, when there were any), and a `tail` where neither says it (tests
  cached and not run, or a failure of no shape known here).
  """
  @spec parse(String.t(), non_neg_integer(), String.t()) :: map()
  def parse(out, status, dir) do
    out = String.replace(out, ~r/\e\[[0-9;]*m/, "")
    failures = compile_errors(out, dir) ++ failed_tests(out, dir) ++ crashed_tests(out, dir)
    failures = if failures == [] and status != 0, do: build_errors(out), else: failures
    reply = %{ok: status == 0, exit: status, failures: failures}

    case Regex.run(~r/^Build Summary: (.+?)(?:; (\d+)\/(\d+) tests passed(.*))?$/m, out) do
      [_, _steps, _passed, total, rest] ->
        failed =
          Enum.sum(
            for word <- ["failed", "crashed"],
                [_, n] <- [Regex.run(~r/(\d+) #{word}/, rest)],
                do: String.to_integer(n)
          )

        reply
        |> Map.merge(%{tests: String.to_integer(total), failed: failed})
        |> put_cached(out)

      [_, steps] when status == 0 ->
        Map.put(reply, :tail, steps <> cached(out))

      _ when failures == [] ->
        Map.put(
          reply,
          :tail,
          out |> String.replace(~r/^failed command: .*\n?/m, "") |> String.trim() |> Output.tail()
        )

      _ ->
        reply
    end
  end

  defp put_cached(reply, out) do
    case length(Regex.scan(~r/^[| +-]*run test.* cached$/m, out)) do
      0 -> reply
      n -> Map.put(reply, :cached, n)
    end
  end

  defp cached(out) do
    if out =~ ~r/^[| +-]*run test.* cached$/m,
      do:
        "; no tests ran: zig reused a cached pass, stale if a test reads a file the build does not declare as an input",
      else: ""
  end

  defp compile_errors(out, dir) do
    for [_, file, line, message] <- Regex.scan(~r/^(\S[^:\n]*):(\d+):\d+: error: (.+)$/m, out), uniq: true do
      %{kind: "compile", at: "#{relative(file, dir)}:#{line}", message: message}
    end
  end

  # `error: no such step: x`, `error: unable to ...`: zig's own, outside any file or test
  defp build_errors(out) do
    for [_, message] <- Regex.scan(~r/^error: (?!'.*' failed:)(.+)$/m, out), uniq: true do
      %{kind: "build", message: message}
    end
  end

  defp failed_tests(out, dir), do: silent_tests(out, dir) ++ said_tests(out, dir)

  # a test whose process died: its stderr (zig's panic, then a trace), indented or not as a failed
  # test's is, up to the next `error:` line or a blank one
  defp crashed_tests(out, dir) do
    for [_, name, signal, body] <-
          Regex.scan(
            ~r/^error: '(.+)' terminated with signal (\w+)(?: with stderr:)?\n((?:(?!error: |failed command: |Build Summary|\n).*\n?)*)/m,
            out
          ) do
      lines = body |> String.split("\n", trim: true) |> Enum.map(&String.trim/1)
      panic = Enum.find_value(lines, &panic_message/1)

      %{
        kind: "crash",
        name: name,
        message: if(panic, do: "signal #{signal}: #{panic}", else: "signal #{signal}")
      }
      |> put_crash_place(lines, dir)
    end
  end

  defp panic_message(line) do
    case Regex.run(~r/^thread \d+ panic: (.+)$/, line) do
      [_, message] -> message
      nil -> nil
    end
  end

  # the first frame inside the project: the ones above it are std's
  defp put_crash_place(failure, lines, dir) do
    root = Path.expand(dir) <> "/"

    place =
      Enum.find_value(lines, fn line ->
        with {file, n} <- frame(line), true <- String.starts_with?(file, root) do
          "#{relative(file, dir)}:#{n}"
        else
          _ -> nil
        end
      end)

    if place, do: Map.put(failure, :at, place), else: failure
  end

  defp silent_tests(out, dir) do
    for [_, name] <- Regex.scan(~r/^error: '(.+)' failed without output$/m, out) do
      %{kind: "test", name: name, message: "failed without output"}
      |> Map.merge(declaration(name, dir))
    end
  end

  # a test that printed nothing has no trace, so its place is where its `test "name"` is declared
  defp declaration(name, dir) do
    short = name |> String.split(".test.", parts: 2) |> List.last()
    decls = [~s(test "#{short}"), "test #{short} "]

    place =
      for file <- project_files(dir),
          {line, n} <- file |> then(&Path.join(dir, &1)) |> File.stream!() |> Stream.with_index(1),
          String.trim_leading(line) |> String.starts_with?(decls),
          do: "#{file}:#{n}"

    case place do
      [at | _] -> %{at: at}
      [] -> %{}
    end
  end

  defp said_tests(out, dir) do
    for [_, name, inline, body] <- Regex.scan(~r/^error: '(.+)' failed:[ \t]*(.*)\n((?:[ \t]+.*\n?)*)/m, out) do
      lines = body |> String.split("\n", trim: true) |> Enum.map(&String.trim/1)
      {said, trace} = Enum.split_while(lines, &(frame(&1) == nil))
      said = Enum.reject([inline | said], &(&1 == ""))

      {at, code} = place(trace, dir)

      failure =
        if said == [],
          do: %{message: code || "failed"},
          else: %{message: Enum.join(said, "\n"), code: code}

      failure
      |> Map.merge(%{kind: "test", name: name, at: at})
      |> Map.reject(fn {_key, value} -> value == nil end)
    end
  end

  # the last frame is the test's own line, and the line under it its code
  defp place(trace, dir) do
    case trace |> Enum.with_index() |> Enum.filter(fn {line, _i} -> frame(line) end) |> List.last() do
      {line, i} ->
        {file, n} = frame(line)
        {"#{relative(file, dir)}:#{n}", Enum.at(trace, i + 1)}

      nil ->
        {nil, nil}
    end
  end

  defp frame(line) do
    case Regex.run(~r/^(.+?):(\d+):\d+: 0x[0-9a-f]+ in /, line) do
      [_, file, n] -> {file, n}
      nil -> nil
    end
  end

  defp relative(file, dir), do: Path.relative_to(file, Path.expand(dir))

  defp zig(%{dir: dir} = run, args, label) do
    left = if at = run.deadline, do: max(at - System.monotonic_time(:millisecond), 1_000)

    Menard.host_cmd(dir, ["zig" | args],
      timeout: left,
      label: label,
      slot: Map.get(run, :slot, true),
      slot_env: Map.get(run, :slot_env, []),
      watch: Progress.watcher(run)
    )
  end

  defp left_behind?(entry) do
    case proc_link("/proc/#{entry}/cwd") do
      {:ok, cwd} -> marked?(entry) and (cwd =~ ~r{/menard-zigc-[^/]* \(deleted\)$} or orphan_compiler?(entry))
      {:error, _} -> false
    end
  end

  defp marked?(entry) do
    case proc_read("/proc/#{entry}/environ") do
      {:ok, environ} -> "MENARD_RUN=1" in String.split(environ, <<0>>)
      {:error, _} -> false
    end
  end

  defp orphan_compiler?(entry) do
    with {:ok, cmdline} <- proc_read("/proc/#{entry}/cmdline"),
         [exe | args] <- String.split(cmdline, <<0>>, trim: true),
         true <- Path.basename(exe) == "zig" and "--listen=-" in args do
      adopted?(parent(entry))
    else
      _ -> false
    end
  end

  # an orphan goes to the nearest subreaper, which in a systemd session is the user's manager, not init
  defp adopted?(1), do: true
  defp adopted?(nil), do: false
  defp adopted?(pid), do: proc_read("/proc/#{pid}/comm") == {:ok, "systemd\n"}

  defp parent(pid) do
    case stat(pid) do
      [_state, ppid | _] -> String.to_integer(ppid)
      nil -> nil
    end
  end

  # the fields after `(comm)`, which may itself hold spaces
  defp stat(pid) do
    case proc_read("/proc/#{pid}/stat") do
      {:ok, text} -> text |> String.split(") ") |> List.last() |> String.split(" ")
      {:error, _} -> nil
    end
  end

  defp watch(dir, stuck_ms, seen, ended) do
    receive do
      :stop -> ended
    after
      250 ->
        now = System.monotonic_time(:millisecond)
        waits = lock_waits()

        seen =
          for {waiter, holder} = wait <- waits, cwd(waiter) == dir, into: %{} do
            ticks = work(holder, waits, MapSet.new())

            case seen do
              %{^wait => {^ticks, since}} -> {wait, {ticks, since}}
              _ -> {wait, {ticks, now}}
            end
          end

        {stuck, seen} = Map.split_with(seen, fn {_wait, {_ticks, since}} -> now - since >= stuck_ms end)

        ended =
          ended ++
            Enum.map(stuck, fn {{waiter, holder}, {_, since}} -> end_wait(waiter, holder, now - since) end)

        watch(dir, stuck_ms, seen, ended)
    end
  end

  # waiter => holder, from /proc/locks: a waiter's line is its holder's number with `->`
  defp lock_waits do
    locks =
      case proc_read("/proc/locks") do
        {:ok, text} -> Regex.scan(~r/^(\d+): (-> )?\S+\s+\S+\s+\S+\s+(\d+) /m, text)
        {:error, _} -> []
      end

    holders = for [_, id, "", pid] <- locks, into: %{}, do: {id, String.to_integer(pid)}

    for [_, id, "-> ", pid] <- locks,
        %{^id => holder} <- [holders],
        into: %{},
        do: {String.to_integer(pid), holder}
  end

  # CPU ticks of `pid`, what it runs, and the holder of any lock it waits on: unchanged, none of
  # them moved
  defp work(pid, waits, seen) do
    if pid in seen do
      0
    else
      seen = MapSet.put(seen, pid)
      own = Enum.sum(for p <- [pid | descendants(pid)], do: ticks(p))

      case waits do
        %{^pid => holder} -> own + work(holder, waits, seen)
        _ -> own
      end
    end
  end

  defp ticks(pid) do
    case stat(pid) do
      [_ | _] = fields -> String.to_integer(Enum.at(fields, 11)) + String.to_integer(Enum.at(fields, 12))
      nil -> 0
    end
  end

  defp descendants(pid) do
    children =
      for task <- proc_ls("/proc/#{pid}/task"),
          {:ok, text} <- [proc_read("/proc/#{pid}/task/#{task}/children")],
          child <- String.split(text, " ", trim: true),
          do: String.to_integer(child)

    children ++ Enum.flat_map(children, &descendants/1)
  end

  defp cwd(pid) do
    case proc_link("/proc/#{pid}/cwd") do
      {:ok, cwd} -> cwd
      {:error, _} -> nil
    end
  end

  defp end_wait(waiter, holder, ms) do
    System.cmd("kill", ["-KILL", "#{waiter}"], stderr_to_stdout: true)

    %{
      kind: "lock",
      message:
        "waited #{div(ms, 1000)}s on a lock held by pid #{holder} (#{command(holder)}), which did no work in that time: " <>
          "stopped, as that wait would never end"
    }
  end

  defp command(pid) do
    case proc_read("/proc/#{pid}/cmdline") do
      {:ok, cmdline} ->
        cmdline |> String.split(<<0>>, trim: true) |> Enum.take(2) |> Enum.map_join(" ", &Path.basename/1)

      {:error, _} ->
        "gone"
    end
  end

  defp quick_step?(dir), do: File.read!(Path.join(dir, "build.zig")) =~ ~s|b.step("check"|

  defp project_files(dir) do
    for file <- Path.wildcard(Path.join(dir, "{src,test}/**/*.zig")), do: Path.relative_to(file, dir)
  end

  defp proc_entries, do: proc_ls("/proc")

  # /proc read in the calling process: `File` queues every call behind the VM's one file server, and
  # a scan of every process on a busy machine, behind an async suite's file calls, took minutes
  defp proc_read(path), do: :prim_file.read_file(path)

  defp proc_link(path) do
    with {:ok, link} <- :prim_file.read_link(path), do: {:ok, to_string(link)}
  end

  defp proc_ls(path) do
    case :prim_file.list_dir(path) do
      {:ok, entries} -> Enum.map(entries, &to_string/1)
      {:error, _} -> []
    end
  end

  defp parse_pid(entry) do
    case Integer.parse(entry) do
      {pid, ""} -> pid
      _ -> nil
    end
  end

  defp needs_build(%{message: "no module named" <> _ = message} = error, file, filter?) do
    by_name = if filter?, do: " or its tests by name (`run test --test-filter NAME`)", else: ""

    %{
      error
      | message:
          "#{message}: #{file} needs the build's modules, run the whole suite (`run test` with no file)" <>
            by_name
    }
  end

  defp needs_build(error, _file, _filter?), do: error

  # zig's own cache holds the build runner per build.zig, so asking again is 40ms and never stale
  defp test_filter?(run) do
    {out, _status} = zig(run, ["build", "-h"], "zig build -h")
    out =~ ~r/^\s+-Dtest-filter=/m
  end

  defp filter_options(["--test-filter", name | rest]), do: ["-Dtest-filter=#{name}" | filter_options(rest)]
  defp filter_options([arg | rest]), do: [arg | filter_options(rest)]
  defp filter_options([]), do: []

  defp test_counts(out) do
    case {Regex.run(~r/^(\d+) passed; (\d+) skipped; (\d+) failed\./m, out),
          Regex.run(~r/^All (\d+) tests passed\./m, out)} do
      {[_, passed, skipped, failed], _} ->
        {String.to_integer(passed) + String.to_integer(skipped) + String.to_integer(failed),
         String.to_integer(failed)}

      {nil, [_, passed]} ->
        {String.to_integer(passed), 0}

      _ ->
        {0, 0}
    end
  end

  defp test_failures([line | rest], dir) do
    case Regex.run(~r/^\d+\/\d+ (.+?)\.\.\.(.*)$/, line) do
      [_, _name, said] when said in ["OK", "SKIP"] ->
        test_failures(rest, dir)

      [_, name, said] ->
        {body, rest} = Enum.split_while(rest, &(not Regex.match?(~r/^(\d+\/\d+ |\d+ passed; |error: )/, &1)))
        [test_failure(name, said, body, dir) | test_failures(rest, dir)]

      nil ->
        test_failures(rest, dir)
    end
  end

  defp test_failures([], _dir), do: []

  defp test_failure(name, said, body, dir) do
    {said, body} = if said =~ ~r/^FAIL \(/, do: {"", [said | body]}, else: {said, body}
    {head, trace} = Enum.split_while(body, &(frame(String.trim(&1)) == nil))

    kind =
      head
      |> Enum.find_value(&Regex.run(~r/^FAIL \((.+)\)$/, &1, capture: :all_but_first))
      |> List.wrap()
      |> List.first()

    {at, code} = place(Enum.map(trace, &String.trim/1), dir)
    message = if said == "", do: kind || "failed", else: said

    Map.reject(%{kind: "test", name: name, at: at, message: message, code: code}, fn {_key, value} ->
      value == nil
    end)
  end

  defp test_file(%{dir: dir} = run, file, args) do
    if build_modules?(dir, file), do: test_by_name(run, file, args), else: test_alone(run, file, args)
  end

  defp test_by_name(%{dir: dir} = run, file, args) do
    names = test_names(Path.join(dir, file))

    cond do
      args != [] ->
        {refused(
           "#{file} imports the build's modules, so it runs through the build, which takes none of #{Enum.join(args, " ")}: " <>
             "run `run test #{file}` alone"
         ), []}

      names == [] ->
        {refused(
           "#{file} imports the build's modules and has no named `test \"…\"` to filter by: run the whole suite (`run test` with no file)"
         ), []}

      not test_filter_declared?(dir) ->
        {refused(
           "#{file} imports the build's modules and build.zig declares no test-filter option, " <>
             "so it can't be run alone: run the whole suite (`run test` with no file)"
         ), []}

      Roots.of(File.read!(Path.join(dir, "build.zig"))) == :error ->
        {refused(
           "#{file} imports the build's modules, and build.zig's text does not say which files the test step's tests are rooted at, " <>
             "so it can't be run alone: run the whole suite (`run test` with no file)"
         ), []}

      not test_reached?(dir, file) ->
        {refused(
           "the build's tests do not include #{file}: no `test` block reached from the test step's roots in build.zig imports it. " <>
             "Import it from a test block the build's test step compiles, or run the whole suite (`run test` with no file)"
         ), []}

      true ->
        reply = result(run, "test", Enum.map(names, &"-Dtest-filter=#{&1}"))
        {counted(reply, file, length(names), unfiltered(reply, run, names)), []}
    end
  end

  # read from build.zig's text, not by running it, so the refusal needs no slot
  defp test_filter_declared?(dir) do
    case File.read(Path.join(dir, "build.zig")) do
      {:ok, build} -> build =~ ~s("test-filter")
      {:error, _} -> false
    end
  end

  # A file's tests are in the build's test step only when a root of the test step's tests is it,
  # or a `test` block reaches it through imports from test blocks alone: an import from runtime code
  # puts none of its tests under a filter. Paths are full, so a same-named file elsewhere is another.
  defp test_reached?(dir, file) do
    case Roots.of(File.read!(Path.join(dir, "build.zig"))) do
      {:ok, roots} -> file in walk_tests(dir, Enum.map(roots, &resolve(dir, "", &1)), MapSet.new())
      :error -> false
    end
  end

  defp walk_tests(_dir, [], seen), do: seen

  defp walk_tests(dir, [path | rest], seen) do
    path = Path.relative_to(path, dir)

    if MapSet.member?(seen, path) or not File.regular?(Path.join(dir, path)) do
      walk_tests(dir, rest, seen)
    else
      imports =
        dir
        |> Path.join(path)
        |> File.read!()
        |> test_bodies()
        |> Enum.flat_map(&Regex.scan(~r/@import\("([^"]+\.zig)"\)/, &1, capture: :all_but_first))
        |> Enum.map(fn [import] -> resolve(dir, Path.dirname(path), import) end)

      walk_tests(dir, imports ++ rest, MapSet.put(seen, path))
    end
  end

  defp resolve(dir, from, import),
    do: Path.relative_to(Path.expand(Path.join([dir, from, import])), Path.expand(dir))

  defp test_bodies(source) do
    ~r/^\s*test\b[^{\n]*\{/m
    |> Regex.scan(source, return: :index)
    |> Enum.map(fn [{start, len}] ->
      from = start + len
      block_body(binary_part(source, from, byte_size(source) - from), 1, "")
    end)
  end

  defp block_body("", _depth, acc), do: acc
  defp block_body(<<"{", rest::binary>>, depth, acc), do: block_body(rest, depth + 1, acc <> "{")
  defp block_body(<<"}", _::binary>>, 1, acc), do: acc
  defp block_body(<<"}", rest::binary>>, depth, acc), do: block_body(rest, depth - 1, acc <> "}")
  defp block_body(<<char, rest::binary>>, depth, acc), do: block_body(rest, depth, <<acc::binary, char>>)

  # a green run with no test count is a cached pass only when zig said so; else nothing ran
  defp counted(%{ok: true} = reply, file, _named, _unfiltered) when not is_map_key(reply, :tests) do
    if String.contains?(Map.get(reply, :tail, ""), "cached pass"),
      do: Map.put(reply, :cached, true),
      else:
        refused(
          "zig ran no test of #{file}: the filter matched nothing, so the build's tests do not include it"
        )
  end

  # a green build that ran fewer tests than the file names left one unrun (a filter that drops a
  # name with a comma is one cause), and a bare ok hid it
  defp counted(%{ok: true, tests: ran}, file, named, unfiltered) when ran - unfiltered < named do
    refused(
      "#{file} names #{named} tests and the build's filter ran #{ran - unfiltered}: a test named in the file did not run, so its failure would be missed " <>
        "(one cause: a name the build's test-filter does not carry, such as one with a comma). " <>
        "Run the whole suite (`run test` with no file)"
    )
  end

  defp counted(reply, _file, _named, _unfiltered), do: reply

  # Tests that run whatever the filter says (an unnamed `test {}`) pad the count: a run whose filter
  # matches nothing counts them alone. Its filter is keyed to the file's names, so it goes stale
  # with the filtered run (one cache entry per set of names, not one per call). A test of an
  # artifact the build does not filter, run fresh by the filtered run, is cached by then and stays
  # in the count, and so does a like-named test that the filter also matches: neither is caught.
  defp unfiltered(%{ok: true, tests: _}, run, names) do
    case result(run, "test", ["-Dtest-filter=no test is named this #{:erlang.phash2(names)}"]) do
      %{ok: true, tests: n} -> n
      _ -> 0
    end
  end

  defp unfiltered(_reply, _run, _names), do: 0

  defp refused(message),
    do: %{ok: false, exit: 1, failures: [%{kind: "build", message: message}], tests: 0, failed: 0}

  # a module the build names: an import that is neither a path nor std, builtin or the root
  defp build_modules?(dir, file), do: build_modules?(dir, file, MapSet.new()) |> elem(0)

  defp build_modules?(dir, file, seen) do
    path = Path.join(dir, file)

    if MapSet.member?(seen, path) or not File.regular?(path) do
      {false, seen}
    else
      imports = Regex.scan(~r/@import\("([^"]+)"\)/, File.read!(path), capture: :all_but_first)
      {paths, named} = imports |> List.flatten() |> Enum.split_with(&String.ends_with?(&1, [".zig", ".zon"]))

      if Enum.any?(named, &(&1 not in ~w(std builtin root))),
        do: {true, seen},
        else: imports_modules?(dir, Path.dirname(file), paths, MapSet.put(seen, path))
    end
  end

  defp imports_modules?(dir, from, paths, seen) do
    zigs = Enum.filter(paths, &String.ends_with?(&1, ".zig"))

    Enum.reduce_while(zigs, {false, seen}, fn import, {_, seen} ->
      case build_modules?(dir, Path.join(from, import), seen) do
        {true, seen} -> {:halt, {true, seen}}
        {false, seen} -> {:cont, {false, seen}}
      end
    end)
  end

  # `test "name"` blocks and decltests (`test ident`, named after what they test)
  defp test_names(path) do
    ~r/^\s*test\s+(?:"((?:[^"\\]|\\.)*)"|([A-Za-z_][\w.]*))\s*\{/m
    |> Regex.scan(File.read!(path), capture: :all_but_first)
    |> Enum.map(fn
      [name] -> String.replace(name, ~r/\\(.)/, "\\1")
      [name, ""] -> String.replace(name, ~r/\\(.)/, "\\1")
      ["", ident] -> ident
    end)
    |> Enum.uniq()
  end

  defp test_alone(%{dir: dir} = run, file, args) do
    {{out, status}, stuck} =
      watched(dir, fn ->
        zig(run, ["test", file | args], "zig test #{file}")
      end)

    File.write!(run.log, "$ zig test #{file}\n#{out}\n", [:append])
    filter? = out =~ "no module named" and test_filter?(run)
    {parse_test(out, status, dir, file, filter?), stuck}
  end
end
