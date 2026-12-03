# `run judge`: a flake or a break, by proof

After a red (or flaky) `run test` or `run check` in a checkout, `run judge` takes that run's failed
tests, and those that failed and passed again on the run's own rerun, and runs each alone `--runs N`
times (default 10, the red run's seed first, then seeds 1, 2, …). Only the failed tests run: seconds,
not a suite. At most 10 tests are judged; the rest are named in `unjudged`, each `{at, why}`. Only mix
tests are judged. A failure of the last run that is not one (a Zig build, an e2e step, a compile
error) is named in `unjudged` with its `kind` and why, and when the last run failed nothing else the
judge refuses, naming them. A Zig test and an e2e step are not judged yet: Zig's `-Dtest-filter` and
e2e's `--only` could be, and are not built.

The answer is one JSON line, a contract for whoever decides between a send-back and a quarantine:

```json
{"ok": false, "v": 1, "runs": 10, "broken": 1, "flaky": 1, "unreproduced": 0,
 "judged": [
   {"name": "…", "at": "test/a_test.exs:12", "verdict": "broken",  "runs": 10, "passes": 0, "message": "…"},
   {"name": "…", "at": "test/b_test.exs:7",  "verdict": "flaky",   "runs": 10, "passes": 7, "seed": 3, "message": "…"},
   {"name": "…", "at": "test/c_test.exs:5",  "verdict": "flaky",   "runs": 10, "passes": 10,
    "order": ["test/a_test.exs", "test/c_test.exs"], "message": "…"},
   {"name": "…", "at": "test/d_test.exs:9",  "verdict": "unreproduced", "runs": 10, "passes": 10}]}
```

`ok` is always false: a judged test was red, and no verdict is green. Per test, `verdict` is:

- `broken`: it failed every run alone. `message` is the first failure's.
- `flaky`: it passed some runs alone (`passes` of `runs`, `seed` a failing one, `message` that
  failure's), or it passed every run alone and failed when run with the files that finished before
  it in the red run, at the red seed (`order`, those files: an approximation of the red order, not a
  replay, since ExUnit shuffles a smaller set of modules differently), or only under load
  (`under_load: true`; not tried where `timeout` is not on the PATH).
- `unreproduced`: it passed alone, beside its predecessors and under load. It is its own answer,
  never green: the red run did fail it.
- a run where the test did not run (a compile error, a refusal) is not counted: `runs` is the runs
  that ran, `unrun` how many did not. If none ran, the test is `unreproduced`, the reason in `message`.

The seeds are the red run's, then 1, 2, … without it, so no seed runs twice.

After `run check` the order of the red run is not known, so the order step runs only the test's own
file; after `run test` it is the files that finished before the test, in order.

"Last run" is the last `test` or `check` in the checkout: a later green run, or a red one that failed
no test, makes the judge refuse (`{"ok": false, "failures": [{"kind": "judge", …}]}`).
