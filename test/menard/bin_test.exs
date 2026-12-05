defmodule Menard.BinTest do
  # bin/menard's stdout is the verb's answer and nothing else: tools read it (`attr get` → a value,
  # `run` → one JSON line). The build it deletes and rebuilds is its own env's (`bintest`, below),
  # which no other module touches, so it runs beside them: its 28 s were a fifth of the suite's
  # serial tail.
  use ExUnit.Case, async: true

  alias Menard.Verbs.Noun

  # A verb run without --frozen compiles menard first, and in a fresh worktree every dep with it:
  # 28 s cold at load average 17, past ExUnit's 60 s default on a host loaded 60 and more
  @moduletag tier: :launcher
  @moduletag timeout: 300_000

  @root Path.expand("../..", __DIR__)
  @bin Path.join(@root, "bin/menard")

  # A build of its own to delete: the dev build is the one the hooks, the agent's verbs and the gate
  # running this suite all run from, and deleting it under them printed "redefining module" warnings
  # into the gate's reply and "The task menard.run could not be found" (reproduced: a gate while the
  # dev build was deleted and rebuilt beside it)
  @fresh [{"MIX_ENV", "bintest"}]
  @caller [
    Path.expand("~/.local/share/mise/installs/elixir/1.19.4-otp-27/bin"),
    Path.expand("~/.local/share/mise/installs/erlang/27.3.4.2/bin")
  ]

  defp fresh_build!, do: File.rm_rf!(Path.join(@root, "_build/bintest/lib/menard"))

  test "a refusal with stderr unwritable is the status, not a crash dump on stdout" do
    # Kernel.CLI prints an exception to stderr; with stderr closed that print raised, its handler's
    # print raised again, and the VM died at boot with an Erlang term on stdout (elixir#16079).
    # Seen where the verb inherits the caller's stderr: `mcp`, a sandbox denying the temp dir.
    for stderr <- ["2>&-", "2>/dev/full"] do
      {out, status} =
        System.cmd("sh", ["-c", "TMPDIR=/nonexistent #{@bin} --frozen outline missing.ex #{stderr}"],
          cd: @root,
          env: [{"MIX_ENV", "dev"}]
        )

      assert {out, status} == {"", 1}, stderr
    end
  end

  # an install 0.1.0 with this launcher, and an update 0.2.0 beside it that only says it was run
  defp updated!(dir, named) do
    plugin = Path.join(dir, "plugins/cache/menard/menard")
    new = Path.join(plugin, "0.2.0/bin/menard")
    File.mkdir_p!(Path.join(plugin, "0.1.0/bin"))
    File.mkdir_p!(Path.dirname(new))
    File.cp!(@bin, Path.join(plugin, "0.1.0/bin/menard"))
    File.write!(new, "#!/bin/sh\necho \"0.2.0 $*\"\n")
    File.chmod!(new, 0o755)

    File.write!(
      Path.join(dir, "plugins/installed_plugins.json"),
      JSON.encode!(%{
        version: 2,
        plugins: %{"menard@menard" => [%{scope: "user", installPath: Path.join(plugin, named)}]}
      })
    )

    fn args ->
      {out, _status} =
        System.cmd(Path.join(plugin, "0.1.0/bin/menard"), args,
          env: [{"CLAUDE_CONFIG_DIR", dir}, {"CLAUDE_CODE_SESSION_ID", ""}],
          stderr_to_stdout: true
        )

      out
    end
  end

  @tag :tmp_dir
  test "a launcher whose install an update replaced hands run to the install Claude Code names now",
       %{tmp_dir: dir} do
    menard = updated!(dir, "0.2.0")
    assert menard.(["run", "check"]) == "0.2.0 run check\n"
  end

  # the session's server takes the update up itself, and its door names the install it started from
  @tag :tmp_dir
  test "a replaced launcher keeps every verb but run, for the session's server to answer", %{tmp_dir: dir} do
    menard = updated!(dir, "0.2.0")
    refute menard.(["outline", "a.ex"]) =~ "0.2.0"
    refute menard.(["version"]) =~ "0.2.0"
  end

  @tag :tmp_dir
  test "a launcher that is still the named install runs run itself", %{tmp_dir: dir} do
    menard = updated!(dir, "0.1.0")
    refute menard.(["run", "check"]) =~ "0.2.0"
  end

  @tag :tmp_dir
  test "a verb run right after menard's own source changed answers without the compile log", %{tmp_dir: dir} do
    file = Path.join(dir, "a.ex")
    File.write!(file, "defmodule A do\n  @limit 5_000\n\n  def go, do: @limit\nend\n")

    # nothing built: the next verb has to compile menard before it answers. The whole app dir, not
    # just its manifest — stale beams left behind get loaded and then "redefined", 43 warnings.
    fresh_build!()

    {out, 0} = System.cmd(@bin, ["attr", "get", file, "limit"], env: @fresh)
    assert out == ~s({"value":"5_000"}\n)
  end

  @tag :tmp_dir
  test "a build changed under menard between its compile and the verb leaves the answer alone", %{
    tmp_dir: dir
  } do
    # another process deleting and rebuilding _build between bin/menard's own compile and the
    # verb's mix makes the verb's mix compile again, "Generated menard app" onto stdout where the
    # answer belongs. Deterministically: a dep's build gone after the last compile is what
    # the verb's own mix rebuilt, "==> sourceror … Generated menard app" ahead of the answer.
    file = Path.join(dir, "a.ex")
    File.write!(file, "defmodule A do\n  @limit 5_000\n\n  def go, do: @limit\nend\n")
    {_, 0} = System.cmd(@bin, ["version"], env: @fresh)
    File.rm_rf!(Path.join(@root, "_build/bintest/lib/sourceror"))

    {out, 0} = System.cmd(@bin, ["attr", "get", file, "limit"], env: @fresh, stderr_to_stdout: true)
    assert out == ~s({"value":"5_000"}\n)
  end

  @tag :tmp_dir
  test "a verb reading stdin gets it, even when menard compiles first", %{tmp_dir: dir} do
    file = Path.join(dir, "z.ex")
    fresh_build!()

    {_out, 0} =
      System.cmd("sh", ["-c", "printf 'defmodule Z do\\nend\\n' | #{@bin} write #{file} -"], env: @fresh)

    assert File.read!(file) == "defmodule Z do\nend\n"
  end

  test "a verb menard does not have is refused with the list of those it has, every one" do
    # it went to `mix menard.VERB` for mix's "could not be found", and the list left out two verbs
    {out, status} =
      System.cmd(@bin, ["--frozen", "nosuch"], stderr_to_stdout: true, env: [{"MIX_ENV", "dev"}])

    assert status == 2
    assert out =~ "menard: no verb nosuch"
    [_, listed] = Regex.run(~r/\(([a-z|]+)\)/, out)

    # the tasks written by hand, and the ones made from a noun (lib/mix/tasks/menard.ex)
    written =
      for task <- Path.wildcard(Path.join(@root, "lib/mix/tasks/menard.*.ex")),
          do: task |> Path.basename(".ex") |> String.replace_prefix("menard.", "")

    made = for verbs <- Noun.modules(), noun = verbs.noun(), noun[:cli], do: noun.name
    tasks = written ++ made

    assert Enum.sort(String.split(listed, "|")) == Enum.sort(tasks)
  end

  @tag :tmp_dir
  test "a sandbox that refuses every temp file still gets the answer", %{tmp_dir: dir} do
    file = Path.join(dir, "a.ex")
    File.write!(file, "defmodule A do\n  @limit 5_000\nend\n")
    # macOS mktemp skips an unwritable TMPDIR for the per-user dir, which is what a sandbox denies
    mktemp = Path.join(dir, "mktemp")
    File.write!(mktemp, "#!/bin/sh\necho 'mktemp: mkstemp failed: Operation not permitted' >&2\nexit 1\n")
    File.chmod!(mktemp, 0o755)
    path = dir <> ":" <> System.get_env("PATH")

    {out, 0} =
      System.cmd(@bin, ["attr", "get", file, "limit"],
        env: [{"MIX_ENV", "dev"}, {"PATH", path}],
        stderr_to_stdout: true
      )

    assert out == ~s({"value":"5_000"}\n)
  end

  test "--version and -v are the version verb" do
    for flag <- ["--version", "-v"] do
      {out, 0} = System.cmd(@bin, ["--frozen", flag], env: [{"MIX_ENV", "dev"}])
      assert out =~ "menard #{Mix.Project.config()[:version]} on Elixir"
    end
  end

  test "--frozen names its version" do
    # the version came from the app spec, never loaded under --frozen, or mix.exs, not there either
    {out, 0} = System.cmd(@bin, ["--frozen", "version"], env: [{"MIX_ENV", "dev"}])
    assert out =~ "menard #{Mix.Project.config()[:version]} on Elixir"
  end

  @tag :tmp_dir
  test "--frozen runs the build of MIX_ENV (dev by default), not whichever _build globs first", %{
    tmp_dir: dir
  } do
    # a checkout with dev, docs and test builds: all three were on the code path, and the glob's
    # order picked the module. Each build's `version` here names its env.
    File.mkdir_p!(Path.join(dir, "bin"))
    File.cp!(@bin, Path.join(dir, "bin/menard"))
    File.cp!(Path.join(@root, ".tool-versions"), Path.join(dir, ".tool-versions"))

    for env <- ["dev", "docs", "test"] do
      ebin = Path.join(dir, "_build/#{env}/lib/fake/ebin")
      File.mkdir_p!(ebin)
      src = Path.join(dir, "#{env}.ex")

      File.write!(src, """
      defmodule Mix.Tasks.Menard.Version do
        def run(_argv), do: IO.puts("built for #{env}")
      end
      """)

      {_, 0} = System.cmd("elixirc", ["--ignore-module-conflict", "-o", ebin, src], stderr_to_stdout: true)
    end

    frozen = &System.cmd(Path.join(dir, "bin/menard"), ["--frozen", "version"], env: &1)
    assert {"built for dev\n", 0} = frozen.([{"MIX_ENV", nil}])
    assert {"built for test\n", 0} = frozen.([{"MIX_ENV", "test"}])
  end

  test "a build mix finds nothing to do in is not stale on the next call" do
    System.cmd(@bin, ["version"], env: [{"MIX_ENV", "dev"}])
    # same content, newer mtime: mix recompiles nothing, and must not be asked to again
    File.touch!(Path.join(@root, "lib/menard/source.ex"))
    System.cmd(@bin, ["version"], env: [{"MIX_ENV", "dev"}])

    manifest = Path.join(@root, "_build/dev/lib/menard/.mix/compile.elixir")

    newer =
      for f <- Path.wildcard(Path.join(@root, "lib/**/*.ex")),
          File.stat!(f).mtime > File.stat!(manifest).mtime,
          do: f

    assert newer == []
  end

  @tag skip:
         !(System.find_executable("mise") && Enum.all?(@caller, &File.dir?/1)) &&
           "needs mise with elixir 1.19.4-otp-27 and erlang 27.3.4.2 installed"
  test "runs on menard's own pinned toolchain, whatever the caller's PATH puts first" do
    path = Enum.join(@caller ++ [System.get_env("PATH")], ":")
    {out, 0} = System.cmd(@bin, ["version"], env: [{"PATH", path}, {"MIX_ENV", "dev"}])
    assert out =~ "on Elixir 1.20.4 / OTP 29"
  end
end
