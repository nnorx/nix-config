# The domains the house's devices look up most, per segment, from the query
# log on each fleet resolver: the device side of docs/privacy.md, which the
# repo cannot show. Built by pkgs/dns-top-domains as `apps.<system>.dns-top-domains` with
# writeShellApplication, which adds the shebang, errexit, nounset and
# pipefail. DNS_TOP_NET is lib/net.nix as JSON and DNS_TOP_ROWS is
# dns-top-domains.jq, both in the store.
#
# Read-only. It asks each resolver's AdGuard Home API for its query log with
# GET requests, as the admin user the web UI uses, at the UI's name behind
# the resolver's proxy, and changes nothing. Run it from an admin machine at
# home, in your own terminal: its output is a record of the house's browsing,
# so it does not belong in a transcript.
#
# What the output never holds:
#
#   - Client addresses or names. dns-top-domains.jq reads the address only to
#     find the segment, and keeps the segment's name.
#   - The segments lib/net.nix marks `logQueries = false`, work and
#     household. Not even a count.
#   - Reverse lookups, local names and the services' names, which spell out an
#     address, a device's hostname or the services' domain. They are counted
#     under a fixed label: the services' domain as entered, and any zone
#     answered with a fleet host's address in the run.
#
# What it can still hold is any domain someone in the house looked up, the
# house's own among them. Read it before pasting it anywhere, and pass
# --exclude for a domain that should not appear by name.
#
# Every row the API returns is held in memory a page at a time and reduced to
# segment, domain and blocked; only the counts reach the temporary file.

usage() {
  cat >&2 <<'EOF'
usage: dns-top-domains [--top N] [--max N] [--full] [--exclude SUFFIX]...

  --top N           domains listed per segment (default 25)
  --max N           stop after about N queries per resolver, 0 for all (default 200000)
  --full            whole names rather than registrable domains
  --exclude SUFFIX  count a domain and its subdomains as "(excluded)"
EOF
  exit 64
}

top=25
max=200000
full=false
exclude=()
while [[ $# -gt 0 ]]; do
  case $1 in
    --top | --max | --exclude)
      [[ $# -ge 2 ]] || usage
      case $1 in
        --top) top=$2 ;;
        --max) max=$2 ;;
        --exclude) exclude+=("$2") ;;
      esac
      shift 2
      ;;
    --full)
      full=true
      shift
      ;;
    *) usage ;;
  esac
done
[[ $top =~ ^[0-9]+$ && $max =~ ^[0-9]+$ ]] || usage

net=$(<"$DNS_TOP_NET")
excludeJson=$(jq -nc '$ARGS.positional' --args -- ${exclude[@]+"${exclude[@]}"})
mapfile -t resolvers < <(jq -r '.resolvers[]' <<<"$net")

# Bounded by AdGuard: it scans at most 50000 log entries per request.
pageSize=5000

counts=$(mktemp)
trap 'rm -f "$counts"' EXIT

# The services' domain, read once without echo, as it stays out of the
# output. A plain domain name alone, since it becomes part of a URL.
domain=""
ask_domain() {
  if [[ -t 0 ]]; then
    read -rsp "The services' domain (services-domain in sops): " domain
    echo >&2
  else
    read -r domain || true
  fi
  # The query log's names are lowercase, and the zones are matched exactly.
  domain=${domain,,}
  [[ $domain =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || {
    echo "dns-top-domains: that is not a plain domain name" >&2
    exit 1
  }
}

# Each resolver's admin user is named after its host (hosts/<host>). The
# password is read without echo and reaches curl as a config on a descriptor,
# never as an argument. Enter alone reuses the previous resolver's.
password=""
ask() {
  local entered
  if [[ -t 0 ]]; then
    read -rsp "AdGuard password for $1 (user $1, Enter for the previous one): " entered
    echo >&2
  else
    read -r entered || true
  fi
  [[ -z $entered ]] || password=$entered
  [[ -n $password ]] || {
    echo "dns-top-domains: no password for $1" >&2
    exit 1
  }
}

# curl's config syntax: a quoted value with backslash and quote escaped.
credentials() {
  local value="$1:$password"
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  printf 'user = "%s"\n' "$value"
}

# fetch <host>: one row per query, from the newest back, until the log or
# --max runs out. The window it covered goes to stderr.
fetch() {
  local host=$1 url page oldest="" previous newest="" last="" read=0 n status
  url="https://adguard-$host.$domain/control/querylog"
  while :; do
    local args=(--get --data "limit=$pageSize")
    [[ -z $oldest ]] || args+=(--data-urlencode "older_than=$oldest")
    # Silent, since curl's own errors name the URL, and so the domain. Its
    # exit code says why: 6 is the name, 60 the certificate, 22 a refusal.
    page=$(curl -fs --max-time 120 -K <(credentials "$host") "${args[@]}" "$url") || {
      status=$?
      echo "dns-top-domains: $host's AdGuard UI did not answer (curl exit $status)" >&2
      exit 1
    }
    jq -r --argjson net "$net" --argjson full "$full" --argjson exclude "$excludeJson" \
      -f "$DNS_TOP_ROWS" <<<"$page"

    n=$(jq '.data | length' <<<"$page")
    read=$((read + n))
    if [[ $n -gt 0 ]]; then
      [[ -n $newest ]] || newest=$(jq -r '.data[0].time' <<<"$page")
      last=$(jq -r '.data[-1].time' <<<"$page")
    fi

    # `oldest` is empty once the log is exhausted. It is also where the next
    # page starts when AdGuard stopped scanning before filling this one.
    previous=$oldest
    oldest=$(jq -r '.oldest' <<<"$page")
    [[ -n $oldest && $oldest != "$previous" ]] || break
    [[ $max -eq 0 || $read -lt $max ]] || break
  done
  echo "$host: $read queries, ${last:-none} to ${newest:-none}" >&2
}

ask_domain
# The entered domain is a zone, whether or not the window answered it.
{
  printf '(zone)\t%s\t0\n' "$domain"
  for host in "${resolvers[@]}"; do
    ask "$host"
    fetch "$host"
  done
} |
  awk -F'\t' -v OFS='\t' '
    function ends(s, t) { return length(s) > length(t) && substr(s, length(s) - length(t) + 1) == t }
    $1 == "(zone)" { zone[$2]; next }
    { n[$1 FS $2]++; b[$1 FS $2] += $3 }
    # Relabelled once every page has named its zones. A registrable domain
    # can be the parent of a zone.
    END {
      for (k in n) {
        split(k, f, FS)
        d = f[2]
        for (z in zone) if (d == z || ends(d, "." z) || ends(z, "." d)) { d = "(local name)"; break }
        m[f[1] FS d] += n[k]
        c[f[1] FS d] += b[k]
      }
      for (k in m) print k, m[k], c[k]
    }
  ' >"$counts"

# Segments in VLAN order, then the resolvers' own lookups and anything from
# an address in no segment, as dns-top-domains.jq labels them.
mapfile -t order < <(
  jq -r '.segments | to_entries | map(select(.value.logQueries != false)) | sort_by(.value.id) | .[].key' <<<"$net"
  echo "resolvers themselves"
  echo "no segment"
)
hidden=$(jq -r '[.segments | to_entries[] | select(.value.logQueries == false) | .key] | join(", ")' <<<"$net")

names=registrable
[[ $full == false ]] || names=whole
echo "# Top domains per segment"
echo
echo "From the query logs on ${resolvers[*]}: about the newest $max queries on each (0 is all), as $names domain names."
[[ ${#exclude[@]} -eq 0 ]] || echo "Counted as (excluded): ${exclude[*]}, and their subdomains."
[[ -z $hidden ]] || echo "Left out entirely, by logQueries in lib/net.nix: $hidden."

# Most queried first within each segment, so the first --top rows are the top.
sort -t$'\t' -k1,1 -k3,3nr -k2,2 -o "$counts" "$counts"
for seg in "${order[@]}"; do
  awk -F'\t' -v s="$seg" -v top="$top" '
    $1 != s { next }
    { total += $3; blocked += $4; domains++ }
    domains <= top { row[domains] = sprintf("| %d | %d | %s |", $3, $4, $2) }
    END {
      if (domains == 0) exit
      shown = domains < top ? domains : top
      printf "\n## %s\n\n%d queries, %.1f%% blocked, across %d domains. The top %d:\n\n", s, total, 100 * blocked / total, domains, shown
      print "| Queries | Blocked | Domain |"
      print "|---:|---:|---|"
      for (i = 1; i <= shown; i++) print row[i]
    }
  ' "$counts"
done
