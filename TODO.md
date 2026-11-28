# TODO

Found and not yet fixed. Fix it, or write it here, never just "noted". Delete a line when its
commit lands.


- In a whole suite held to one core (`systemd-run --user --scope -p CPUQuota=100%`, 2026-11-27),
  identity_test's move.ex stmt check took 384 s and passed under its then 300 s `@moduletag
  timeout`. ExUnit's timeout does fire under that cap (16 spinning tests at 2 s, all stopped), so
  something let this one finish: maybe `Process.info(pid, :current_stacktrace)` in ExUnit's runner
  waiting on a test process that was not handling signals. Unverified.
- The door answers only its own checkout's `bin/menard`, so `~/projects/menard/bin/menard` from
  another project boots a VM on every call: 2 s idle against 30 ms for the plugin's `menard`
  (bench, 2026-11-17), and 264 of 292 CLI edits outside this repo since 11-11 were written that
  way, at an 11 s median against 3 s. The operator's instructions named that path, and name bare
  `menard` since; what is left is whether the launcher should hand a verb to the installed
  plugin's `bin/menard` when its version is the checkout's.
- `clause insert_after` then `clause delete` does not give the file back when the clause is glued to what follows (a comment or the next clause with no blank line between): the insert adds a blank line above its code and delete cannot tell it from one that was there. The identity oracle (`:insert_delete`) skips those clauses; `lib/menard/hook.ex` `path_mark/1` is one. A function moved out and back lands where its module's rule puts it, so `:move_back` compares the file without the function, and the function's own lines, each byte for byte.
