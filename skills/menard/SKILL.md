---
name: menard
description: menard's AST-aware Elixir tools — which fits which change, and the traps no error message explains. Use for a rename across files, finding who calls a function, reading one function of a big module, or moving one between modules with what it needs.
---

# Editing Elixir with menard

Every Elixir change goes through menard, in Claude Code too: `edit` for a text replacement (one
file or many, each text found exactly once or nothing written, `then` a compile or the tests),
and the AST tools for what a text edit does badly: a rename across files (`rename`), who calls
what (`find`), one function of a big module (`clause get`), a function moved with its docs
(`clause move`). Each parses the file, changes the tree, formats with the project's formatter and
parse-checks what it writes. Claude Code's `Edit` and `Write` are for what menard does not cover
(TypeScript, Lua, Nix, Markdown): on an `.ex` or `.exs` file, in the project or a sibling checkout,
they are **refused** for `edit`, a new file too (an empty `old` makes it). Under pi's guard an
`Edit` or `Write` on a module is blocked.

Left to `Edit` and `Write`: `_build/`, `deps/`, `mix.lock`, `.heex`, and an `.ex` that is no
Elixir (an EEx template under `priv/templates`, which `edit` would refuse as not parseable).

## Calling a tool

- **Claude Code**: MCP tools `mcp__plugin_menard_menard__<tool>`,
  verb as an argument.
- **pi**: `mcp({ tool: "menard__<tool>", args: {…} })`, the same arguments.
- **CLI**, where there is no MCP: `menard <tool> <verb> FILE …`, the same fields in order; a
  wrong call prints the usage. CODE full of quotes goes on stdin: `-` in its place, or `--stdin`
  with the launcher. In Claude Code the session's PATH starts with the plugin's `bin/`, so a bare
  `menard` is the plugin's; anywhere else run it by its path (`<the plugin's directory>/bin/menard`,
  as menard's own messages name it), since a bare `menard` is whichever one the PATH holds first.

A relative `file` is from the shell's directory (a `cd` carries to the next call), which in an MCP
call is the project's root.

## Which tool

A big file: `outline {file}` instead of reading it — every module, and every clause's
`name_arity`, `head`, lines and doc, in far fewer tokens — then `clause {verb: "get", file,
name_arity}` for the one function you need; with a `file:line` from a failure or a stack trace,
`clause {verb: "get", file: "lib/a.ex:142"}` is the function around that line, no outline first. A
file you have already Read needs no outline: its heads are in what you read. A test file's outline
lists its tests and describes with their lines, and `where
FILE:LINE` names the test a line (a failure's, a grep hit's) sits in. A `.zig` file's outline is
its top-level fns, tests, consts and structs with their lines, and `clause get FILE.zig NAME` (a test
as `test "its name"`, or `FILE.zig:LINE`) reads one. Then match the SHAPE of the change, not its size:

| changing | call |
|---|---|
| text, in several places or several files | `edit {edits: [{file, old, new}, …], then?: "test"}`: ONE call, where you would write a script |
| what a function does | `clause {verb: "replace", file, name_arity, head, code: BODY}` |
| its head, args or guard | `clause {verb: "rewrite", …, code: "def …"}` |
| one expression inside it | `stmt {verb: "replace", file, name_arity, head, match, code}` |
| a new function | `clause {verb: "insert_at", file, module, code}`; a new clause of one: `insert_after` its sibling |
| a clause's existence | `clause {verb: "delete" \| "insert_before", …}` |
| a whole function | `clause {verb: "delete", file, name_arity}`, no `head`: every clause; the reply's `left` is each call still to fix |
| public or private | `clause {verb: "visibility", file, name_arity, visibility}`: every clause at once |
| which file a function lives in | `clause {verb: "move", file, name_arity: ["a/1", "b/2", …], to, as?, moduledoc?, delegate: true}`; private helpers into test/support: `public: true` |
| one module into several | `clause {verb: "split", file, plan: [{to, functions: ["a/1", …], as?, moduledoc?}, …]}`: the WHOLE split in one call |
| a file of several modules into a file each | `module {verb: "split", file}`: every module to the file its name names, as written; the one the file is named for stays |
| a function's `@spec` | `clause {verb: "spec", file, name_arity, code: SIGNATURE}`; no `code` removes it |
| a module attribute | `attr {verb: "get" \| "set" \| "delete", file, name, value}` |
| a test, describe, schema | `block {verb: "add" \| "replace" \| "delete" \| "relabel", file, name: "test", label, code, in?, args?, tag?}`; `replace` with a whole test under `@tag` lines sets its tags |
| tests into another test file | `block {verb: "move", file, label: ["a", …], to, as?, in?}`: tests of one describe with `in: "its label"` (they land in a describe of that label, with its setups); their @tags, the helpers only they call, the attributes and aliases they use go too; a new file gets the `use` and `setup`. A helper a staying test calls is refused: put it in test/support |
| an alias/import/use/require, a `doctest` | `directive {verb: "add" \| "replace" \| "remove", file, kind, target}` |
| one whole module of several | `module {verb: "replace", file, module, code}` |
| a `@doc` or a `#` comment | `edit`: a string and a comment are prose, replaced as text |
| a name, everywhere | `rename {old, new, files: ["lib/**/*.ex", "test/**/*.exs"]}` |
| who calls what | `find {kind: "calls" \| "defs" \| "aliases", target, files}`: strings and comments never match; `calls` of `Mod.fun` adds the language server's `reference`s (below) |
| what a function uses, who calls its helpers | `deps {verb: "refs", file, name_arity}` |
| a project dependency | `deps {verb: "add", spec}` or `{verb: "upgrade", apps?, to?}`: fetches, compiles, answers with the lock diff |
| a rebase, merge, cherry-pick, am or revert stopped on conflicts | `git {verb: "conflicts"}` lists each hunk with its function; `git {verb: "resolve", file, hunks: [{n, take: "ours" \| "theirs" \| "both"}], all?: "ours" \| "theirs" \| "both"}` resolves, stages and continues; `continue: false` stops before |
| a stack's branches onto main | `git {verb: "chain", branches: [bottom, …, top], onto?}`: each rebased onto the one below, bottom first; refused on a dirty worktree. A stop on conflicts is resolved with `git resolve`, then `git {verb: "chain", continue: true}`; `abort: true` puts every branch back |
| what changed between two revs, by function | `git {verb: "diff", a, b}` |
| two versions of a branch (before and after a rebase), commit by commit | `git {verb: "diff", a, b, range: true, base?}`: names the dropped, added and changed commits and the functions they touch |
| a whole new file | `write {file, code}` |

**`head` is an address: the clause's CURRENT head, copied from `outline`** (`head:
"%__MODULE__{items: items}"`), not what it will become. What the clause BECOMES goes in `code`:

- `replace`: `code` is the new body alone. The whole clause of the function named is taken as the
  rewrite it means; `block replace` takes a whole `test "…" do … end` the same way.
- `rewrite`: `code` is the whole new clause, new head included. Changing `total(cart)` into
  `total(cart, rate)` is `{verb: "rewrite", name_arity: "total/1", head: "cart", code: "def
  total(cart, rate) do … end"}`: the arity is the old one.

A function name repeated across modules is `Mod.Name.fun/2`.

Does a new test bite? `mutate {at: ["lib/a.ex:42"], test: "test/a_test.exs", with?}` blanks (or
replaces) the line, runs that test file and restores the file, always: `red` bites, `green` does not
cover the line, `broke` the run failed otherwise (the mutant did not compile: give a `with` that
does), `timeout` it ran out of time.

## The language server

Claude Code also has the Elixir language server (expert, the plugin's `lspServers`), through its
`LSP` tool: definition, hover and references at a position. menard's MCP server keeps its own,
and `find calls Mod.fun` merges its answer in: a call through an `import`, a `defdelegate`, a `use`
or an `apply` comes back as `kind: "reference"`, which the AST alone cannot see. The reply's `lsp`
says what answered: the server's name, or which calls the AST's hits leave out while it is still
indexing or where there
is none (the CLI keeps none).

Also taken, and not in the table above: `edit --retry N` (CLI: takes refused edit N of the batch
again, corrected, the rest as they were; `--all` there applies to every block, while MCP's `all` is
per edit), `outline {verb: "where" | "map"}` (the function a `file:line` is in; every module of the
project), `outline` with `json: true` (a map, not text), `force` (a write over a file that changed
since its `version`), `rename` with `versions`, `module {verb: "add" | "layout" | "list"}`, and
`block {verb: "list"}`.

- **An empty LSP answer in a server's first half-minute is not "no callers".** Until it has
  indexed, a server answers nothing, or a short list. Ask `find` before deleting a function
  the LSP tool says nothing calls.
- `MENARD_LSP` picks the server, for both (`expert`, `elixir-ls`): `bin/lsp` is the one place
  that starts it.

## Traps

- **A write replaces the file by rename**, keeping its mode bits: the owner, group and extended
  attributes are the writer's, and a hard-linked file stops sharing edits with its other links.
- **Several replacements are one `edit`, not a script.** Each `old` is found exactly once, as the
  edits before it left the file, or the whole call is refused and says which text was not there
  (a script's `replace` that finds nothing says nothing, and the edit is believed made). Nothing
  is written unless all of it is; `all: true` takes every occurrence; an empty `old` makes a new
  file, and with `append: true` (`--append`) adds `new` at the end of a file that is there, many
  files in one call. Through the shell it reads search/replace blocks: `menard edit --then test - <<'EOF'`,
  then for each: the file, `<<<<<<< SEARCH`, the text, `=======`, the new text, `>>>>>>> REPLACE`.
  `no_format: true` (`--no-format`) writes the files as patched, with no formatter run: for a file
  whose lines must stay where they are.
- **A git conflict is resolved by `edit`**: a SEARCH may hold the whole hunk, `<<<<<<< HEAD` to
  `>>>>>>> sha` with its `=======`, and the replacement is the resolved text. A refused edit exits
  non-zero, so `edit … && git add && git rebase --continue` stops; check no marker is left
  (`git grep -n '^<<<<<<<\|^>>>>>>>'`) before `git add`, never chain past a refusal with `;`.
- **`test` and `describe` are macros, not functions**: `block` reaches them by `label`.
- **A zero-arity clause, or a function's only clause, takes `head: ""`.** Among several it is
  refused with their heads: copy one.
- **A head answers without its defaults.** `source, opts` finds `def f(source, opts \\ [])`.
- **An ambiguous head is refused with the candidates**; `nth` picks one.
- **`delete` takes the clause's `@doc`/`@spec` with it**; `insert_before` goes above them.
- **A split is ONE `clause split`**, not a script copying line ranges and not a move per
  function: `plan` names every new module's file and the functions that go there. Each one's
  private helpers, the attributes and alias/import/require lines it uses come along, a call back to
  the source is qualified, and a `defdelegate` is left for each public function, so the old module's
  API and callers keep working (`delegate: false` leaves none). A private helper a staying function
  also calls stays, made public (`published`), and the moved code calls it there; `public: true`
  makes each moved function public too (helpers into test/support). All of it is
  written or none: a refusal names the entry it stopped at. `clause move` is the same for one
  destination; without `delegate`, `left` is each call to fix.
- **To see what a split or a move would do, ask it with `dry_run: true`** (`--dry-run`), not by
  running it and `git checkout`: the same reply (what is carried, published, undocumented, left,
  a `cycle`), worked on a scratch copy, with no `version` and nothing written.
- `stmt` reaches a line in a `do` block, a step in a `with`, a `case` arm, by what is WRITTEN: the
  whole statement or its unique start (`total =`); a line of a test with the test's label as `head`,
  and a statement of the module itself (`defstruct`, `@type t ::`) with no clause named. A miss
  lists what is there. A start matches the WHOLE statement: `case x do` is the whole case, so its
  `code` is the whole case too. `stmt replace` also
  reaches into a `~H` template: an expression in its `{…}`, or any text of it found once; the other
  verbs, and a heredoc, leave that text to `Edit`.
- `attr` refuses `@doc`/`@impl`/`@spec`, which repeat per clause: the clause verbs carry those.

## The reply

Its stages say what touched your code after you: `formatter` is `mix format`, `plugins` is the
project's plugins (Styler: sorted aliases, a collapsed pipe). Read them before looking for an edit
that moved. `unformatted` means written but not formatted, and says why. `moved` is what the
write laid out for you: a new clause beside its function's others, a new private function at its
module's end, below the public ones. Write either where it is handy; it lands there.

**Every write answers one shape** (at the MCP door; the CLI's `edit` is the exception, below): `did`, what it did in a line, and `changed`, a list for one
file as for many, each entry a `file` with its `version` and `stages`, and what else was said of
that file (`moved`, `lint`, `unformatted`). There is no `file` or `version` at the top:

    {"did": "replace total/1 `cart` in cart.ex",
     "changed": [{"file": "lib/shop/cart.ex", "version": "sha256:3f2a…", "stages": [{"stage": "patch", "hunks": […]}]}]}

Pass a file's `version`, from its entry in `changed`, back on your next edit to that file. If
another session changed it since, the edit is refused with the diff: re-read and redo it. An
`edit`'s `stages` leave out the patch, which is your own text, and are empty where the formatter
changed nothing; a `write` that changed nothing answers `unchanged: true` with the file's entry.

`clause move` answers `{did, created, moved, carried, attributes, directives, unresolved, qualified, delegated, published, undocumented, left, cycle, changed, note}`:
`changed` is the destination, then the source; `carried`, `published`, `left` and `cycle` are there on every move (`block move` too), empty or not; `created` is the new module's
name when `to` did not exist; `carried` the helpers that came along; `published` the ones that stayed, made public (and a private function you named that what stays calls too: it goes, public, and the staying calls name it there); `undocumented` the destination module as `Mod (moduledoc)` where it has no `@moduledoc`, then each of those made public that still has no `@doc` or `@spec`: the next edit; `cycle`, null unless the two modules now call each other, what to name in a move to end it; `unresolved` each call a `use`
or an import without `only:` may answer, which is not copied: add the one it names. `clause split` answers `{did, changed, modules}`:
`changed` is each new module's file, then the source, and `modules` is each move's own report, its `to` the file. `rename` answers `{did, changed,
unchanged, skipped}`: `unchanged` is the count of files the name was not in, `skipped` each file it could not parse
or write, with why. `find` answers `hits`, capped near 12,000 characters, and `cut`, how many the cap left out: name fewer files. Both doors give one reply: the CLI prints the MCP tool's map as one JSON
line, and a refusal is the same sentence at either. The one exception is `menard edit` at the CLI: a
plain success (no stage rewrote anything, no note, `lint` or credo finding, and a green `then` if
there was one) prints one line, `edit a.ex: 2 replacements; compile ok`, and `--show` prints the
map as at the MCP door. A red `then` exits 1 and says why on stderr.

## Done

After a red `test` or `check`, `run {verb: "judge", args: ["--runs", "10"]}` runs each failed test alone N times and answers per test `broken`, `flaky` (pass rate, a failing seed, or the files it fails after, or `under_load`) or `unreproduced` (never green): the shape is in `docs/judge.md`; a mix project's tests only, and a last run that failed otherwise is named, not judged.

While you work, `run {verb: "test", args: [FILES]}` with the test files of what you changed, after each edit
(`edit`'s `then: "test"` does it): a run that names files, `compile` and `credo --changed` start at
once, outside the job pool, and say where the time went if they take over 60s. `run {verb: "check"}`, `e2e`
and `test` of the whole suite are the big runs: outside a babylon ticket's worktree ask for them once, when the
change is whole; in one they are babylon's gate, run once by `submit_ticket`, so run only the changed or failed
tests and `credo --changed`, then submit. After a fix, `run {verb: "again"}` reruns only what the last `test`,
`check` or `e2e` left failing (ExUnit by `file:line`, Zig tests by name, e2e sections by `--only`), never the
whole suite; a session that did not start a run (a handoff, a new shell) reads it with `run {verb: "last"}`
(`wait: true` waits for one still going; `stale` means the tree changed since) instead of rerunning; `args: ["--wider"]` goes one ring out (the failing tests' whole files, plus the repo's `smoke` task
where it has one); nothing failed, it says so and runs nothing. Never sit on a big run to learn what a focused
test would have said. `check` is format, warnings-as-errors and the tests in one JSON line: green, `ok`
and the counts; red, the failures. Every `run` verb answers `failures` in one shape: `kind` (`test`, `error`, `warning`, `format`, `credo`, `compile`, `build` (a Zig build error outside any file), `crash` (a Zig test that died on a signal, counted in `failed`), `excluded` (every test excluded by the project's tags), `lock` (a Zig cache lock another process holds), `timeout` (a run or a test that did not finish), `e2e`, and `step`: a precommit step nothing else read, named in `step`), `message`
(why) and `at` (`file:line`); a test failure adds its `source` and the assertion's `left`/`right`. `mix test`'s own flags pass through `args`, and what they would print is data in the reply: `--slowest 10` answers `slowest`, `--slowest-modules 10` answers `slowest_modules` (either makes ExUnit run one test at a time, so the run is far longer than the suite's). `run {verb: "test", args: [FILE, "--repeat-until-failure", "50"]}` hunts a flake
and answers with the failing run's `seed`. A load or hammer script of your own goes through the machine's job pool, never bare: a test as `run {verb: "test"}`, any other script as `job-slot SCRIPT` (where `job-slot` is on PATH); the pool counts jobs, and a script outside it adds cores no slot knows of. `run {verb: "e2e"}` runs only the repo's `e2e` mise task (each failing step is `{kind: "e2e", name, screen}`); no such task, it refuses at once. One test or one describe, when you are editing the file
its line would drift in: go by name, `args: [FILE, "--only", "test:test NAME"]` (inside a describe,
NAME is the describe's name, a space, then the test's) or `args: [FILE, "--only", "describe:NAME"]`;
a name that matches nothing answers `ok: false` with no test run. A parse-checked write is a floor, not a proof: finish on
a green check, and at the right place: a reply's `dir` is where it ran from the repository's root, and
`outer: "."` means a project nested in it (a `demo/`), not the repository's gate.

Outside Elixir, `edit` and `write` work on any file. Nix, shell, Lua, Zig, TypeScript, JavaScript,
JSON, TOML, YAML, GDScript, Python, Go, Rust and C# (`.nix`, `.sh`, `.bash`, `.zsh`, `.lua`,
`.zig`, `.ts`/`.tsx`/`.js`/`.jsx` and their `m`/`c` kin, `.json`/`.jsonc`, `.toml`,
`.yaml`/`.yml`, `.gd`, `.py`/`.pyi`, `.go`, `.rs`, `.cs`, a script by its shebang) are also
parse-checked, formatted if already in their formatter's style at HEAD, and, for Nix, shell,
TypeScript, JavaScript, JSON, GDScript, Python and Zig (not `.zsh`, Lua, TOML, YAML, Go, Rust or
C#, which have no linter), linted on the lines changed (`lint` in the reply; a tool not installed
is named in `skipped`). A file that did not
parse before the edit (a Helm template named `.yaml`) is not refused for staying so. In a
repo with no `mix.exs`, `run` and `then` take `check`, `test` and `compile` to its mise task of that name.
A Zig project (a `build.zig`) with no such task runs `zig build` for them, and answers as mix's
do: the counts, each compile error and failed test with its file, line and message.
`run build` makes the repo's real binary (its `build` mise task, else `zig build`), where a Zig
`compile` only checks; not `mise run build` or a bare `zig build`, which the hook refuses.
`run test FILE.zig` is `zig test FILE`, and for a file that imports the build's modules it runs
through the build, filtered by the file's test names, when build.zig's test step reaches the file
(refused at once, with the command to run instead, when it can't tell or doesn't); `run test --test-filter NAME` is
`zig build test -Dtest-filter=NAME`, where `build.zig` declares a `test-filter` option, and is
refused before any build where it doesn't.
Run a Zig project's builds and tests through `run`, not a bare `zig build` in the shell. A killed
`zig build` leaves its compiler holding a cache lock, and every later build sharing that cache
hangs behind it. `run` kills the build's whole process group when it ends, reaps compilers
already left behind, and ends a wait on a lock whose holder does no work for 10s with a `lock`
failure naming the holder's pid.
`run check --committed` (`committed: true`) runs the last commit in a worktree menard keeps, its
build warm from the run before: commit, start it in the background, and go on editing. Its reply
names the commit (`committed`) and how many changed paths it did not see (`uncommitted`).
