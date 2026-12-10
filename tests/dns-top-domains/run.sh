#!/usr/bin/env bash
# Runs scripts/dns-top-domains.sh against two pages of a stand-in query log,
# served by a stubbed curl, and checks that what it promises never to print
# stays out: the services' domain, a client address, an unlogged segment.
# The domain entered is a zone, and so is one learned from answers:
# house.example's one A answer is on the second page, so the first page's
# AAAA and challenge lookups are relabelled only by the whole run's zones.
# scripts/preflight-tests.sh runs it after cve-scan's report.
set -euo pipefail

root=$(realpath -- "$(dirname -- "$0")/../..")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cat >"$work/net.json" <<'EOF'
{
  "resolvers": ["r1"],
  "hosts": { "r1": { "ip": "10.9.0.2" }, "svc": { "ip": "10.9.0.5" } },
  "segments": {
    "trusted": { "id": 10, "subnet": "10.9.10.0/24", "prefixLength": 24 },
    "work": { "id": 20, "subnet": "10.9.20.0/24", "prefixLength": 24, "logQueries": false }
  }
}
EOF

q() { printf '{"client":"%s","question":{"name":"%s","type":"%s"},"answer":%s,"reason":"%s","time":"t"}' "$@"; }
{
  printf '{"oldest":"page2","data":['
  q 10.9.10.7 grafana.house.example AAAA '[]' NotFilteredNotFound
  printf ,
  q 10.9.10.7 _acme-challenge.house.example TXT '[]' NotFilteredNotFound
  printf ,
  q 10.9.10.7 nas.typed.example AAAA '[]' NotFilteredNotFound
  printf ,
  q 10.9.10.7 www.example.org A '[{"type":"A","value":"192.0.2.1"}]' NotFilteredNotFound
  printf ,
  q 10.9.20.4 secret.example.net A '[]' NotFilteredNotFound
  printf ']}'
} >"$work/page1.json"
{
  printf '{"oldest":"","data":['
  q 10.9.10.7 grafana.house.example A '[{"type":"A","value":"10.9.0.5"}]' NotFilteredNotFound
  printf ']}'
} >"$work/page2.json"

# Each call's arguments, a line each, then the page its older_than names.
mkdir "$work/bin"
cat >"$work/bin/curl" <<EOF
#!$BASH
printf '%s\n' "\$*" >>"$work/args"
page=page1
for a in "\$@"; do [[ \$a != older_than=* ]] || page=\${a#older_than=}; done
cat "$work/\$page.json"
EOF
chmod +x "$work/bin/curl"

check() {
  if eval "$2"; then echo "ok   ${mode:-registrable}: $1"; else
    echo "FAIL ${mode:-registrable}: $1"
    failed=1
  fi
}

# The domain, then the password, as the prompts read them.
run() {
  printf '%s\npw\n' "$1" | PATH="$work/bin:$PATH" DNS_TOP_NET="$work/net.json" \
    DNS_TOP_ROWS="$root/scripts/dns-top-domains.jq" \
    "$BASH" -euo pipefail "$root/scripts/dns-top-domains.sh" ${2:+"$2"} 2>"$work/err"
}

failed=0
for mode in "" --full; do
  rm -f "$work/args"
  if ! out=$(run typed.example "$mode"); then
    echo "FAIL ${mode:-registrable}: the script failed"
    cat "$work/err"
    failed=1
    continue
  fi
  check "the services' domains never printed" '! grep -q "house\|typed" - "$work/err" <<<"$out"'
  check "their four lookups counted as local" 'grep -qF "| 4 | 0 | (local name) |" <<<"$out"'
  check "the UI at its name" 'grep -q "https://adguard-r1\.typed\.example/control/querylog$" "$work/args"'
  check "the certificate checked" '! grep -qE -- "(^| )(-k|--insecure)( |$)" "$work/args"'
  check "no client address" '! grep -q "10\.9\." <<<"$out"'
  check "the unlogged segment left out" '! grep -q "secret\|^## work" <<<"$out"'
  check "other domains still listed" 'grep -q "example\.org" <<<"$out"'
done

# The query log's names are lowercase, so the domain as typed must be too.
mode=mixed-case
rm -f "$work/args"
if ! out=$(run Typed.Example); then
  echo "FAIL $mode: the script failed"
  cat "$work/err"
  failed=1
else
  check "the services' domain never printed" '! grep -qi "typed" - "$work/err" <<<"$out"'
  check "the UI at its lowercase name" 'grep -q "https://adguard-r1\.typed\.example/control/querylog$" "$work/args"'
fi

mode=refused
rm -f "$work/args"
if run "bad/domain" >/dev/null; then
  echo "FAIL $mode: a domain that is not a plain name was accepted"
  failed=1
else
  check "a domain that is not a plain name, before any request" 'grep -q "not a plain domain name" "$work/err" && [[ ! -e $work/args ]]'
fi
exit $failed
