# `run judge`: a flake or a break, by proof

After a red (or flaky) `run test` or `run check` in a checkout, `run judge` takes that run's failed
tests, and those that failed and passed again on the run's own rerun, and runs each alone `--runs N`
times (default 10, the red run's seed first, then seeds 1, 2, …). Only the failed tests run: seconds,
not a suite. At most 10 tests are judged; the rest are named in `unjudged`. A mix project only: a Zig
test or an e2e step is not judged yet, and the reply says so.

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
  failure's), or it passed every run alone and failed beside the files that ran before it in the red
  run at the red seed (`order`, those files), or only under load (`under_load: true`).
- `unreproduced`: it passed alone, beside its predecessors and under load. It is its own answer,
  never green: the red run did fail it.
- a test that did not run at all (a compile error, a refusal) is `unreproduced` with the reason in
  `message`.

After `run check` the order of the red run is not known, so the order step runs only the test's own
file; after `run test` it is the files that finished before the test, in order.

A refusal is `{"ok": false, "failures": [{"kind": "judge", …}]}`: no red run in this checkout, or a
project that is not a mix project.
