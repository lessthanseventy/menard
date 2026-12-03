defmodule Menard.HostToolchainTest do
  # MISE_GLOBAL_CONFIG_FILE is process-wide, so not async.
  use ExUnit.Case, async: false

  # Off the repo, whose own .tool-versions would pin every dir under it
  setup do
    dir =
      Path.join(System.tmp_dir!(), "menard-toolchain-#{System.pid()}-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)

    # trusted by env, not `mise trust`: that writes the user's state dir, which a gate's sandbox lacks
    previous = System.get_env("MISE_TRUSTED_CONFIG_PATHS")
    System.put_env("MISE_TRUSTED_CONFIG_PATHS", dir)

    on_exit(fn ->
      if previous,
        do: System.put_env("MISE_TRUSTED_CONFIG_PATHS", previous),
        else: System.delete_env("MISE_TRUSTED_CONFIG_PATHS")

      File.rm_rf!(dir)
    end)

    {:ok, dir: dir}
  end

  @other if System.version() =~ "1.20", do: {"1.19.4-otp-27", "27.3.4.2"}, else: {"1.20.4-otp-29", "29.0.6"}
  @tag skip:
         !(System.find_executable("mise") &&
             File.dir?(Path.expand("~/.local/share/mise/installs/elixir/#{elem(@other, 0)}"))) &&
           "needs mise with elixir #{elem(@other, 0)} installed"
  test "a host that pins nothing runs the mix on PATH, not mise's global default", %{dir: dir} do
    # the agent's own `mix` is PATH's and menard's would be mise's global: each would rebuild every
    # dep the other had built
    {other, erlang} = @other

    # beside the host, not above it: a config above it is the host's own pin
    global = Path.join([dir, "global", "config.toml"])
    File.mkdir_p!(Path.dirname(global))
    File.write!(global, "[tools]\nelixir = \"#{other}\"\nerlang = \"#{erlang}\"\n")
    previous = System.get_env("MISE_GLOBAL_CONFIG_FILE")
    System.put_env("MISE_GLOBAL_CONFIG_FILE", global)

    try do
      host = Path.join(dir, "host")
      File.mkdir_p!(host)
      {path_mix, 0} = System.cmd("mix", ["--version"], cd: host)
      {out, 0} = Menard.host_mix(host, ["--version"])
      assert out =~ path_mix |> String.split("\n") |> Enum.find(&(&1 =~ "Mix "))
    after
      if previous,
        do: System.put_env("MISE_GLOBAL_CONFIG_FILE", previous),
        else: System.delete_env("MISE_GLOBAL_CONFIG_FILE")
    end
  end

  @tag skip: !System.find_executable("mise") && "needs mise"
  test "a global tool that is not installed is not in the host mix's output", %{dir: dir} do
    # `mise exec` warns "missing: zig@…" on stderr, which the run merges into the output a caller reads
    global = Path.join([dir, "global", "config.toml"])
    File.mkdir_p!(Path.dirname(global))
    File.write!(global, "[tools]\nzig = \"0.0.1-not-installed\"\n")
    host = Path.join(dir, "host")
    File.mkdir_p!(host)
    File.cp!(Path.join(File.cwd!(), ".tool-versions"), Path.join(host, ".tool-versions"))
    previous = System.get_env("MISE_GLOBAL_CONFIG_FILE")
    System.put_env("MISE_GLOBAL_CONFIG_FILE", global)

    try do
      # through `mise exec`, or the refute below holds of a run mise never touched
      assert {["env" | _], ""} = Menard.host_argv(host, ["mix"])
      {out, status} = Menard.host_mix(host, ["--version"])
      assert status == 0, out
      refute out =~ "missing"
    after
      if previous,
        do: System.put_env("MISE_GLOBAL_CONFIG_FILE", previous),
        else: System.delete_env("MISE_GLOBAL_CONFIG_FILE")
    end
  end

  @tag skip: !System.find_executable("mise") && "needs mise"
  test "a host config mise does not load is refused, not a run on menard's toolchain", %{dir: dir} do
    # a mix run on menard's OTP under a mise.toml pinning another would recompile the project's
    # _build; mise lists no pin for it. There is a right toolchain, a `mise trust` away: a run on the
    # wrong one is never the one wanted
    config = Path.join(dir, "mise.toml")
    File.write!(config, "[tools]\nerlang = \"29.0.6\"\nelixir = \"1.20.4-otp-29\"\n")
    server = Path.join(dir, "server")
    File.mkdir_p!(server)
    System.put_env("MISE_IGNORED_CONFIG_PATHS", config)

    try do
      assert {:refused, why} = Menard.host_argv(server, ["mix", "test"])
      assert why =~ config
      assert why =~ "mise trust #{config}"

      # nothing runs: no mix printed its version
      assert {out, 1} = Menard.host_mix(server, ["--version"])
      assert out =~ "mise trust #{config}"
      refute out =~ "Mix "
    after
      System.delete_env("MISE_IGNORED_CONFIG_PATHS")
    end
  end

  @tag skip: !File.exists?("/proc/self/fd/2") && "needs /proc"
  test "mise's probe of the host's pins does not write on the caller's stderr", %{dir: dir} do
    # a mise that cannot parse a config says so on stderr, which is the CLI caller's terminal or
    # the MCP server's log, and the verb's own reply carries the reason already
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    fake = Path.join(bin, "mise")
    File.write!(fake, "#!/bin/sh\nreadlink /proc/$$/fd/2 >>\"#{dir}/stderr\"\nexit 1\n")
    File.chmod!(fake, 0o755)
    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)

    try do
      host = Path.join(dir, "host")
      File.mkdir_p!(host)
      Menard.host_argv(host, ["mix", "test"])
      assert [probe | _] = dir |> Path.join("stderr") |> File.read!() |> String.split("\n", trim: true)
      assert probe == "/dev/null"
    after
      System.put_env("PATH", path)
    end
  end

  @tag skip: !System.find_executable("mise") && "needs mise"
  test "a host whose mise refuses to run: the reply carries mise's own reason", %{dir: dir} do
    # the reply must not end in mise's "Version: …" and "Run with --verbose" lines, but in the one
    # that says why. A config mise cannot parse it refuses, the reason in a `×` line above a drawing
    # of the file
    File.write!(Path.join(dir, "mise.toml"), "[tools\nerlang = \"27\"\n")
    File.write!(Path.join(dir, "mix.exs"), "defmodule T.MixProject do\n  use Mix.Project\nend\n")
    File.write!(Path.join(dir, ".formatter.exs"), "[inputs: [\"*.ex\"]]")
    file = Path.join(dir, "t.ex")
    File.write!(file, "defmodule T do\nend\n")

    assert {:error, message} = Menard.format(file, cache: Path.join(dir, "cache"))
    assert message =~ "Invalid TOML in config file"
    refute message =~ "╰"
  end

  @zig_version Path.wildcard(Path.expand("~/.local/share/mise/installs/zig/*"))
               |> List.first()
               |> then(&(&1 && Path.basename(&1)))

  @tag skip:
         (!System.find_executable("mise") && "needs mise") || (!@zig_version && "needs a mise-installed zig")
  test "a host that pins a tool of its own, zig, runs in the env its mise.toml sets", %{dir: dir} do
    # a zig compile outside it used the shared ~/.cache/zig that the host's ZIG_GLOBAL_CACHE_DIR
    # keeps off, and two compiles locking its manifests waited on each other for ever
    File.write!(
      Path.join(dir, "mise.toml"),
      "[tools]\nzig = \"#{@zig_version}\"\n\n[env]\nMENARD_PROBE = \"from-mise\"\n"
    )

    assert {out, 0} = Menard.host_cmd(dir, ["sh", "-c", "echo $MENARD_PROBE"])
    assert out =~ "from-mise"
  end

  @tag skip:
         (!System.find_executable("mise") && "needs mise") || (!@zig_version && "needs a mise-installed zig")
  test "a tool the global config pins and is not installed is not installed under a host's run", %{dir: dir} do
    # `mise exec` installs every missing tool of the merged config, the global one's too: a global
    # Erlang bumped is a kerl build in the middle of a host's format, and one that cannot be
    # fetched fails the run before the command starts
    File.write!(Path.join(dir, "mise.toml"), "[tools]\nzig = \"#{@zig_version}\"\n")
    global = Path.join([dir, "global", "config.toml"])
    File.mkdir_p!(Path.dirname(global))
    File.write!(global, "[tools]\ngo = \"0.0.99\"\n")
    previous = System.get_env("MISE_GLOBAL_CONFIG_FILE")
    System.put_env("MISE_GLOBAL_CONFIG_FILE", global)

    try do
      assert {out, 0} = Menard.host_cmd(dir, ["sh", "-c", "echo ran"])
      assert out =~ "ran"
    after
      if previous,
        do: System.put_env("MISE_GLOBAL_CONFIG_FILE", previous),
        else: System.delete_env("MISE_GLOBAL_CONFIG_FILE")
    end
  end
end
