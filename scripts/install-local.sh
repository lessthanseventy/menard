#!/usr/bin/env bash
# Make this checkout's HEAD the installed Claude Code plugin, with no push, tag or Hex release:
# babylon runs it (`mise run install`) after a landing. A release stays bin/release's.
# The tracked files are unpacked into their own plugin-cache directory (<version>-dev.<sha>), built
# there, and installed_plugins.json is pointed at it; `claude plugin update` later replaces it by
# version, as before. A running session keeps the copy it started with, so a new path says restart.
set -euo pipefail

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cfg="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/plugins"
registry="$cfg/installed_plugins.json"

[[ -f "$registry" ]] || {
	echo "menard install: no $registry: run mise run install:claude --user first" >&2
	exit 1
}
jq -e '.plugins["menard@menard"] | length > 0' "$registry" >/dev/null ||
	{
		echo "menard install: menard@menard is not installed: run mise run install:claude --user first" >&2
		exit 1
	}

sha=$(git -C "$repo" rev-parse --short=7 HEAD)
version=$(sed -n 's/^  @version "\(.*\)"$/\1/p' "$repo/mix.exs")
id="$version-dev.$sha"
dest="$cfg/cache/menard/menard/$id"

current=$(jq -r '.plugins["menard@menard"][0].installPath' "$registry")
[[ "$current" == "$dest" ]] && exit 0

# built where it stays: mix's manifest and bin/menard's .menard-built-at name the directory they
# were built in, so a build moved afterwards is rebuilt whole by its first session. Built before
# the registry points at it, since a first boot compiles deps and menard from nothing, longer than
# the harness waits for a server to connect. A directory without the marker is a build that never
# finished (killed, or still going in another run, which the lock makes this one wait for).
mkdir -p "$cfg/cache/menard/menard"
exec 9>"$cfg/cache/menard/menard/.install-local.lock"
flock 9
if [[ ! -f "$dest/.install-complete" ]]; then
	rm -rf "$dest"
	mkdir -p "$dest"
	if ! { git -C "$repo" archive HEAD | tar -x -C "$dest" && (cd "$dest" && bin/menard version >/dev/null); }; then
		rm -rf "$dest"
		exit 1
	fi
	touch "$dest/.install-complete"
fi

full=$(git -C "$repo" rev-parse HEAD)
now=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
tmp=$(mktemp "$registry.XXXXXX")
trap 'rm -f "$tmp"' EXIT
jq --arg path "$dest" --arg id "$id" --arg sha "$full" --arg now "$now" \
	'.plugins["menard@menard"][0] |= (.installPath = $path | .version = $id | .gitCommitSha = $sha | .lastUpdated = $now)' \
	"$registry" >"$tmp"
chmod --reference="$registry" "$tmp"
mv -f "$tmp" "$registry"

echo "menard $id is installed"
