# What belongs in menard

Status: direction, agreed in outline 2026-09-25. Andrew: "a swiss army knife for elixir dev …
minimal in most things, maximal in mcp servers and tech."

## The rule for a verb

A verb earns its place by adding something over running `mix X` directly:

- **a structured answer** instead of output an agent greps (`run test`'s failures, with their source),
- **a guard** against a trap that fails silently (`clause move` carries the `@doc`; `visibility` flips
  every clause),
- **working while the host is broken** (menard's formatter, when deps don't resolve or `mix.exs`
  doesn't parse).

A thin wrapper over one mix task adds surface and nothing else. That's why `inspect` and
`diagnostics` were cut.

## Shape

- **One tool per noun, verbs inside** (`deps add|upgrade|doctor`, `clause replace|…`). Agents pick
  worse from fifty MCP tools than from twelve; grow actions, not tools.
- **One reply for every verb**: what changed, what ran, what it found (`docs/live.md`). That's what
  makes thirty verbs one tool instead of a bag of scripts.
- **Similar things look similar.** Every `run` verb answers `failures` in one shape (`kind`,
  `message`, `at`), whether a test failed, the compiler warned or a file isn't formatted; a reader
  never learns which verb it asked to find out why.
- **Portable across Elixir repos.** A repo's own glue stays in its mise tasks; menard is what
  travels.

## Other languages: the write's safety net, not the AST

`edit` never cared what it edits, and agents use it on Nix and shell. What travels to those files
is what a write does around the edit, one table per extension (`Menard.Lang`): a parse check that
refuses, linters on the lines changed. Nix, Bash, Lua, Zig and TypeScript, because they are what the operator's own
repos hold; a script with no extension goes by its shebang. `run` and `then` in a repo with no `mix.exs` run its mise task of that
name, or `zig build` where there is a `build.zig` and no such task, its failures read as mix's are. `rename`, `clause` and the other AST verbs stay Elixir's: they are years of edge cases, and
a language server covers much of it elsewhere. A language earns a row from a pain already hit;
Lua's is ahead of that, on the operator's say, with one `luac` error in 2,957 transcripts. Zig's
is a game's edits made blind, with the build the first to say a brace was dropped. TypeScript's
is the operator's own, and biome takes JavaScript with it: one tool, the same pain. GDScript's is
870 edits in the transcripts read on 2026-11-17 with 35 `SCRIPT ERROR`s in what ran after, more
edits than any language but Elixir and TypeScript; zsh, TOML and JSON came with it, each edited
by the dozen and each one tool the operator's machines already hold. Python, Go and Rust are
ahead of any pain here, on the operator's say: they are what someone else's repo holds, and each
is one formatter that refuses what does not parse (ruff, gofmt, rustfmt); YAML and C# the same
(yamlfmt, csharpier), C#'s 25 edits being a Unity project's scripts.

`run` is where menard reaches past Elixir on purpose (2026-11-28, kept over a runner of its own):
any repo's build, test and e2e answer in the one `failures` shape, with the same guards, a
compiler left running reaped and a wait on a stuck cache lock ended with its holder named. Its
process-group handling is the formatter's too, so a second tool would copy it and its reply. The
AST verbs stay Elixir's; a language's run earns its parser from a repo that runs through menard.

A formatter leaves alone a file not already in its style at HEAD: a repo may hold no
`nixfmt`-style Nix, and one line's edit must not rewrite a whole file. A tool that is not installed is skipped,
and said: `skipped` in a verb's reply, once a session from the hook. A shell command's writes are
covered by name; a script with no extension that a shell command wrote is not, being no `find` away.

## The interpreter refusal steers; it does not guard

It names python, perl, ruby and node where a command starts, to send an agent to menard and Elixir
one-liners. Measured over every Bash call in the session transcripts (2026-11-28): about 400 ran
an interpreter directly (python3 309, perl 85, node 20) and were refused; none went on to a
bypass. A wrapped one (`bash -c 'python3 …'`, `xargs python3`, `find -exec`, `uv run`, a shebang
script) is in no transcript. So the gaps stay open and are out of scope: closing
one is code for an agent that is not there. `lua`, `bun` and `deno` stay off the list too: `bun` runs
the tests and scripts of the repos that use it. If a transcript ever shows a bypass, that is the
evidence to close it.

## Candidates, each from a pain already hit

| verb | the pain |
|---|---|
| `deps add\|upgrade` | a dep edited into `mix.exs` by hand, then `deps.get`, then a compile read by eye. As one verb: AST-aware edit, fetch, lock diff, compile result |
| `deps doctor` | a `_build` from another toolchain (1.19 vs 1.20, OTP 27 vs 29), deps stale or unfetched: menard knows the host toolchain now, so it can say so and offer the clean rebuild |
| `check` on touched lines | credo and dialyzer as data, filtered to the lines an edit changed |
| `xref` | callers and the dependency graph as data (was `inspect callers`, cut for being a bare wrapper; comes back only with structure) |
| `find` with the enclosing function | every eval trace starts with `grep`, then a Read to see which function each hit sits in: a hit that carries its `name_arity` and head saves that Read, which grep cannot |
| a signature change across its callers | change-signature took haiku 26 turns in every round, one call per call site, and a haiku that had to do it by hand made the new argument optional to dodge 13 callers: the def and every call site in one call is what an AST can do and `sed` cannot |

## What the evals taught (2026-09-25, bench1-4, long1-2)

- **Agents learn menard from its refusals and its tool descriptions, not from the skill**, which was
  loaded in a handful of runs. The gains came from taking the agent's first guess (a label where
  a head goes, `attr replace`, a whole clause handed to `replace`) and from refusals that say what
  to do instead. A new verb is judged by what an agent reaches for first.
- **The dangerous bugs are the ones that still parse.** A range one column short put an insert
  inside a string; a `@doc` nested in a function body; a test inside a test. The parse check
  cannot see them, so every verb that places code needs a test that the result says what was meant.
- **grep and sed are hard to beat on cost.** A capable model edits with them in a few turns;
  menard's per-call tools cost a turn per edit site and ~5-9k tokens of schema on every call. Its
  wins were clean output (formatted, the project's plugins applied) and structural edits (a rename
  across files). Whether the clean output needs the tools at all is what arm H measures.
- **One run per cell cannot judge a model at length**: the same long session went 1/6 then 6/6.

## Count

Someone will ask. Nouns (`lib/mix/tasks/`) by release, and what moved:

| release | nouns | change |
|---|---|---|
| 0.1.0 | 15 | |
| 0.2.0 | 13 | `inspect`, `diagnostics` cut: bare wrappers |
| 0.3.0 | 15 | `guard` (what any harness's hook calls), `version`: plumbing, not edits |
| 0.4.0 | 15 | no new noun; `deps add\|upgrade` and `module replace` are new subverbs |
| next | +1 | `git`: `diff` by function, `conflicts`, `resolve`, `chain` |

The `git` noun came from one session's loops over a stack of branches (#2963, rebasing #2806's):
conflict hunks read by eye in marker text, each resolved by a hand-made `edit`, `--continue`, and the
next conflict, then a diff read line by line to see which function a rebase had really changed. It
answers each hunk with the function it sits in and resolves by number. The hook points at it when
a `git rebase`, `merge`, `cherry-pick`, `pull` or `am` stops on conflicts: a note, never a refusal.

`deps add` earned its place from the guard itself: `mix.exs` holds a `defmodule`, so a raw edit
to the deps list is blocked, and something had to make that edit.
