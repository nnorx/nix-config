#!/usr/bin/env bash
# Runs scripts/ratchets.sh on a stand-in unit of known exposure: at its cap
# the run passes, a tenth under it fails, and --tighten lowers a cap above it
# to the score. A second host enabling the unit fails the run until it has its
# own cap. scripts/preflight-tests.sh runs this, last of its suites.
set -euo pipefail

root=$(realpath -- "$(dirname -- "$0")/..")
cd "$root"
# What systemd-analyze gives tests/ratchets-systemd/stand-in/demo.service. A
# nixpkgs bump that moves it rescores every unit.
score=8.2
demo=tests/ratchets-systemd/stand-in/demo.service

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export RATCHETS_CAPS=$work/caps.json RATCHETS_STAND_INS=$root/tests/ratchets-systemd \
  RATCHETS_UNITS=$work/units.json

# The hosts that enable demo.service, in place of evaluating the real ones.
hosts() {
  jq -n --rawfile t "$demo" '{texts: {"second/demo.service": $t},
    enabled: ($ARGS.positional | map({key: ., value: ["demo.service"]}) | from_entries)}' \
    --args "$@" >"$RATCHETS_UNITS"
}

# The caps' systemd section, the status the run should end with, and
# ratchets.sh's flags.
check() {
  local systemd=$1 want=$2 status=0
  shift 2
  jq -n --argjson s "$systemd" '{prose: 1e9, comments: {nix: 100, sh: 100},
    shell: {default: 1e9, allow: {}}, systemd: $s}' >"$RATCHETS_CAPS"
  "$BASH" scripts/ratchets.sh "$@" >"$work/out" 2>&1 || status=$?
  if [[ $status != "$want" ]]; then
    cat "$work/out"
    echo "FAIL $systemd${*:+ $*}: ended $status, not $want"
    exit 1
  fi
  echo "ok   $systemd${*:+ $*}: $(grep 'demo.service' "$work/out" | tr -s ' ' | paste -sd ';')"
}

hosts stand-in
check "{\"stand-in/demo.service\": $score}" 0
check '{"stand-in/demo.service": 8.1}' 1
check '{"stand-in/demo.service": 8.3}' 0 --tighten
if ! jq -e --argjson s "$score" '.systemd["stand-in/demo.service"] == $s' "$RATCHETS_CAPS" >/dev/null; then
  echo "FAIL --tighten left the cap at $(jq '.systemd[]' "$RATCHETS_CAPS"), not $score"
  exit 1
fi

hosts stand-in second
check "{\"stand-in/demo.service\": $score}" 1
grep -q 'no cap: *second/demo.service' "$work/out" || {
  echo "FAIL the run did not name second/demo.service"
  exit 1
}
check "{\"stand-in/demo.service\": $score, \"second/demo.service\": $score}" 0

# --base: one whose README.md is cut to its first line shows that many more
# words than HEAD as the base, at a cap's either side, whose status it keeps.
readme=$(git show HEAD:README.md)
cut=$(($(wc -w <<<"$readme") - $(head -n 1 <<<"$readme" | wc -w)))
blob=$(head -n 1 <<<"$readme" | git hash-object -w --stdin)
short=$(git ls-tree HEAD | awk -F '\t' -v OFS='\t' -v b="$blob" '$2 == "README.md" { sub(/[0-9a-f]+$/, b, $1) } 1' | git mktree)
since() {
  local status=0
  "$BASH" scripts/ratchets.sh --base "$1" >"$work/out" 2>&1 || status=$?
  if [[ $status != "$2" ]]; then
    cat "$work/out" >&2
    echo "FAIL --base $1: ended $status, not $2" >&2
    exit 1
  fi
  sed -n 's/^.*prose (words): .*, \([-+]*[0-9]*\) on the base$/\1/p' "$work/out"
}
for cap in 1e9 0; do
  want=$([[ $cap == 0 ]] && echo 1 || echo 0)
  jq -n --argjson p "$cap" '{prose: $p, comments: {nix: 100, sh: 100}, shell: {default: 1e9, allow: {}}}' >"$RATCHETS_CAPS"
  on_head=$(since HEAD "$want")
  short_by=$(since "$short" "$want")
  if [[ -z $on_head || $((short_by - on_head)) != "$cut" ]]; then
    echo "FAIL --base, prose cap $cap: $short_by on the cut base and $on_head on HEAD differ by other than $cut"
    exit 1
  fi
  echo "ok   --base, prose cap $cap: $short_by on the cut base, $on_head on HEAD, ended $want"
done
