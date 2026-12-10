# The systemd sandboxing these fleet services start from, kept in one place so
# they cannot drift apart:
#
#   modules/adguardhome.nix    AdGuard's query counts for node_exporter
#   modules/alerting.nix       vmalert, and the read of main's head
#   modules/alerts.nix         the notify and heartbeat oneshots
#   modules/logs.nix           VictoriaLogs and its vmauths
#   modules/metrics.nix        VictoriaMetrics, vmauth and Grafana
#   modules/node-exporter.nix  the host-status facts for node_exporter
#   modules/offbox-push.nix    each backup push
#   modules/proxy.nix          Caddy, and lego for its certificate
#   hosts/gate/exit.nix        the exit tunnel's failover watchdog
#   hosts/gate/govee.nix       smcroute
#   hosts/gate/metrics.nix     gate's WAN lease, WireGuard and exit tunnel
#   hosts/gate/trusted-clients.nix  devices new to trusted, from Kea's leases
#   hosts/vault/offsite.nix    the offsite drives' last backups
#   hosts/vault/immich.nix     Immich's last database dump
#   hosts/vault/navidrome.nix  Navidrome's last backup
#
# Each merges this into its serviceConfig with `//` and keeps its own settings,
# and its reasons for them, beside it. Plain data rather than a module, so a
# unit that cannot take one of these overrides it in its own attrset.
#
# ProtectSystem=strict makes the whole filesystem read-only to the unit, so a
# service that writes anywhere needs a StateDirectory, RuntimeDirectory or
# ReadWritePaths of its own.
{
  NoNewPrivileges = true;
  ProtectSystem = "strict";
  ProtectHome = true;
  PrivateTmp = true;
  ProtectKernelTunables = true;
  ProtectControlGroups = true;
  RestrictNamespaces = true;
  RestrictSUIDSGID = true;
}
