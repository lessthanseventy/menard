# Gate timing

Medians of 3 rounds, each stage of `scripts/gate.sh`, from `scripts/gate-times.sh 3` on a shared 8-core
laptop at load 17-25 (other sessions running), 2026-12-02. Seconds.

| Stage | Median |
|---|---|
| format, compile, credo, docs, shellcheck | 1.1, 0.9, 4.5, 2.6, 0.8 |
| expert index test, pi bun suite | 4.7, 0.0 |
| `mix test`, every identity edit (`MENARD_IDENTITY=full`) | 947 |
| `mix test`, a quarter of the identity edits (the default) | 831 |

The suite is all of the gate; the other stages together are under 15 s, so nothing there is worth cutting.

Slowest modules, summed test time over the 3 rounds' median (a module's tests overlap other modules'):

| Module | Full | Sampled |
|---|---|---|
| identity_test (547 tests) | 261 | 97 |
| hooks_test | 50 | 55 |
| run_host_test | 49 | 49 |
| run_test | 45 | 48 |
| mcp_replaced_test (5 tests) | 43 | 62 |

The identity corpus is the one module that scales with a number we choose, so it is the cut: a run
takes every 4th edit, offset by the run's seed. The wall-clock saving (about 115 s of 947 s) is smaller
than the module's (164 s) because the rest of the suite runs beside it and the machine was loaded.
What is left is many 40-60 s modules that boot real servers; none stands out from the others, and
they are open for a ticket of their own.

2026-12-03: every 4th edit still gave a big file hundreds (move.ex's move-and-back alone 27 s), and
the cost of an edit grows with its file. A run now takes at most 8 edits of each check per file,
spread over it and offset by the seed, and a file's six checks are one test. identity_test alone,
seed 2, same machine: 661 tests, 155 s summed, before; 111 tests, 76 s summed, after.

2026-12-04: at most 8 edits still cost 242 s of CPU per gate run, 15% of the suite (the suite's
CPU read from its own systemd scope, which load does not move). The gate now takes at most 2; every
edit is still taken over successive seeds and at release (`MENARD_IDENTITY=full`).

2026-12-05: a gate's wall time is the suite's CPU (about 1,100 s) over the cores the gate gets:
238.6 s on a quiet machine (4.6 cores), 600-750 s beside two other gates and a dozen sessions
(1.5-1.8 cores). Nothing waits on a lock or a pool, so only less CPU makes a loaded gate shorter.
Three cuts, none of which a session can show by a run of its own (the next gates' logs do):

- **Tiers** (`test/support/tiers.ex`). Three groups of tests against real processes each guard one
  part of menard: the launcher and install tests (about 200 s of CPU), the zig runner's (113 s), the
  flaky hunt, judge and flake tests (about 137 s). A branch's suite leaves a tier out when no file
  it changed is on the tier's paths; main, a release, CI and a run that names its test files run
  them all. A change outside a tier's paths that breaks it shows on the next run that includes
  the tier, not on its own gate: that is the trade, and the identity corpus stays in every gate.
- **The own stage's files** are not run a second time by the full check, once babylon names them
  in `BABYLON_OWN_GREEN` (they were 95-412 s of a 520-1,050 s gate).
- **The suite ends its output with its slowest modules and tests**, so a gate's log answers "where
  did the time go" without a serial run by hand.
