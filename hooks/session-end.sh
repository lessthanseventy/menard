#!/usr/bin/env bash
# SessionEnd: the session's marks in TMPDIR go with it (Menard.Hook does the same for the hooks
# server). Plain bash, not menard's start: a headless session cuts a SessionEnd hook short, menard's
# start is ~2 s, and the marks of the sessions it cuts pile up in /tmp
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[[ -n "$session" && "$session" != none ]] || exit 0
[[ -z "${XDG_RUNTIME_DIR:-}" ]] || rm -f "$XDG_RUNTIME_DIR/sessions/$session.menard"
rm -f "${TMPDIR:-/tmp}"/menard-*"$session"* "${TMPDIR:-/tmp}/menard-$(id -u)"/menard-door-*"$session"*
