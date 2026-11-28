#!/usr/bin/env bash
# menard's gate across its four toolchains (Elixir, docs, shellcheck, bun). Exit 0: green. Exit 1:
# the change failed, and the last line names the stage. Exit 75 (EX_TEMPFAIL): the gate never got to
# the change because a tool is not installed, which a caller reads as setup, not as a red.
# The mix stages mirror the `precommit` alias in mix.exs; keep the two in step.
set -uo pipefail
# `precommit` runs in :test (mix.exs `cli`): test_no_leaks lives in test/support, which only compiles there
export MIX_ENV=test
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." || exit 1

missing=()
for tool in mix shellcheck bun; do
	command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
done
if ((${#missing[@]})); then
	echo "gate: not run, missing tools: ${missing[*]}" >&2
	exit 75
fi
command -v expert >/dev/null 2>&1 ||
	echo "gate: expert is not installed, so the language-server index test is skipped" >&2

stage() {
	local name=$1
	shift
	"$@" || {
		echo "gate: $name failed" >&2
		exit 1
	}
}

stage "deps (mix deps.get)" mix deps.get
stage "format" mix format --check-formatted
stage "compile (warnings as errors)" mix compile --warnings-as-errors
stage "credo" mix credo --strict
stage "docs (mix docs)" sh -c 'MIX_ENV=docs mix docs --warnings-as-errors >/dev/null'
stage "shellcheck" sh -c 'shellcheck -x -P SCRIPTDIR -s bash hooks/*.sh bin/menard eval/pile/report.sh scripts/gate.sh'
stage "tests (mix test)" mix test_no_leaks
stage "expert index test" sh -c 'MIX_ENV=test mix test --only expert_index'
stage "pi adapter (bun test)" sh -c 'cd pi && bun test'
