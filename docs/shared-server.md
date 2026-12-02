# One menard server for every session

Status: all four steps are built. One idle session's servers measured 196 MB PSS before step 1
and 105 MB after, the relay 1.1 MB of that (`ps`, then `smaps_rollup` of each process under the
session). With steps 3 and 4, 11 sessions (an MCP and a hooks relay each, 22 connections, each
answered in its own root) ran one VM of 121 MB PSS (151 MB RSS), and their 22 relays 156 MB PSS
between them, on 2026-12-02. No formatter worker had started: the calls were `outline`s.

## Measured, 2026-11-30

11 Claude sessions ran 22 menard VMs, an MCP server and a hooks server each, and 2 more half-started:

| what | count | RSS | PSS |
|---|---|---|---|
| MCP servers | 11 | 966 MB | 753 MB |
| hooks servers | 13 (2 of them half-started, in this session) | 1,216 MB | 957 MB |
| formatter workers (a host's VM each, started by a server) | 9 | 823 MB | 652 MB |

- A server VM costs about 93 MB bare and 121 MB with all of menard's 766 modules loaded. A warm
  one measured 120–160 MB. Of that, `:erlang.memory()` puts code at 19 MB and processes at 15 MB.
  The rest is the VM itself. Nothing a session puts in it is big.
- A formatter worker costs about 100 MB. Each server keeps up to 4 (`Menard.Format.Worker`, `@warm`),
  keyed by project. A session's MCP server and its hooks server each start their own for the same
  project: two copies of one project's formatter were running.
- So the cost grows with sessions × 2, and almost none of it belongs to any one session.
- Not menard's: the `expert` language server the plugin's `lspServers` starts, 1.0 GB + 303 MB +
  158 MB for one session. The harness starts it, one per session, and nothing here changes it.

## What a session's server holds, and where it would go

| state | where it is now | in a shared server |
|---|---|---|
| the session's id, and the root it resolves paths in (`Menard.MCP.root/0`) | the VM's env: `CLAUDE_CODE_SESSION_ID`, `MENARD_ROOT` | the connection's, sent when the client connects |
| `CLAUDE_ENV_FILE`, `CLAUDE_PROJECT_DIR`, `MENARD_HOOK_COMPILE` (`Menard.Hook`) | the VM's env | the connection's, the same way |
| the hooks' per-session marks (cwd, told, pending, read) | files in the temp dir, keyed by the id each hook payload carries | unchanged |
| the caller's directory | the calling process's dictionary (`Menard.caller_dir/0`) | unchanged |
| one call at a time, with hooks apart from verbs | one Anubis stdio session for each VM | one Anubis session for each connection: each client's own MCP and hooks sessions |
| formatter workers, language-server clients | one registry for each VM, keyed by project path | one registry, keyed by project path, shared |
| the build it runs, and moving to a new install (`Reply.fresh/0`) | `:persistent_term`, for the VM | the same, for everyone at once (see Versions) |
| check and test locks | `_build/.menard-check.lock` in the project | unchanged |
| the door (`Menard.Door`) | a port for each session, in `menard-door-SESSION` | one port; its file keyed by user and install |

## Worktrees do not make it unsafe

menard's VM never loads a host's code. A compile, a test and a check run `mix` in the host's own
OS process, in the worktree's directory, under that directory's lock. A formatter runs in the host's
VM, keyed by the worktree's path. Two worktrees of one repo are two paths, and today they already
get two workers and two locks. Builders in separate worktrees with different code loaded share
nothing in menard's VM that knows about their code.

The one checkout menard treats differently is its own. A dev checkout's verbs never go through a
door (`bin/menard`, `door/0`), and that stays.

## One a machine, not one a repo

Nothing in the VM belongs to a repo, so one VM for each repo would only cut the blast radius. The
cost would be a VM for every repo a session moves into, and moving into one would mean switching
servers mid-session. So: one VM for each user and install, which comes to one for each machine
until an install happens.

## Versions, and #2030

What #2030 settled: a server takes up a new install at its next call (`superseded/0`,
`take_up/1`). It does not keep the menard it started with. That was the bug #2030 was filed for,
and the bug turned out to be mostly a misreading of the process list.

A shared server keeps that rule. It holds **one version for all its clients**, and moves them all
together at the first call after an install. No session is left behind, so babylon's
"restart menard" item (#2100) has nothing to show for menard.

The rule needs one change to be safe when it is shared. A take-up purges and reloads modules, and a
purge kills any process still running the old code. Today the MCP VM serves one session, which
makes one call at a time. The hooks VM already does not: its door serves up to 32 of the session's
shell verbs at once (`Menard.Door`, `@connections`), and they never call `fresh/0`, so a hook call's
take-up can purge under a door verb in flight. With every session in one VM, any session's call can
be. The take-up must therefore wait for the calls in flight to finish and hold new ones back while
it runs: a read/write lock, with tool calls and door verbs as readers and the take-up as the writer.

## Clients: a relay

Claude Code starts a stdio command for each MCP server, and it can't be told "connect to one already
running". So `bin/menard mcp` becomes a relay:

1. It reads the client's first line, as it does now. A fresh install has that path for its 30 s
   connect limit.
2. It finds the door of the shared VM for its user and install. If there is none, it starts the
   VM detached, with `setsid`, so the VM outlives this client.
3. It connects, then sends a hello: the token, the server it wants (`mcp` or `--hooks`), and the
   session's id, root, env file and project directory, and the harness's pid, which its hooks
   find it by once `/clear` has given the session a new id.
4. It sends the client's `initialize`, then pumps stdin to the socket and the socket to stdout.
   That is `bash` with `/dev/tcp`, as the door's launcher already uses, plus two `cat`s: about 8 MB
   per relay, against 100–160 MB per VM today.

On the VM's side, each connection starts its own Anubis session for the server it named. The
per-connection values go in the session's frame. Everything that reads them from the env today
(`MCP.root/0`, `Hook.new`) reads them from there instead. Anubis 2.0 has no per-connection
transport other than streamable HTTP, which would pull in Plug and Bandit. So it would be a small
transport of menard's own, on the lines of `Anubis.Server.Transport.STDIO`, but over a socket.

## When it dies

Today one VM dying costs one session its tools. Shared, it costs every session at once, so the
relay must survive it. When the socket closes, the relay starts the VM again (step 2), sends its
hello and the saved `initialize`, and drops the reply to it. A call that was in flight is lost and
gets no answer, and the harness times it out. That is no worse than today's crash, where the
harness marks the server failed for good.

A machine-wide setting (`CLAUDE_CONFIG_DIR`, `MENARD_LSP`, `MENARD_TOOL_PREFIX`) goes into the VM's
key along with user and install. A client whose settings differ gets a VM of its own instead of
the wrong one.

The formatters' cap of 4 was set for one session's VM. Shared by 11 sessions, it would churn. It
becomes 8, to be tuned once it runs.

## Steps, each landable on its own

1. **A session's two VMs become one.** Add the socket transport and the relay, but keep the VM
   keyed by session. `menard-hooks` becomes a relay into the session's MCP VM, which serves the
   hooks as a second Anubis session. That saves about half of today's server memory (the 13 hooks
   VMs: 957 MB PSS) and the duplicated formatters. Versions and blast radius stay as they are.
2. **Built: the take-up waits on calls in flight** (`Menard.Calls.alone`). Add the read/write lock. It is needed before any two
   sessions share a VM, and it already closes the door-verb race in today's hooks VM.
3. **Built: the VM is keyed by user and install, not session.** Add the hello's per-connection
   values, and take `MCP.root/0` and `Hook` off the env. After this, 11 sessions run one VM
   (measured 121 MB PSS, plus 156 MB for their relays), against about 1.15 GB after step 1
   (105 MB a session) and about 1.7 GB of server VMs before it.
4. **Built: the relay survives the VM.** Add reconnect and the `initialize` replay. It must land before or
   with step 3, because without it one crash takes every session's tools.

Steps 3 and 4 land together: a shared VM without the reconnect is worse than today.

## Open

- The `expert` language server is the biggest single cost seen, and it is per session. It comes
  from the plugin's `lspServers` and the harness owns it. Whether menard's own `Menard.Lsp` should
  stand in for it is a separate question.
- The relays now cost more than the VM they share: about 7 MB PSS each, a bash, its writer
  subshell and two `cat`s, two relays a session. A relay of one small process would cut most of it.
