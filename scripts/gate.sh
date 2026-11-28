#!/usr/bin/env bash
# menard's gate across its four toolchains (Elixir, docs, shellcheck, bun). Exit 0: green. Exit 1:
# the change failed, and the last line names the stage. Exit 75 (EX_TEMPFAIL): the gate never got to
# the change because a tool is not installed, which a caller reads as setup, not as a red.
set -uo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." || exit 1

missing=()
for tool in mix shellcheck bun; do
	command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
done
if ((${#missing[@]})); then
	echo "gate: not run, missing tools: ${missing[*]}" >&2
	exit 75
fi
command -v expert >/dev/null 2>&1 || [[ -n "${MENARD_LSP:-}" ]] ||
	echo "gate: expert is not installed, so the language-server index test is skipped" >&2

stage() {
	local name=$1
	shift
	"$@" || {
		echo "gate: $name failed" >&2
		exit 1
	}
}

stage "mix precommit (format, compile, credo, docs, shellcheck, tests, expert index)" \
	sh -c 'mix deps.get && mix precommit'
stage "pi adapter (bun test)" sh -c 'cd pi && bun test'
