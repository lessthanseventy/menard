#!/usr/bin/env bash
# Time each stage of the gate (scripts/gate.sh) N times, in rounds, and print each stage's median in
# seconds. The suite runs twice, sampled (a developer's run) and with MENARD_IDENTITY=full (a release's),
# and each run's slowest modules are kept as JSON beside the table, for the per-module medians.
# Usage: scripts/gate-times.sh [N=3] [OUTDIR]
set -uo pipefail
export MIX_ENV=test
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." || exit 1
n=${1:-3}
out=${2:-$(mktemp -d)}
mkdir -p "$out"

time_stage() { # name, command…: seconds to stdout
	local name=$1 start end
	shift
	start=$(date +%s.%N)
	"$@" >"$out/$name.log" 2>&1 || echo "gate-times: $name failed (see $out/$name.log)" >&2
	end=$(date +%s.%N)
	printf '%.1f\n' "$(echo "$end - $start" | bc)"
}

median() { sort -n | awk '{a[NR]=$1} END {print a[int((NR+1)/2)]}'; }

stages=(format compile credo docs shellcheck tests_sampled tests_full expert bun)
for round in $(seq "$n"); do
	echo "round $round" >&2
	time_stage format mix format --check-formatted >>"$out/format.t"
	time_stage compile mix compile --warnings-as-errors >>"$out/compile.t"
	time_stage credo mix credo --strict >>"$out/credo.t"
	time_stage docs sh -c 'MIX_ENV=docs mix docs --warnings-as-errors >/dev/null' >>"$out/docs.t"
	time_stage shellcheck sh -c 'shellcheck -x -P SCRIPTDIR -s bash hooks/*.sh bin/menard eval/pile/report.sh scripts/gate.sh' >>"$out/shellcheck.t"
	time_stage tests_sampled sh -c "menard run test --slowest-modules 12 >$out/modules_sampled_$round.json" >>"$out/tests_sampled.t"
	time_stage tests_full sh -c "MENARD_IDENTITY=full menard run test --slowest-modules 12 >$out/modules_full_$round.json" >>"$out/tests_full.t"
	time_stage expert sh -c 'mix test --only expert_index' >>"$out/expert.t"
	time_stage bun sh -c 'cd pi && bun test' >>"$out/bun.t"
done

for s in "${stages[@]}"; do
	printf '%s\t%s\n' "$s" "$(median <"$out/$s.t")"
done
echo "logs and per-run module JSON: $out" >&2
