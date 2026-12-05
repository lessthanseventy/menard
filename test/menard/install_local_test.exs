defmodule Menard.InstallLocalTest do
  # scripts/install-local.sh against a stub repo whose bin/menard stands in for the build
  use ExUnit.Case, async: true

  @moduletag tier: :launcher

  @script Path.expand("../../scripts/install-local.sh", __DIR__)

  defp setup_repo(dir, build) do
    repo = Path.join(dir, "repo")
    File.mkdir_p!(Path.join(repo, "scripts"))
    File.mkdir_p!(Path.join(repo, "bin"))
    File.cp!(@script, Path.join(repo, "scripts/install-local.sh"))
    File.write!(Path.join(repo, "mix.exs"), "  @version \"1.2.3\"\n")
    File.write!(Path.join(repo, "bin/menard"), "#!/usr/bin/env bash\n#{build}\n")
    File.chmod!(Path.join(repo, "bin/menard"), 0o755)

    for args <- [
          ["init", "-q"],
          ["add", "-A"],
          ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "x"]
        ] do
      {_, 0} = System.cmd("git", args, cd: repo)
    end

    cfg = Path.join(dir, "cfg")
    File.mkdir_p!(Path.join(cfg, "plugins"))

    File.write!(
      Path.join(cfg, "plugins/installed_plugins.json"),
      ~s({"plugins":{"menard@menard":[{"installPath":"/old","version":"0"}]}})
    )

    {repo, cfg}
  end

  defp install(repo, cfg) do
    System.cmd(Path.join(repo, "scripts/install-local.sh"), [],
      env: [{"CLAUDE_CONFIG_DIR", cfg}],
      stderr_to_stdout: true
    )
  end

  defp dest(cfg), do: Path.wildcard(Path.join(cfg, "plugins/cache/menard/menard/1.2.3-dev.*")) |> List.first()

  @tag :tmp_dir
  test "a build that fails leaves no copy and the registry as it was", %{tmp_dir: dir} do
    {repo, cfg} = setup_repo(dir, "exit 1")
    registry = Path.join(cfg, "plugins/installed_plugins.json")
    before = File.read!(registry)

    assert {_, 1} = install(repo, cfg)
    assert dest(cfg) == nil
    assert File.read!(registry) == before
  end

  @tag :tmp_dir
  test "a directory the build never finished is built again, not installed", %{tmp_dir: dir} do
    {repo, cfg} = setup_repo(dir, "touch built-here")
    {sha, 0} = System.cmd("git", ["rev-parse", "--short=7", "HEAD"], cd: repo)
    half = Path.join(cfg, "plugins/cache/menard/menard/1.2.3-dev.#{String.trim(sha)}")
    File.mkdir_p!(half)

    assert {out, 0} = install(repo, cfg)
    assert out =~ "is installed"
    assert File.exists?(Path.join(half, "built-here"))
    assert File.exists?(Path.join(half, ".install-complete"))
  end
end
