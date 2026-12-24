# Observability

What watches the fleet, on core5, and how to operate it. Its reasoning,
to each threshold's measurements, is in [the design record as it last
stood](https://github.com/nnorx/nix-config/blob/cf3fa4a/docs/observability.md).

Failed and missed jobs alert through `modules/alerts.nix` (README, "Alerts"),
which depends on nothing here.

## What runs

| Service | Listens on | Port in `lib/net.nix` | Module |
|---|---|---|---|
| VictoriaMetrics, the store | core5 loopback | `victoriaMetricsStore` | `modules/metrics.nix` |
| vmauth, metric reads alone | core5 loopback | `victoriaMetrics` | `modules/metrics.nix` |
| Grafana | core5 loopback | `grafana` | `modules/metrics.nix`, `modules/dashboards.nix`, `modules/proxy.nix` |
| vmalert | core5 loopback | `vmalert` | `modules/alerting.nix` |
| vmalert-logs | core5 loopback | `vmalertLogs` | `modules/alerting.nix` |
| Alertmanager | core5 loopback | `alertmanager` | `modules/alerting.nix` |
| blackbox exporter | core5 loopback | `blackboxExporter` | `modules/blackbox.nix` |
| smartctl_exporter | core5 loopback; vault's address | `smartctlExporter` | `modules/smartctl.nix` |
| node_exporter | Each target's address; gate's servers gateway | `nodeExporter` | `modules/node-exporter.nix` |
| Unbound exporter | core4's and lifeline's addresses | `unboundExporter` | `modules/unbound.nix` |
| Kea exporter | gate's servers gateway | `keaExporter` | `hosts/gate/metrics.nix` |
| VictoriaLogs, the fleet's journals | core5 loopback | `victoriaLogs` | `modules/logs.nix` |
| vmauth, uploads alone | core5's address | `victoriaLogsInsert` | `modules/logs.nix` |
| vmauth, log reads alone | core5 loopback | `victoriaLogsQuery` | `modules/logs.nix` |

Exporters on other hosts accept connections from core5's address alone.

The store keeps 12 months, and stops taking samples under 50 GiB free. Its
data and Grafana's database, in `/var/lib`, are not backed up: the dashboards
and datasource are provisioned from this repo, so losing either costs history
alone.

Grafana comes from `unstable`, and its migrations are one-way. Before rolling
core5 back past a Grafana upgrade, delete `/var/lib/grafana/data/grafana.db`.
Provisioning and sops recreate what it holds.

## Scrape targets

Every 30 seconds, and `probe-public-name` every 5 minutes. `instance` is the
host's name, or the address probed: a public resolver's for `probe-ping`, and
Quad9's (`encryptedResolvers`) for `probe-public-name`. To watch another host,
add it to `metricsTargets` in `lib/net.nix`.

| Job | Targets | Module |
|---|---|---|
| `node` | `metricsTargets`: core4, lifeline, core5, gate, vault | `modules/node-exporter.nix` |
| `unbound` | `resolvers`: core4, lifeline | `modules/unbound.nix` |
| `kea` | gate | `hosts/gate/metrics.nix` |
| `smartctl` | `driveHealthTargets` | `modules/smartctl.nix` |
| `probe-resolver` | Each resolver on port 53, through AdGuard, for `net.resolverProbe` | `modules/blackbox.nix` |
| `probe-ping` | `publicResolvers`, ICMP, out through gate | `modules/blackbox.nix` |
| `probe-https` | Each of `services`, its `probe` path at its host's address, by name | `modules/blackbox.nix` |
| `probe-public-name` | Each service's name, A and AAAA, at `encryptedResolvers` over DNS-over-TLS | `modules/blackbox.nix` |
| `victoriametrics`, `vmalert`, `alertmanager` | Themselves | `modules/metrics.nix`, `modules/alerting.nix` |

Facts no exporter has reach the store through node_exporter's textfile
collector, from `/run/fleet-metrics`:

| Metrics | Host | Written by | Every |
|---|---|---|---|
| `fleet_revision_info`, `fleet_root_device_info` | Every target | `fleet-metrics-facts` | 5 minutes |
| `fleet_wan_*`, `fleet_wireguard_last_handshake_timestamp_seconds`, `fleet_exit_*`, `fleet_kea_new_trusted_clients_*` | gate | `gate-metrics-facts`, the last from `gate-trusted-clients` | 30 seconds |
| `fleet_adguard_*`, from AdGuard's statistics and query log | core4, lifeline | `adguard-metrics` | 30 seconds |
| `fleet_main_revision_info`, `fleet_main_revision_checked_timestamp_seconds` | core5 | `fleet-main-revision`, `git ls-remote` against main | 30 minutes |
| `fleet_array_*` | vault | `fleet-btrfs` | 5 minutes |
| `fleet_tang_binding_*` | vault | `fleet-tang-binding` | A day |
| `fleet_offsite_*` | vault | `offsite-drive@`, and `fleet-offsite` at boot | Each drive's run |
| `fleet_immich_dump_last_timestamp_seconds` | vault | `fleet-immich` | An hour |

Metrics carry totals and names, never a client, a domain, a MAC address or a
drive's serial number. The scrape drops the last two, and AdGuard's leave out
the work segment (`tests/dns-metrics.nix`).

## Dashboards

Provisioned from `modules/dashboards.nix`, never edited in the UI.
`tests/grafana.nix` runs every panel's queries against the store.

| Dashboard | Answers |
|---|---|
| Fleet | Each host up and what it runs, CPU, memory, disk, temperature, network, public resolvers, drive health |
| DNS | Queries, blocked, SERVFAIL, timeouts, cache hits, latency, DNSSEC failures, sources up, resolvers answering core5 |
| DHCP | Pool used per segment, leases, messages, trouble, reclaimed leases, the exporter |
| Alerting | Firing and pending alerts, and the stack from rule evaluation to delivery, store ingest and scrapes |

`Watchdog` is left off Alerting's tables, since it always fires. A silenced
alert still shows as firing there: silences are Alertmanager's.

## Access

- **Grafana**, at `https://grafana.<domain>`, from admin machines.
- **vmui**, for ad hoc queries: `ssh -L <port>:127.0.0.1:<port> core5` with
  `ports.victoriaMetrics`, then `http://localhost:<port>/vmui`.
- **The `diag` login** queries each store through its vmauth alone
  (`modules/diag-login.nix`).
- **Admin paths** (deleting series, snapshots) take the key core5 makes at boot,
  at the store's own port, as root. `modules/metrics.nix` has the delete command.

Queries for Grafana's Explore view:

```
up{job="node"}                                              # 1 per host scraped
fleet_revision_info                                         # each host's revision
fleet_root_device_info                                      # each host's root device
node_network_carrier{instance="gate",device="wan"}          # 1 while the link is up
fleet_wan_addresses                                         # 1 while wan holds a lease
time() - fleet_wireguard_last_handshake_timestamp_seconds   # seconds since each handshake
```

A handshake timestamp of 0 means none since `wg0` came up.

## Logs

Each of `metricsTargets` uploads its journal to VictoriaLogs as it is written
(`modules/journal-upload.nix`), except Kea's and vault's library services',
which stay in journal namespaces on their hosts. An upload resumes from its
saved cursor, so lines written while core5 is down follow later; its first
start begins at the newest entry. The store keeps a year, at most 20 GiB, and
stops taking lines under 50 GiB free. Grafana has it as a datasource;
`fleet-ssh core5` asks vmauth:

```
curl -s http://127.0.0.1:<victoriaLogsQuery>/select/logsql/query --data-urlencode 'query=_time:1h _HOSTNAME:gate' | wc -l
```

## Alerts

```
exporters ──scrape──► VictoriaMetrics ◄──query── vmalert ──────┐
journals ───upload──► VictoriaLogs ◄─────query── vmalert-logs ─┴──► Alertmanager
                                                                          │
            ntfy.sh topic ◄── webhook, ?template=alertmanager ────────────┤
            hc-ping.com   ◄── Watchdog, every 5 minutes ──────────────────┘
```

Rules are in `modules/alert-rules.nix`, with their reasons, checked by
`tests/alert-rules.nix`; the journals' are in `modules/log-alert-rules.nix`,
checked by `tests/log-alerts.nix`. Every label and annotation leaves the house
in the push, so a rule names things and never quotes an address, a serial
number or a value.

- **Priority.** `critical` is high in ntfy, `warning` the default, `info` low. `HostUserLogin`
  pushes once an hour at most.
- **One push per incident.** Alertmanager groups by alert name and waits 30
  seconds, so one fault on several hosts is one push. A host joining later is a
  new push, at the next 5-minute flush. There is no resolved message, and no
  repeat until the same alerts have fired for 30 days. Restarting vmalert or
  Alertmanager sends nothing again (`tests/alerting.nix`).
- **Held back.** `HostDown` holds every other alert about the same host, and
  `WanDown` holds `ResolverFailing`.
- **The stack failing to start** (`victoriametrics`, `vmauth`, `vmalert`,
  `vmalert-logs`, `alertmanager`, `grafana`) pushes through
  `fleetAlerts.failure`, which depends on none of it.

### When one fires

For anything on a host, start with `fleet-ssh <host> host-status`: its
revision, root device, last upgrade and failed units.

| Alert | Fires when | Severity | First look |
|---|---|---|---|
| `HostDown` | A host's node_exporter scrape is 0 for 5 minutes | critical | `host-status`. No answer: power and link, then [recovery.md](recovery.md). Answering with no exporter: a generation older than node_exporter, so check its root device |
| `ScrapeDown` | Any other scrape but the stack's own is 0 for 10 minutes, or every target of a probe job | warning | `systemctl status prometheus-<job>-exporter` on that host; the blackbox exporter for a probe job, on core5 |
| `WanDown` | gate's `wan` has no carrier, no lease or no default route, or both public resolvers fail pings, for 2 minutes | critical | The queries above show which. It arrives once the WAN is back; the Watchdog's silence is what arrives in time |
| `ExitTunnelDown` | No exit tunnel handshake for 5 minutes, for 3 | warning; critical once a segment or the resolvers ride it | `journalctl -u exit-tunnel` on gate |
| `ExitBypassOpen` | An exit bypass is open | warning | Close it once the tunnel is back |
| `ExitLeakWhileUp` | Leak drops in every 2 minutes for 5, tunnel up | critical | `ip rule` and table `exit` on gate; or a client reaching an address on `wan`'s own subnet |
| `ResolverFailing` | A resolver fails its probe, or over 5% of at least 100 answers in 15 minutes are SERVFAIL, for 5 minutes | critical | DNS dashboard: answering, then SERVFAIL. `systemctl status adguardhome unbound` on the host |
| `AdGuardStatsMissing` | `fleet_adguard_up` is 0 for 30 minutes | warning | `journalctl -u adguard-metrics` on the host. DNS works; `SecurityListBlocked` is blind |
| `SecurityListBlocked` | A security list blocked a lookup within 15 minutes | warning | Its query log |
| `ServiceDown` | A service fails its HTTPS probe for 5 minutes | warning | `systemctl status caddy` and the service on its host. All of a host's failing: the proxy |
| `CertificateExpiring` | A host's certificate has under 14 days left | warning | `journalctl -u services-certificate` on the host. At expiry, `ServiceDown` takes over |
| `PublicNameAnswered` | Public DNS answers a service's name twice in 20 minutes | critical | Revoke the DNS token, then look at the zone |
| `ConntrackPressure` | gate's table is over 80% of its limit for 10 minutes | warning | Fleet dashboard, Network: what is suddenly busy |
| `DhcpPoolLow` | A segment's pool is over 90% leased for 15 minutes | warning | DHCP dashboard. Widen the pool in `lib/net.nix`, or find what is taking leases |
| `NewTrustedClient` | A device new to trusted leased in 15 minutes | warning | `sudo journalctl --namespace=kea` on gate |
| `RouterFactsStale` | `gate.prom` over 2 minutes old or missing, for 3 | warning | `journalctl -u gate-metrics-facts` on gate |
| `TrustedClientCountStale` | New-device count over 5 minutes old or missing, for 5, `gate.prom` fresh | warning | `journalctl -u gate-trusted-clients` on gate |
| `DiskFilling` | A filesystem is over 85% full, or over half full and predicted full in 3 days, for an hour | warning | `df -h` on the host |
| `HostHot` | A thermal zone is above 75°C for 15 minutes | warning | Fleet dashboard. Airflow and load |
| `DriveFailing` | A critical warning, a failed SMART verdict, spare under the drive's threshold, or a new media error, for 5 minutes | critical | Fleet dashboard, drive panels. Treat it as failing: check the off-box backups, then replace it |
| `DriveWearing` | Over 80% of rated endurance used, for an hour | warning | Buy a replacement. It stays firing |
| `DriveSectorsFailing` | A SATA drive's bad sectors rose in a day | warning | As `DriveFailing` |
| `DriveUnread` | Fewer drives read than listed, for 15 minutes | warning | `journalctl -u prometheus-smartctl-exporter` on the host |
| `ArrayDegraded` | vault's array unmounted or short a drive, for 5 minutes | critical | vault.md, "A drive fails" |
| `ArrayErrors` | An array drive's error counters rose in the hour | warning | `btrfs device stats /srv/top` on vault |
| `ArrayStateStale` | The array's state unwritten for 15 minutes | warning | `journalctl -u fleet-btrfs` on vault |
| `TangBindingStale` | vault's binding no longer matches a Tang server | warning | Renew it, in vault.md |
| `InterfaceErrors` | Link (not tunnel) errors in every 10 minutes for 30 | warning | Fleet dashboard, Network. Cable, port, driver |
| `LinkFlapping` | A link to the switch, or gate's `wan`, dropped over 5 times in the hour | warning | Every host at once: the switch (unifi.md, "Device firmware"). One: its cable or port |
| `RevisionBehind` | A Pi differs from main's head for 36 hours, `deployedByHand` hosts for 7 days | warning | `host-status`. On a Pi, `journalctl -u nixos-upgrade`; otherwise deploy it |
| `RevisionCheckStale` | main's head unread for 6 hours | warning | `journalctl -u fleet-main-revision` on core5. `RevisionBehind` judges no host until it clears |
| `WireGuardPeerSilent` | A peer has not connected in 90 days | info | Review it, or revoke it in `lib/wireguard-keys.nix` |
| `ScrubStale` | No completed array scrub in 40 days | warning | `btrfs scrub status /srv/top` on vault |
| `BackupStale` | No offsite drive run in 35 days, or one drive in 70 | warning | Plug in the drive that is due (vault.md, "Offsite drives") |
| `OffsiteDriveFilling` | An offsite drive over 80% full | warning | A bigger pair, or a shorter `--keep-last` |
| `ImmichDumpStale` | Immich has dumped no database in 2 days | warning | `sudo journalctl --namespace=library -u immich-server` on vault, and `/srv/photos/backups` |
| `NavidromeBackupStale` | Navidrome has made no backup in 2 days | warning | `sudo journalctl --namespace=library -u navidrome` on vault, and `/srv/music/.navidrome` |
| `SnapshotStale` | A subvolume has no snapshot from the last 2 days | warning | `journalctl -u btrbk` on vault, and `ls /srv/snapshots` |
| `SudoFailed` | sudo refused a password in 15 minutes | critical | Its `sudo` lines, as in Logs |
| `HostUserLogin` | An SSH login as the host's user from an admin machine in the hour | info | Its `sshd-session` lines |
| `HostUserLoginUnknownSource` | The same from elsewhere, in 15 minutes | critical | The address, in its `sshd-session` lines. From gate, an admin machine off its reservation. Otherwise revoke its key in `lib/ssh-keys.nix` |
| `JournalSilent` | A host that sent lines in the day sent none for 30 minutes | warning | Its `systemd-journal-upload`, or core5's `victorialogs` when all are silent |
| `JournalUnknownHost` | Another name sent lines in the hour | warning | `_time:1h \| stats by (_HOSTNAME) count()` |
| `Watchdog` | Always | none | Routed to healthchecks.io alone, below |

`Watchdog` pings healthchecks.io every 5 minutes as `core5-metrics-watchdog`. When
they stop, healthchecks.io pushes through the same topic from outside the house,
without a reason: core5 is off or out of disk, or the path to delivery is
broken. Start with `fleet-ssh core5 host-status`, then the Alerting dashboard.
The check appears at its first ping with the one-day default; set its period to
15 minutes and grace to 5 by hand.

## CVE scan

Every Tuesday forge scans main (`hosts/forge/cve-scan.nix`), keeps the report
in `~/.local/state/cve-scan/`, and pushes the configs whose count of visible
findings changed, or "scan failed" after two tries.

## Secrets

**Grafana's `admin` password** is in sops on core5, and evaluation fails without
it. Grafana reads it only on first start, to create the account: change it later
in Grafana's profile page, then the secret to match with `secret-set core5
grafana-admin-password`.

**The `metrics` login** is how `adguard-metrics` reads AdGuard. Its password
and bcrypt hash are a pair in each resolver's sops file,
`adguard-metrics-password` and `adguard-metrics-hash`, and evaluation fails until
both are there. To make both, inside
`nix shell nixpkgs#sops nixpkgs#jq nixpkgs#openssl nixpkgs#apacheHttpd`:

```bash
for h in core4 lifeline; do
  pw=$(openssl rand -hex 32)
  printf '"%s"' "$pw" | sops set --value-stdin secrets/$h.yaml '["adguard-metrics-password"]'
  printf %s "$pw" | htpasswd -niBC 10 metrics | cut -d: -f2- | tr -d '\n' | jq -R . | sops set --value-stdin secrets/$h.yaml '["adguard-metrics-hash"]'
done; unset pw h
```

To check each pair without printing either half. The hash must be exactly
60 bytes: a stray newline or quote in it stops AdGuard starting.

```bash
for h in core4 lifeline; do
  hash=$(sops decrypt --extract '["adguard-metrics-hash"]' secrets/$h.yaml)
  n=$(sops decrypt --extract '["adguard-metrics-hash"]' secrets/$h.yaml | wc -c)
  [[ $n -eq 60 && $hash =~ '^\$2y\$10\$[./A-Za-z0-9]{53}$' ]] && echo "$h: hash shape ok" || echo "$h: hash shape BAD"
  sops decrypt --extract '["adguard-metrics-password"]' secrets/$h.yaml | htpasswd -vi =(printf 'metrics:%s\n' "$hash") metrics >/dev/null 2>&1 && echo "$h: pair matches" || echo "$h: pair MISMATCH"
done; unset hash n h
```
