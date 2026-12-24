# Alerts over the fleet's metrics and journals, on the collector: vmalert
# evaluates the rules in ./alert-rules.nix against VictoriaMetrics, vmalert-logs
# those in ./log-alert-rules.nix against VictoriaLogs (./logs.nix), and
# Alertmanager delivers what fires to the ntfy topic the phone follows, the
# one modules/alerts.nix already posts to. Imported by modules/metrics.nix.
# docs/observability.md is the runbook.
#
# Delivery. ntfy.sh formats Alertmanager's webhook itself
# (`?template=alertmanager`), so nothing runs between the two. Each severity is
# a receiver of its own, which differs only in the priority it asks ntfy for.
# The URLs are sops templates over the `ntfy-url` and `healthchecks-ping-key`
# secrets core5 already holds, handed to Alertmanager as systemd credentials
# and read through `url_file`, so the topic never reaches the store or the
# process list.
#
# One push per incident. Alertmanager groups by alert name, so a fault seen on
# several hosts at once is one push, and a host joining the group later is
# another. It never sends a resolution, and repeats a push only after 30 days
# of the same alerts still firing; the notification log that remembers what was
# sent is kept for 31, since at its default of 5 days an unresolved alert would
# push again every 5 days. vmalert writes each alert's state to the store and
# reads it back at start, so a restart does not reset an alert's `for` and send
# it again as a new one.
#
# What leaves the house is the whole webhook body, which the ntfy template
# formats: each alert's labels and annotations, held to names in the two rule
# files, and the services' own URLs, which are set here to loopback addresses
# rather than left to default to the host's name.
#
# What this cannot see is core5 itself failing, or the WAN: an alert that
# cannot leave the house arrives when it can. The Watchdog covers both from
# outside, through healthchecks.io, and fleetAlerts covers each service here
# failing to start (hosts/core5).
{
  config,
  lib,
  pkgs,
  hostname,
  net,
  ...
}:
let
  # The store itself, not vmauth in front of it (modules/metrics.nix), since
  # vmalert writes its alerts' state there.
  vm = "http://127.0.0.1:${toString net.ports.victoriaMetricsStore}";
  vmalertAddress = "127.0.0.1:${toString net.ports.vmalert}";
  vmalertLogsAddress = "127.0.0.1:${toString net.ports.vmalertLogs}";
  alertmanagerAddress = "127.0.0.1:${toString net.ports.alertmanager}";
  ph = config.sops.placeholder;

  # Where node_exporter's textfile collector reads (modules/node-exporter.nix),
  # for main's head, below.
  textfileDir = "/run/fleet-metrics";

  # The repository the Pis upgrade from. Its default branch is what they run
  # after a good night, so RevisionBehind compares against its head.
  upgradeFlake = config.system.autoUpgrade.flake;
  flakePrefix = "git+ssh://git@github.com/";
  flakeSuffix = "?ref=main";
  repo = lib.removeSuffix flakeSuffix (lib.removePrefix flakePrefix upgradeFlake);

  rules = import ./alert-rules.nix { inherit lib net hostname; };

  # Each receiver's URL, as a credential Alertmanager reads at each push.
  urls = {
    critical = "${ph.ntfy-url}?template=alertmanager&priority=high";
    warning = "${ph.ntfy-url}?template=alertmanager";
    info = "${ph.ntfy-url}?template=alertmanager&priority=low";
    # A check named for this host, like modules/alerts.nix's, created by its
    # first ping. Its period is set by hand (docs/observability.md).
    watchdog = "https://hc-ping.com/${ph.healthchecks-ping-key}/${hostname}-metrics-watchdog?create=1";
  };
  credential = name: "/run/credentials/alertmanager.service/${name}";
  receiver = name: {
    inherit name;
    webhook_configs = [
      {
        url_file = credential name;
        send_resolved = false;
      }
    ];
  };

  # main's head, for RevisionBehind. Read as the upgrade reads it, over SSH
  # with this host's flake key and GitHub's pinned host key. The ssh_config
  # block in ./nix-config-key.nix is root's alone, so the settings are given
  # here. A failed read leaves the last one in place, with its time.
  mainRevision = pkgs.writeShellApplication {
    name = "fleet-main-revision";
    runtimeInputs = with pkgs; [
      coreutils
      gitMinimal
      openssh
    ];
    text = ''
      export GIT_SSH_COMMAND="ssh -F /dev/null -i $CREDENTIALS_DIRECTORY/flake-key ${
        lib.concatMapStringsSep " " (o: "-o ${o}") [
          "IdentitiesOnly=yes"
          "BatchMode=yes"
          "UserKnownHostsFile=${pkgs.writeText "github-known-hosts" config.nixConfigKey.knownHosts}"
          "GlobalKnownHostsFile=/dev/null"
          "StrictHostKeyChecking=yes"
          "HostKeyAlgorithms=ssh-ed25519"
          "ConnectTimeout=30"
        ]
      }"
      line=$(timeout 60 git ls-remote ssh://git@github.com/${repo} refs/heads/main)
      head=''${line%%[[:space:]]*}
      if ! [[ $head =~ ^[0-9a-f]{40}$ ]]; then
        echo "GitHub's answer is not a commit hash" >&2
        exit 1
      fi

      tmp=$(mktemp -p ${textfileDir})
      {
        echo '# HELP fleet_main_revision_info The head of the default branch the Pis upgrade from.'
        echo '# TYPE fleet_main_revision_info gauge'
        printf 'fleet_main_revision_info{revision="%s"} 1\n' "$head"
        echo '# HELP fleet_main_revision_checked_timestamp_seconds When that head was read.'
        echo '# TYPE fleet_main_revision_checked_timestamp_seconds gauge'
        echo "fleet_main_revision_checked_timestamp_seconds $(date +%s)"
      } >"$tmp"
      chmod 0644 "$tmp"
      mv "$tmp" ${textfileDir}/main.prom
    '';
  };
in
{
  imports = [ ./nix-config-key.nix ];

  assertions = [
    {
      assertion = lib.hasPrefix flakePrefix upgradeFlake && lib.hasSuffix flakeSuffix upgradeFlake;
      message = ''
        modules/alerting.nix reads main's head from GitHub, for RevisionBehind,
        but system.autoUpgrade.flake is "${upgradeFlake}", not
        ${flakePrefix}<owner>/<repo>${flakeSuffix}.
      '';
    }
  ];

  services.vmalert.instances."" = {
    enable = true;
    inherit rules;
    settings = {
      "datasource.url" = vm;
      "notifier.url" = [ "http://${alertmanagerAddress}" ];
      # Its alerts' state, written to the store and read back at start.
      "remoteWrite.url" = vm;
      "remoteRead.url" = vm;
      evaluationInterval = "30s";
      httpListenAddr = vmalertAddress;
      # The link each alert carries, which would otherwise name the host.
      "external.url" = "http://${vmalertAddress}";
    };
  };

  # One datasource each, so the journals' rules run apart. Its alerts are
  # written to the store beside the other's, for the Alerting dashboard; none
  # has a `for` to restore, so it reads nothing back.
  services.vmalert.instances.logs = {
    enable = true;
    rules = import ./log-alert-rules.nix { inherit net; };
    settings = {
      "datasource.url" = "http://127.0.0.1:${toString net.ports.victoriaLogs}";
      "notifier.url" = [ "http://${alertmanagerAddress}" ];
      "remoteWrite.url" = vm;
      httpListenAddr = vmalertLogsAddress;
      "external.url" = "http://${vmalertLogsAddress}";
    };
  };

  services.prometheus.alertmanager = {
    enable = true;
    listenAddress = "127.0.0.1";
    port = net.ports.alertmanager;
    webExternalUrl = "http://${alertmanagerAddress}";
    extraFlags = [
      # Clustering is on by default, gossiping on every address, and there is
      # one Alertmanager.
      "--cluster.listen-address="
      # Past the longest repeat interval below, or an alert still firing would
      # be forgotten and pushed again.
      "--data.retention=744h"
    ];
    configuration = {
      route = {
        receiver = "warning";
        group_by = [ "alertname" ];
        # Long enough for alerts with one cause to arrive together.
        group_wait = "30s";
        group_interval = "5m";
        repeat_interval = "30d";
        routes = [
          {
            # A ping every 5 minutes, or a little more, against a check
            # whose period is 15.
            matchers = [ ''alertname="Watchdog"'' ];
            receiver = "watchdog";
            group_wait = "10s";
            group_interval = "1m";
            repeat_interval = "5m";
          }
          {
            # The host's own user logging in from an admin machine, which is
            # routine: one push for a session across hosts, and one an hour at
            # most while logins go on. Each holds an hour
            # (./log-alert-rules.nix), past either wait, so none has resolved
            # before its push. From elsewhere it is critical, below.
            matchers = [ ''alertname="HostUserLogin"'' ];
            receiver = "info";
            group_wait = "15m";
            group_interval = "1h";
          }
          {
            matchers = [ ''severity="critical"'' ];
            receiver = "critical";
          }
          {
            matchers = [ ''severity="info"'' ];
            receiver = "info";
          }
        ];
      };
      receivers = map receiver (lib.attrNames urls);
      inhibit_rules = [
        {
          # A host that is down says nothing else worth hearing.
          source_matchers = [ ''alertname="HostDown"'' ];
          target_matchers = [ ''alertname!~"HostDown|Watchdog"'' ];
          equal = [ "instance" ];
        }
        {
          # With the WAN down, every recursion fails and the exit tunnel with it.
          source_matchers = [ ''alertname="WanDown"'' ];
          target_matchers = [ ''alertname=~"ResolverFailing|ExitTunnelDown"'' ];
        }
      ];
    };
  };

  sops.secrets.ntfy-url = { };
  sops.secrets.healthchecks-ping-key = { };
  sops.templates = lib.mapAttrs' (
    name: url:
    lib.nameValuePair "alertmanager-${name}-url" {
      content = url;
      restartUnits = [ "alertmanager.service" ];
    }
  ) urls;

  systemd.services.alertmanager.serviceConfig.LoadCredential = lib.mapAttrsToList (
    name: _: "${name}:${config.sops.templates."alertmanager-${name}-url".path}"
  ) urls;

  systemd.services.vmalert = {
    after = [ "victoriametrics.service" ];
    serviceConfig = import ../lib/hardening.nix;
  };
  systemd.services.vmalert-logs = {
    after = [
      "victorialogs.service"
      "victoriametrics.service"
    ];
    serviceConfig = import ../lib/hardening.nix;
  };

  # Each answers its own metrics, which the store keeps beside its own.
  # vmalert-logs is not one of ScrapeDown's exceptions, so vmalert says when
  # it stops answering.
  services.victoriametrics.prometheusConfig.scrape_configs =
    map
      (
        { job, address }:
        {
          job_name = job;
          static_configs = [
            {
              targets = [ address ];
              labels.instance = hostname;
            }
          ];
        }
      )
      [
        {
          job = "vmalert";
          address = vmalertAddress;
        }
        {
          job = "vmalert-logs";
          address = vmalertLogsAddress;
        }
        {
          job = "alertmanager";
          address = alertmanagerAddress;
        }
      ];

  systemd.services.fleet-main-revision = {
    description = "Read the head of the branch the Pis upgrade from, for node_exporter";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = import ../lib/hardening.nix // {
      Type = "oneshot";
      ExecStart = lib.getExe mainRevision;
      # As modules/node-exporter.nix's facts, into the same directory.
      User = config.services.prometheus.exporters.node.user;
      # The key is root's alone, and this unit gets a copy: reading main's head
      # takes the same access as the upgrade, and the key opens this
      # repository alone, read-only.
      LoadCredential = "flake-key:${config.nixConfigKey.path}";
      RuntimeDirectory = baseNameOf textfileDir;
      RuntimeDirectoryMode = "0755";
      RuntimeDirectoryPreserve = true;
    };
  };
  systemd.timers.fleet-main-revision = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "30min";
    };
  };
}
