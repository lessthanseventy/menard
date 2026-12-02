#!/usr/bin/env bash
# UserPromptSubmit: a session whose hooks server is not running is told so, once, on the first
# prompt after it is found down. The server leaves its door ($TMPDIR/menard-UID/menard-door-SESSION,
# Menard.Door) while it listens and takes it with it when it stops, so a door that answers is a
# server up, and a door whose port refuses is a server killed. No door at all is a server down or
# one up that could not start its door, which this script cannot tell apart, and says both. The
# harness connects its servers at the first prompt, not at SessionStart, so the first prompt says
# nothing.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[[ -n "$session" && "$session" != none ]] || exit 0
said=$(session_file hooks-down-said)
[[ -e "$said" ]] && exit 0
first=$(session_file first-prompt)
if [[ ! -e "$first" ]]; then
  touch "$first"
  exit 0
fi

doors="${TMPDIR:-/tmp}/menard-$(id -u)"
key=$session
door="$doors/menard-door-$key"
mine() { [[ -n "$(find "$1" -maxdepth 0 -user "$(id -u)" 2>/dev/null)" ]]; }
# a session whose id changed under its server (`/clear`): the door is under the harness's pid too,
# and the shared VM knows the session's connection by that pid
p=$PPID
while [[ ! -r "$door" && -n "$p" && "$p" -gt 1 ]]; do
  [[ -r "$doors/menard-door-$p" ]] && key=$p && door="$doors/menard-door-$p" && break
  p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
done
# A port that takes the connection is no server that answers: a wedged VM's kernel still accepts,
# and a server whose MCP session ended answers no hook. The door's greeting, then its `alive`
alive() {
  local port root token greeting answer
  { read -r port && read -r root && read -r token; } <"$1" || return 1
  [[ "$port" =~ ^[0-9]+$ ]] || return 1
  (
    exec 3<>"/dev/tcp/127.0.0.1/$port" || exit 1
    printf '%s\0' "$token" "$root" alive 1 "$key" 0 >&3
    # 1 is a session that ended; a server older than `alive` answers that it has no such task, and is up
    read -t 2 -r greeting <&3 && read -t 2 -r answer <&3 && [[ "$greeting" == menard && -n "$answer" && "$answer" != 1 ]]
  ) 2>/dev/null
}
own_door=false
[[ -r "$door" ]] && mine "$doors" && mine "$door" && own_door=true
$own_door && alive "$door" && exit 0

touch "$said"
if $own_door; then
  # a door that is ours and does not answer: the server is wedged or its MCP session ended
  read -r -d '' ctx <<TEXT
menard's hooks server is not running in this session (its connection timed out at startup, or it stopped or stopped answering). What is off: no Elixir file is formatted after a write, built-in Edit/Write of .ex is not refused in favour of menard's edit, python/perl/ruby/node are not refused, and menard's verbs run cold. Tell the user, once: /mcp, then reconnect plugin:menard:menard-hooks, restores it.
TEXT
else
  read -r -d '' ctx <<TEXT
menard's hooks server has no door of its own in this session: it is down, or it is up but could not start its door. If /mcp shows plugin:menard:menard-hooks connected, only the door is missing and menard's verbs run cold. If it is not connected: no Elixir file is formatted after a write, built-in Edit/Write of .ex is not refused in favour of menard's edit, and python/perl/ruby/node are not refused; /mcp, then reconnect plugin:menard:menard-hooks, restores it. Tell the user, once, which of the two it is.
TEXT
fi
jq -n --arg ctx "$ctx" '{hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: $ctx}}'
