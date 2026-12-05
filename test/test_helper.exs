# :corpus is the hex corpus benchmark: it fetches, and takes minutes (`mise run bench:identity`)
# Half the cores' worth of cases, and four schedulers for every VM a test starts: at the default,
# forty cases each booting a host mix with a scheduler per core pegged the machine and ran single
# tests past their timeout, and finished no sooner (374 s against 397 s, 1 timeout against 0)
# :expert_index waits on a real language server's index, which the suite's own load starves:
# `mix precommit` runs it alone after
# a branch's suite leaves out the tiers whose code it did not change (Menard.Test.Tiers), and the
# files babylon's own stage ran green on this tree just before: both are in ExUnit's "Excluding" line
tiers =
  for tier <- Menard.Test.Tiers.skipped_here(Path.expand("..", __DIR__), System.argv()), do: {:tier, tier}

ran = for file <- String.split(System.get_env("BABYLON_OWN_GREEN", "")), do: {:file, Path.expand(file)}

ExUnit.start(
  exclude: [:corpus, :expert_index] ++ tiers ++ ran,
  max_cases: max(div(System.schedulers_online(), 2), 2),
  formatters: [ExUnit.CLIFormatter, Menard.Test.Slowest]
)

# the suite's runs stay out of the machine's job pool: they would queue behind other sessions and
# time out, or reply with a `waited_s` the assertions do not mean (Menard.RunSlotTest opts back in)
System.put_env("MENARD_NO_SLOT", "1")
# the tests' mise runs read no tool list of the machine: a tool of ~/.config/mise/config.toml being
# installed by another session (mise waits on its lock) held tests that run mise in a tmp dir
# (MISE_GLOBAL_CONFIG_FILE alone leaves that file read as a non-global config, with a warning)
empty_mise = Path.join(System.tmp_dir!(), "menard-test-mise-#{System.pid()}")
File.mkdir_p!(empty_mise)
File.write!(Path.join(empty_mise, "config.toml"), "")
System.put_env("MISE_CONFIG_DIR", empty_mise)
System.put_env("MISE_GLOBAL_CONFIG_FILE", Path.join(empty_mise, "config.toml"))
ExUnit.after_suite(fn _ -> File.rm_rf(empty_mise) end)
# --flaky's loaded runs and the judge's loaded attempt spin a busy loop per core: in the suite, one
System.put_env("MENARD_LOAD_CAP", "1")
# a test's VM takes four schedulers (above), none spinning idle for work: in a VM that lives a
# second or two that spinning was a third of its CPU, and the suite starts hundreds of them
System.put_env(
  "ERL_FLAGS",
  String.trim("+S 4 +sbwt none +sbwtdcpu none +sbwtdio none " <> (System.get_env("ERL_FLAGS") || ""))
)

# the bin tests run the dev build (`--frozen`) and copy it, so it is made current before any runs: a
# fresh clone has none, and one older than the source (CI's cached _build) was rebuilt mid-suite by
# whichever test ran it plain first, under the copies the others were taking
root = Path.expand("..", __DIR__)
{_, 0} = System.cmd("mix", ["compile"], cd: root, env: [{"MIX_ENV", "dev"}], stderr_to_stdout: true)

# this VM runs in a Claude Code session: a bin/menard a test starts would find the session's own
# hooks server by this id (Menard.Door) and run the installed plugin's build, not this tree's
System.delete_env("CLAUDE_CODE_SESSION_ID")
# and by its env file, which every SessionStart a test sends would append menard's PATH line to
System.delete_env("CLAUDE_ENV_FILE")

# no test reaches the machine's babylon (the gate's checkout is a ticket's worktree, where a
# handed-over run registers with it); tests that exercise babylon put their own fake first on PATH
fake_babylon = Path.join(System.tmp_dir!(), "menard-test-babylon-#{System.pid()}")
File.mkdir_p!(fake_babylon)
File.write!(Path.join(fake_babylon, "babylon"), "#!/bin/sh\nexit 1\n")
File.chmod!(Path.join(fake_babylon, "babylon"), 0o755)
System.put_env("PATH", fake_babylon <> ":" <> System.get_env("PATH"))
ExUnit.after_suite(fn _ -> File.rm_rf(fake_babylon) end)

# A verb given no root works where its caller stood, and for this VM that was this checkout: a
# test that lost its root renamed through lib/. Where a test names no directory, an empty one.
nowhere = Path.join(System.tmp_dir!(), "menard-test-nowhere-#{System.pid()}")
File.mkdir_p!(nowhere)
System.put_env("MENARD_CWD", nowhere)
ExUnit.after_suite(fn _ -> File.rm_rf(nowhere) end)

# the versions the verbs hand out and the formatters' cached deps go to this run's own directory:
# async tests wrote into, and pruned, the cache the live sessions on this machine read
cache = Path.join(System.tmp_dir!(), "menard-test-cache-#{System.pid()}")
Application.put_env(:menard, :cache_dir, cache)
ExUnit.after_suite(fn _ -> File.rm_rf(cache) end)

# and no session's line goes to the machine's sessions directory, which arena reads: none at all
Application.put_env(:menard, :pulse_dir, Path.join(nowhere, "no-sessions"))

# and its run logs: a session start's sweep reads this run's, not every live session's
logs = Path.join(System.tmp_dir!(), "menard-test-logs-#{System.pid()}")
Application.put_env(:menard, :log_dir, logs)
ExUnit.after_suite(fn _ -> File.rm_rf(logs) end)
