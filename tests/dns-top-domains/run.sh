#!/usr/bin/env bash
# Runs scripts/dns-top-domains.sh against two pages of a stand-in query log,
# served by a stubbed curl, and checks that what it promises never to print
# stays out: the services' domain, a client address, an unlogged segment. The
# domain's one A answer is on the second page, so the first page's AAAA and
# challenge lookups are relabelled only by the whole run's zones.
# scripts/preflight-tests.sh runs it after cve-scan's report.
set -euo pipefail

root=$(realpath -- "$(dirname -- "$0")/../..")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cat >"$work/net.json" <<'EOF'
{
  "ports": { "adguardWeb": 3000 },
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

mkdir "$work/bin"
cat >"$work/bin/curl" <<EOF
#!$BASH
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

failed=0
for mode in "" --full; do
  if ! out=$(echo pw | PATH="$work/bin:$PATH" DNS_TOP_NET="$work/net.json" \
    DNS_TOP_ROWS="$root/scripts/dns-top-domains.jq" \
    "$BASH" -euo pipefail "$root/scripts/dns-top-domains.sh" ${mode:+"$mode"} 2>"$work/err"); then
    echo "FAIL ${mode:-registrable}: the script failed"
    cat "$work/err"
    failed=1
    continue
  fi
  check "the services' domain never printed" '! grep -q house <<<"$out"'
  check "its three lookups counted as local" 'grep -qF "| 3 | 0 | (local name) |" <<<"$out"'
  check "no client address" '! grep -q "10\.9\." <<<"$out"'
  check "the unlogged segment left out" '! grep -q "secret\|^## work" <<<"$out"'
  check "other domains still listed" 'grep -q "example\.org" <<<"$out"'
done
exit $failed
