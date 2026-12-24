# The alert rules in modules/alert-rules.nix, against series written here:
# each fires on the fault it is for, and stays quiet on the cases
# its comment argues it past. vmalert-tool runs them against a store
# of its own, in the build, with no VM.
#
# `nix build .#checks.x86_64-linux.alert-rules`. Seconds, not minutes; CI's
# vm-tests job builds it with the rest of `checks`.
#
# Series carry the labels the store gives them at scrape (modules/metrics.nix,
# hosts/gate/metrics.nix): `instance` is a host's name. Kea's subnets and pools
# are read from lib/net.nix, as Kea's own are.
{ pkgs, net }:
let
  inherit (pkgs) lib;
  seg = net.segments;

  rulesFor =
    net':
    pkgs.writeText "alert-rules.json" (
      builtins.toJSON (
        import ../modules/alert-rules.nix {
          inherit lib;
          net = net';
          hostname = net.metricsCollector;
        }
      )
    );
  rules = rulesFor net;
  idleRules = rulesFor (
    net
    // {
      exitSegments = [ ];
      exitResolvers = false;
    }
  );
  carriedRules = rulesFor (net // { exitSegments = [ "trusted" ]; });

  # The journals' rules, which vmalert-tool cannot run: tests/log-alerts.nix
  # raises each in VMs, and the dry run below parses their LogsQL.
  logRules = pkgs.writeText "log-alert-rules.json" (
    builtins.toJSON (import ../modules/log-alert-rules.nix { inherit net; })
  );

  # A series as vmalert-tool reads it: a selector and its values, one per
  # interval, in promtool's notation (`a+bxn` is n steps from a by b).
  series =
    name: labels: values:
    let
      pairs = lib.mapAttrsToList (k: v: ''${k}="${v}"'') labels;
    in
    {
      series = "${name}{${lib.concatStringsSep "," pairs}}";
      inherit values;
    };

  # The alerts expected at a time, or none when `alerts` is empty. Each is its
  # labels and its summary, which is checked whole: it is what reaches the
  # phone, and it names things rather than quoting values.
  expect = eval_time: alertname: groupname: alerts: {
    inherit eval_time alertname groupname;
    exp_alerts = map (a: {
      exp_labels = removeAttrs a [ "summary" ];
      exp_annotations.summary = a.summary;
    }) alerts;
  };

  node = instance: {
    job = "node";
    inherit instance;
  };

  # A drive on core5, as modules/metrics.nix scrapes it: by its kernel name,
  # with no serial number.
  drive = device: {
    job = "smartctl";
    instance = "core5";
    inherit device;
  };
  driveFailing = device: {
    instance = "core5";
    inherit device;
    severity = "critical";
    summary = "${device} on core5 says it is failing: a critical warning, a failed SMART verdict, spare under its threshold, or new media errors.";
  };
  # A SATA drive's attribute on vault, by its id, as its raw count.
  sectors = device: id: {
    job = "smartctl";
    instance = "vault";
    inherit device;
    attribute_id = id;
    attribute_value_type = "raw";
  };

  # vault's textfile series: an array member by its crypttab name, a Tang
  # server by its host's.
  vaultDevice = device: node "vault" // { inherit device; };
  tangServer = server: node "vault" // { inherit server; };
  arrayDegraded = {
    instance = "vault";
    severity = "critical";
    summary = "The array on vault is not mounted, or a drive is missing from it.";
  };
  arrayState = node "vault" // {
    file = "/run/fleet-metrics/array.prom";
  };
  arrayStateStale = {
    instance = "vault";
    severity = "warning";
    summary = "The array's state on vault has not been written for 15 minutes, so ArrayDegraded and ArrayErrors see nothing change.";
  };

  # Kea's series for one segment's subnet and its one pool, as the exporter
  # writes both.
  kea =
    name: assigned:
    let
      s = seg.${name};
      subnet = {
        instance = "gate";
        job = "kea";
        operation = "dhcp4";
        subnet = s.subnet;
        subnet_id = toString s.id;
      };
      pool = subnet // {
        pool = "${s.pool.first}-${s.pool.last}";
      };
    in
    [
      (series "kea_dhcp4_addresses_assigned_total" (subnet // { pool = ""; }) "${toString assigned}x20")
      (series "kea_dhcp4_addresses_total" (subnet // { pool = ""; }) "141x20")
      (series "kea_dhcp4_addresses_assigned_total" pool "${toString assigned}x20")
      (series "kea_dhcp4_addresses_total" pool "141x20")
    ];

  # Unbound's answers by code, as counters rising by so many a minute.
  answers =
    instance: perMinute:
    lib.mapAttrsToList (
      rcode: n:
      series "unbound_answer_rcodes_total" {
        job = "unbound";
        inherit instance rcode;
      } "0+${toString n}x40"
    ) perMinute;
  # The service probes' series, as modules/blackbox.nix labels them: by the
  # service's host, and by the public resolver's address.
  https = instance: service: {
    job = "probe-https";
    inherit instance service;
  };
  publicName = instance: service: type: {
    job = "probe-public-name";
    inherit instance service type;
  };
  answered = service: {
    instance = net.metricsCollector;
    inherit service;
    severity = "critical";
    summary = "Public DNS has a record for ${service}, which nothing here publishes.";
  };

  # PublicNameAnswered, at the probes' own cadence: a sample every 5 minutes,
  # and an evaluation every 30 seconds.
  probes =
    let
      first = (lib.head net.encryptedResolvers).ip;
      second = (lib.last net.encryptedResolvers).ip;
    in
    [
      # One resolver answers photos' A from 20 minutes in, and keeps
      # answering: quiet after the first answer, firing after the second.
      # AAAA and the other address have no record.
      {
        interval = "5m";
        input_series = [
          (series "probe_dns_answer_rrs" (publicName first "photos" "A") "0x3 1x6")
          (series "probe_dns_answer_rrs" (publicName first "photos" "AAAA") "0x9")
          (series "probe_dns_answer_rrs" (publicName second "photos" "A") "0x9")
        ];
        alert_rule_test = [
          (expect "21m" "PublicNameAnswered" "fleet" [ ])
          (expect "27m" "PublicNameAnswered" "fleet" [ (answered "photos") ])
          (expect "45m" "PublicNameAnswered" "fleet" [ (answered "photos") ])
        ];
      }
      # One answer, then none: a stray answer alone.
      {
        interval = "5m";
        input_series = [
          (series "probe_dns_answer_rrs" (publicName first "music" "A") "0x3 1 0x5")
        ];
        alert_rule_test = [
          (expect "21m" "PublicNameAnswered" "fleet" [ ])
          (expect "27m" "PublicNameAnswered" "fleet" [ ])
          (expect "40m" "PublicNameAnswered" "fleet" [ ])
        ];
      }
      # A series answering from its first probe: one sample is not two.
      {
        interval = "5m";
        input_series = [
          (series "probe_dns_answer_rrs" (publicName first "music" "AAAA") "1x4")
        ];
        alert_rule_test = [
          (expect "2m" "PublicNameAnswered" "fleet" [ ])
          (expect "7m" "PublicNameAnswered" "fleet" [ (answered "music") ])
        ];
      }
      # A record answered from the start, one probe timing out among the
      # answers, then the record gone: the timeout does not end the alert, and
      # it ends once the window holds fewer than two answers.
      {
        interval = "5m";
        input_series = [
          (series "probe_dns_answer_rrs" (publicName second "grafana" "A") "1x2 0 1x2 0x8")
        ];
        alert_rule_test = [
          (expect "12m" "PublicNameAnswered" "fleet" [ (answered "grafana") ])
          (expect "17m" "PublicNameAnswered" "fleet" [ (answered "grafana") ])
          (expect "35m" "PublicNameAnswered" "fleet" [ (answered "grafana") ])
          (expect "47m" "PublicNameAnswered" "fleet" [ ])
        ];
      }
      # Every probe failing, with no answer: a timeout, or the way out down.
      {
        interval = "5m";
        input_series =
          map (r: series "probe_success" (publicName r.ip "photos" "A") "0x10") net.encryptedResolvers
          ++ map (
            r: series "probe_dns_answer_rrs" (publicName r.ip "photos" "A") "0x10"
          ) net.encryptedResolvers;
        alert_rule_test = [
          (expect "45m" "PublicNameAnswered" "fleet" [ ])
        ];
      }
    ];

  resolverUp =
    instance:
    series "probe_success" {
      job = "probe-resolver";
      inherit instance;
    } "1x40";

  # gate's textfile, by the path node_exporter reports.
  gateFacts = node "gate" // {
    file = "/run/fleet-metrics/gate.prom";
  };
  routerFactsStale = {
    instance = "gate";
    severity = "warning";
    summary = "gate's WAN, WireGuard, exit tunnel and new-device metrics have not been written for 2 minutes, so the alerts on them see nothing change.";
  };
  countStale = {
    instance = "gate";
    severity = "warning";
    summary = "gate has not counted new trusted devices for 5 minutes, so NewTrustedClient sees none.";
  };

  exitIdle = {
    instance = "gate";
    severity = "warning";
    summary = "gate's exit tunnel has not handshaken for 5 minutes. Nothing rides it yet.";
  };

  # ExitTunnelDown follows whether anything rides the tunnel, so it is checked
  # both ways, whatever lib/net.nix says today: a warning while nothing is
  # tunneled, critical once a segment is.
  exitIdleTests = [
    # ExitTunnelDown: a handshake 90 seconds old throughout is a live tunnel.
    {
      interval = "1m";
      input_series = [
        (series "fleet_exit_last_handshake_timestamp_seconds" (node "gate") "${atS (-90)}+60x20")
      ];
      alert_rule_test = [
        (expect "20m" "ExitTunnelDown" "fleet" [ ])
      ];
    }
    # The last handshake 5 minutes in, and none after: 5 minutes old at 10,
    # firing 3 later. The leak counter rises from 12, with the handshake
    # stale, which is the fail-closed drop.
    {
      interval = "1m";
      input_series = [
        (series "fleet_exit_last_handshake_timestamp_seconds" (node "gate") "${atS 0}+60x5 ${atS 300}x20")
        (series "fleet_exit_leak_dropped_packets_total" (node "gate") "0x11 1+1x14")
      ];
      alert_rule_test = [
        (expect "12m" "ExitTunnelDown" "fleet" [ ])
        (expect "15m" "ExitTunnelDown" "fleet" [ exitIdle ])
        (expect "25m" "ExitLeakWhileUp" "fleet" [ ])
      ];
    }
    # gate reboots 5 minutes in and the tunnel never handshakes again, so it
    # reads 0 from 6. Quiet while the 0 is younger than 5 minutes, then the
    # same as a stale handshake.
    {
      interval = "1m";
      input_series = [
        (series "fleet_exit_last_handshake_timestamp_seconds" (node "gate") "${atS 0}+60x5 0x20")
      ];
      alert_rule_test = [
        (expect "10m" "ExitTunnelDown" "fleet" [ ])
        (expect "16m" "ExitTunnelDown" "fleet" [ exitIdle ])
      ];
    }
  ];
  exitCarriedTests = [
    {
      interval = "1m";
      input_series = [
        (series "fleet_exit_last_handshake_timestamp_seconds" (node "gate") "${atS 0}+60x5 ${atS 300}x20")
      ];
      alert_rule_test = [
        (expect "15m" "ExitTunnelDown" "fleet" [
          {
            instance = "gate";
            severity = "critical";
            summary = "gate's exit tunnel has not handshaken for 5 minutes, so what it carries is offline.";
          }
        ])
      ];
    }
  ];

  # Minutes, evaluated every minute.
  short = [
    {
      interval = "1m";
      input_series = [
        (series "up" (node "core4") "1 1 0x10")
        (series "up" (node "lifeline") "1x12")
      ];
      alert_rule_test = [
        (expect "6m" "HostDown" "fleet" [ ])
        (expect "9m" "HostDown" "fleet" [
          {
            instance = "core4";
            severity = "critical";
            summary = "core4 has not answered a scrape for 5 minutes.";
          }
        ])
      ];
    }

    # ScrapeDown. core4's Unbound exporter stops, and the blackbox exporter's
    # DNS probes do, which is the exporter. gate's Kea exporter misses one
    # scrape, a restart. One public resolver's probe misses its scrapes and
    # the other's does not, so the exporter answers. vmalert's and
    # node_exporter's are not this rule's.
    {
      interval = "1m";
      input_series = [
        (series "up" {
          job = "unbound";
          instance = "core4";
        } "1x2 0x20")
        (series "up" {
          job = "kea";
          instance = "gate";
        } "1x5 0 1x15")
        (series "up" {
          job = "probe-ping";
          instance = lib.head net.publicResolvers;
        } "0x22")
        (series "up" {
          job = "probe-ping";
          instance = lib.last net.publicResolvers;
        } "1x22")
        (series "up" {
          job = "probe-resolver";
          instance = "core4";
        } "1x2 0x20")
        (series "up" {
          job = "probe-resolver";
          instance = "lifeline";
        } "1x2 0x20")
        (series "up" {
          job = "vmalert";
          instance = "core5";
        } "0x22")
        (series "up" (node "lifeline") "0x22")
      ];
      alert_rule_test = [
        (expect "8m" "ScrapeDown" "fleet" [ ])
        (expect "14m" "ScrapeDown" "fleet" [
          {
            instance = "core4";
            job = "unbound";
            severity = "warning";
            summary = "unbound on core4 has not answered a scrape for 10 minutes.";
          }
          {
            instance = "core5";
            job = "probe-resolver";
            severity = "warning";
            summary = "probe-resolver on core5 has not answered a scrape for 10 minutes.";
          }
        ])
      ];
    }

    # WanDown: the link goes, and with it the lease.
    {
      interval = "1m";
      input_series = [
        (series "node_network_carrier" (node "gate" // { device = "wan"; }) "1x4 0x10")
        (series "fleet_wan_addresses" (node "gate") "1x6 0x8")
        (series "fleet_wan_default_routes" (node "gate") "1x6 0x8")
      ];
      alert_rule_test = [
        (expect "10m" "WanDown" "fleet" [
          {
            instance = "gate";
            severity = "critical";
            summary = "gate's WAN is down: no link, no lease or no default route, or neither public resolver answers a ping.";
          }
        ])
      ];
    }
    # One public resolver not answering is that resolver; both is the house.
    {
      interval = "1m";
      input_series = map (
        ip:
        series "probe_success" {
          job = "probe-ping";
          instance = ip;
        } (if ip == lib.head net.publicResolvers then "0x20" else "1x5 0x15")
      ) net.publicResolvers;
      alert_rule_test = [
        (expect "6m" "WanDown" "fleet" [ ])
        (expect "10m" "WanDown" "fleet" [
          {
            instance = "gate";
            severity = "critical";
            summary = "gate's WAN is down: no link, no lease or no default route, or neither public resolver answers a ping.";
          }
        ])
      ];
    }

    # ExitBypassOpen, for one segment, at once.
    {
      interval = "1m";
      input_series = [
        (series "fleet_exit_bypass_open" (node "gate" // { segment = "trusted"; }) "0x10")
        (series "fleet_exit_bypass_open" (node "gate" // { segment = "resolvers"; }) "0x2 1x8")
      ];
      alert_rule_test = [
        (expect "2m" "ExitBypassOpen" "fleet" [ ])
        (expect "3m" "ExitBypassOpen" "fleet" [
          {
            instance = "gate";
            segment = "resolvers";
            severity = "warning";
            summary = "resolvers is bypassing gate's exit tunnel and leaves by the WAN until exit-bypass closes.";
          }
        ])
      ];
    }

    # ExitLeakWhileUp: drops from 5 minutes in, with the handshake fresh.
    {
      interval = "1m";
      input_series = [
        (series "fleet_exit_last_handshake_timestamp_seconds" (node "gate") "${atS 0}+60x20")
        (series "fleet_exit_leak_dropped_packets_total" (node "gate") "0x5 3+3x15")
      ];
      alert_rule_test = [
        (expect "8m" "ExitLeakWhileUp" "fleet" [ ])
        (expect "12m" "ExitLeakWhileUp" "fleet" [
          {
            instance = "gate";
            severity = "critical";
            summary = "gate dropped traffic from a tunneled segment headed for the WAN while the exit tunnel was up.";
          }
        ])
      ];
    }

    # ResolverFailing. lifeline stops answering its probe. core4 answers 5 a
    # minute, 3 of them SERVFAIL, but 75 in 15 minutes is under the floor of
    # 100. Its 5 a minute of `nodata` would lift it over, and do not count:
    # NOERROR already includes them.
    {
      interval = "1m";
      input_series = [
        (series "probe_success" {
          job = "probe-resolver";
          instance = "lifeline";
        } "1x5 0x30")
        (resolverUp "core4")
      ]
      ++ answers "core4" {
        NOERROR = 2;
        SERVFAIL = 3;
        nodata = 5;
      };
      alert_rule_test = [
        (expect "30m" "ResolverFailing" "fleet" [
          {
            instance = "lifeline";
            severity = "critical";
            summary = "lifeline is failing DNS: it does not answer core5's probe, or over 5% of its answers are SERVFAIL.";
          }
        ])
      ];
    }
    # Above the floor: 8 a minute, 120 in 15 minutes, one in 8 a SERVFAIL.
    {
      interval = "1m";
      input_series = [
        (resolverUp "core4")
      ]
      ++ answers "core4" {
        NOERROR = 7;
        SERVFAIL = 1;
      };
      alert_rule_test = [
        (expect "30m" "ResolverFailing" "fleet" [
          {
            instance = "core4";
            severity = "critical";
            summary = "core4 is failing DNS: it does not answer core5's probe, or over 5% of its answers are SERVFAIL.";
          }
        ])
      ];
    }
    # Busy and healthy: 1 in 50.
    {
      interval = "1m";
      input_series = [
        (resolverUp "core4")
      ]
      ++ answers "core4" {
        NOERROR = 49;
        SERVFAIL = 1;
      };
      alert_rule_test = [ (expect "30m" "ResolverFailing" "fleet" [ ]) ];
    }

    # AdGuard's statistics stop being read on core4, and on lifeline for 20
    # minutes, which is not long enough.
    {
      interval = "1m";
      input_series = [
        (series "fleet_adguard_up" (node "core4") "1x5 0x40")
        (series "fleet_adguard_up" (node "lifeline") "1x10 0x20 1x15")
      ];
      alert_rule_test = [
        (expect "25m" "AdGuardStatsMissing" "fleet" [ ])
        (expect "40m" "AdGuardStatsMissing" "fleet" [
          {
            instance = "core4";
            severity = "warning";
            summary = "AdGuard's statistics on core4 have not been read for 30 minutes.";
          }
        ])
      ];
    }

    # A security list blocks a lookup on core4 and holds it for 15 minutes;
    # lifeline blocks none.
    {
      interval = "1m";
      input_series = [
        (series "fleet_adguard_security_blocked" (
          node "core4" // { list = "Phishing Army"; }
        ) "0x5 1x15 0x10")
        (series "fleet_adguard_security_blocked" (node "lifeline" // { list = "Phishing Army"; }) "0x30")
      ];
      alert_rule_test = [
        (expect "3m" "SecurityListBlocked" "fleet" [ ])
        (expect "8m" "SecurityListBlocked" "fleet" [
          {
            instance = "core4";
            list = "Phishing Army";
            severity = "warning";
            summary = "core4 blocked a lookup on Phishing Army. Its query log names the device.";
          }
        ])
        (expect "25m" "SecurityListBlocked" "fleet" [ ])
      ];
    }

    # ServiceDown: photos fails its probe from 2 minutes in, music on the
    # same host passes, and grafana fails one probe alone.
    {
      interval = "1m";
      input_series = [
        (series "probe_success" (https "vault" "photos") "1x2 0x10")
        (series "probe_success" (https "vault" "music") "1x12")
        (series "probe_success" (https "core5" "grafana") "1x3 0 1x8")
      ];
      alert_rule_test = [
        (expect "6m" "ServiceDown" "fleet" [ ])
        (expect "8m" "ServiceDown" "fleet" [
          {
            instance = "vault";
            service = "photos";
            severity = "warning";
            summary = "photos on vault has failed its HTTPS probe for 5 minutes.";
          }
        ])
      ];
    }

    # CertificateExpiring: vault's certificate has 10 days left, core5's 30,
    # each read from every service on its host.
    {
      interval = "1m";
      input_series = [
        (series "probe_ssl_last_chain_expiry_timestamp_seconds" (https "vault" "photos")
          "${atS (10 * 86400)}x5"
        )
        (series "probe_ssl_last_chain_expiry_timestamp_seconds" (https "vault" "music")
          "${atS (10 * 86400)}x5"
        )
        (series "probe_ssl_last_chain_expiry_timestamp_seconds" (https "core5" "grafana")
          "${atS (30 * 86400)}x5"
        )
      ];
      alert_rule_test = [
        (expect "2m" "CertificateExpiring" "fleet" [
          {
            instance = "vault";
            severity = "warning";
            summary = "The services' certificate on vault expires in under 14 days.";
          }
        ])
      ];
    }

    # ScrapeDown covers the new probe jobs as the others: every target of
    # probe-https stops answering its scrape, and one of probe-public-name's.
    {
      interval = "1m";
      input_series = [
        (series "up" (https "vault" "photos") "1x2 0x20")
        (series "up" (https "core5" "grafana") "1x2 0x20")
        (series "up" (publicName (lib.head net.encryptedResolvers).ip "photos" "A") "0x22")
        (series "up" (publicName (lib.last net.encryptedResolvers).ip "photos" "A") "1x22")
      ];
      alert_rule_test = [
        (expect "14m" "ScrapeDown" "fleet" [
          {
            instance = "core5";
            job = "probe-https";
            severity = "warning";
            summary = "probe-https on core5 has not answered a scrape for 10 minutes.";
          }
        ])
      ];
    }

    {
      interval = "1m";
      input_series = [
        (series "node_nf_conntrack_entries" (node "gate") "100000x5 230000x15")
        (series "node_nf_conntrack_entries_limit" (node "gate") "262144x20")
      ];
      alert_rule_test = [
        (expect "10m" "ConntrackPressure" "fleet" [ ])
        (expect "18m" "ConntrackPressure" "fleet" [
          {
            instance = "gate";
            severity = "warning";
            summary = "gate's conntrack table is over 80% of its limit.";
          }
        ])
      ];
    }

    # iot's pool is 130 of 141 leased; trusted's 10. One alert, though Kea
    # reports iot twice, naming the segment and not the subnet or the pool.
    {
      interval = "1m";
      input_series = kea "iot" 130 ++ kea "trusted" 10;
      alert_rule_test = [
        (expect "17m" "DhcpPoolLow" "fleet" [
          {
            instance = "gate";
            segment = "iot";
            severity = "warning";
            summary = "The iot segment's DHCP pool on gate is over 90% leased.";
          }
        ])
      ];
    }

    # NewTrustedClient: one device at 5 minutes, held for 15.
    {
      interval = "1m";
      input_series = [
        (series "fleet_kea_new_trusted_clients_total" (node "gate") "0x5 1x30")
      ];
      alert_rule_test = [
        (expect "4m" "NewTrustedClient" "fleet" [ ])
        (expect "6m" "NewTrustedClient" "fleet" [
          {
            instance = "gate";
            severity = "warning";
            summary = "A device new to gate joined the trusted segment. gate's DHCP leases say which.";
          }
        ])
        (expect "22m" "NewTrustedClient" "fleet" [ ])
      ];
    }

    # A series the store first sees at 2, then a reset to 0: no device joined.
    {
      interval = "1m";
      input_series = [
        (series "fleet_kea_new_trusted_clients_total" (node "gate") "_x3 2x5 0x10")
      ];
      alert_rule_test = [
        (expect "4m" "NewTrustedClient" "fleet" [ ])
        (expect "10m" "NewTrustedClient" "fleet" [ ])
      ];
    }

    # gate's facts and its count, both written every minute: quiet. Then the
    # count arriving 2 minutes after the facts, as at boot: quiet too.
    {
      interval = "1m";
      input_series = [
        (series "up" (node "gate") "1x30")
        (series "node_textfile_mtime_seconds" (gateFacts) "${atS 0}+60x30")
        (series "fleet_kea_new_trusted_clients_updated_timestamp_seconds" (node "gate") "${atS 0}+60x30")
      ];
      alert_rule_test = [
        (expect "20m" "RouterFactsStale" "fleet" [ ])
        (expect "20m" "TrustedClientCountStale" "fleet" [ ])
      ];
    }
    {
      interval = "1m";
      input_series = [
        (series "up" (node "gate") "1x30")
        (series "node_textfile_mtime_seconds" (gateFacts) "${atS 0}+60x30")
        (series "fleet_kea_new_trusted_clients_updated_timestamp_seconds" (node "gate")
          "_x2 ${atS 120}+60x28"
        )
      ];
      alert_rule_test = [
        (expect "10m" "TrustedClientCountStale" "fleet" [ ])
      ];
    }

    # The facts last written 5 minutes in: 2 minutes old at 7, firing 3
    # later. The count read from them freezes with them, and only the facts
    # fire.
    {
      interval = "1m";
      input_series = [
        (series "up" (node "gate") "1x30")
        (series "node_textfile_mtime_seconds" (gateFacts) "${atS 0}+60x5 ${atS 300}x25")
        (series "fleet_kea_new_trusted_clients_updated_timestamp_seconds" (node "gate")
          "${atS 0}+60x5 ${atS 300}x25"
        )
      ];
      alert_rule_test = [
        (expect "9m" "RouterFactsStale" "fleet" [ ])
        (expect "12m" "RouterFactsStale" "fleet" [ routerFactsStale ])
        (expect "25m" "TrustedClientCountStale" "fleet" [ ])
      ];
    }

    # No facts at all while node_exporter answers. Then gate going down,
    # whose facts stop with its scrape: HostDown's, not this.
    {
      interval = "1m";
      input_series = [
        (series "up" (node "gate") "1x30")
      ];
      alert_rule_test = [
        (expect "1m" "RouterFactsStale" "fleet" [ ])
        (expect "5m" "RouterFactsStale" "fleet" [ routerFactsStale ])
        (expect "5m" "TrustedClientCountStale" "fleet" [ ])
      ];
    }
    {
      interval = "1m";
      input_series = [
        (series "up" (node "gate") "1x3 0x27")
        (series "node_textfile_mtime_seconds" (gateFacts) "${atS 0}+60x3 _x27")
      ];
      alert_rule_test = [
        (expect "20m" "RouterFactsStale" "fleet" [ ])
      ];
    }

    # The count last written 5 minutes in, under fresh facts: 5 minutes old
    # at 10, firing 5 later. Then no count at all.
    {
      interval = "1m";
      input_series = [
        (series "up" (node "gate") "1x30")
        (series "node_textfile_mtime_seconds" (gateFacts) "${atS 0}+60x30")
        (series "fleet_kea_new_trusted_clients_updated_timestamp_seconds" (node "gate")
          "${atS 0}+60x5 ${atS 300}x25"
        )
      ];
      alert_rule_test = [
        (expect "14m" "TrustedClientCountStale" "fleet" [ ])
        (expect "17m" "TrustedClientCountStale" "fleet" [ countStale ])
      ];
    }
    {
      interval = "1m";
      input_series = [
        (series "up" (node "gate") "1x30")
        (series "node_textfile_mtime_seconds" (gateFacts) "${atS 0}+60x30")
      ];
      alert_rule_test = [
        (expect "3m" "TrustedClientCountStale" "fleet" [ ])
        (expect "7m" "TrustedClientCountStale" "fleet" [ countStale ])
      ];
    }

    {
      interval = "1m";
      input_series = [
        (series "node_thermal_zone_temp" (
          node "lifeline"
          // {
            type = "cpu-thermal";
            zone = "0";
          }
        ) "60x2 76x20")
        (series "node_thermal_zone_temp" (
          node "gate"
          // {
            type = "x86_pkg_temp";
            zone = "1";
          }
        ) "70x22")
      ];
      alert_rule_test = [
        (expect "20m" "HostHot" "fleet" [
          {
            instance = "lifeline";
            severity = "warning";
            summary = "lifeline has been above 75°C for 15 minutes.";
          }
        ])
      ];
    }

    # gate's WAN port fails to send 3 frames a minute, throughout. core4's
    # port counts 200 damaged frames at once, a link renegotiating, and none
    # after. gate's wg0, a tunnel, refuses 3 packets a minute, throughout.
    {
      interval = "1m";
      input_series = [
        (series "node_network_transmit_errs_total" (node "gate" // { device = "wan"; }) "0+3x50")
        (series "node_network_receive_errs_total" (node "gate" // { device = "wan"; }) "0x50")
        (series "node_network_protocol_type" (node "gate" // { device = "wan"; }) "1x50")
        (series "node_network_receive_errs_total" (node "gate" // { device = "wg0"; }) "0+3x50")
        (series "node_network_transmit_errs_total" (node "gate" // { device = "wg0"; }) "0x50")
        (series "node_network_protocol_type" (node "gate" // { device = "wg0"; }) "65534x50")
        (series "node_network_transmit_errs_total" (node "core4" // { device = "end0"; }) "0x50")
        (series "node_network_receive_errs_total" (node "core4" // { device = "end0"; }) "0x5 200x45")
      ];
      alert_rule_test = [
        (expect "25m" "InterfaceErrors" "fleet" [ ])
        (expect "45m" "InterfaceErrors" "fleet" [
          {
            instance = "gate";
            device = "wan";
            severity = "warning";
            summary = "wan on gate has counted receive or transmit errors for 30 minutes.";
          }
        ])
      ];
    }

    # core4's link drops and returns every 2 minutes from 10 minutes in, 8
    # times. vault's does twice, a switch restarted by hand and once more. gate's
    # port for a wired client changes as often as core4's, and is not judged.
    {
      interval = "1m";
      input_series = [
        (series "node_network_carrier_changes_total" (
          node "core4" // { device = "end0"; }
        ) "1x10 2+1x15 17x70")
        (series "node_network_carrier_changes_total" (node "vault" // { device = "lan"; }) "1x10 3x10 5x75")
        (series "node_network_carrier_changes_total" (
          node "gate" // { device = "lan1"; }
        ) "1x10 2+1x15 17x70")
      ];
      alert_rule_test = [
        (expect "15m" "LinkFlapping" "fleet" [ ])
        (expect "30m" "LinkFlapping" "fleet" [
          {
            instance = "core4";
            device = "end0";
            severity = "warning";
            summary = "end0 on core4 has lost its link more than 5 times in an hour.";
          }
        ])
        (expect "95m" "LinkFlapping" "fleet" [ ])
      ];
    }

    # DriveFailing, one drive for each way to fail, from 3 minutes in: a
    # critical warning (reliability degraded), a failed SMART verdict, spare
    # under the drive's threshold, and one new media error, which counts for
    # an hour. The fifth is healthy, with 5 media errors from before the store
    # first saw it, which increase() would have counted as new, and the
    # temperature bit set for one reading.
    {
      interval = "1m";
      input_series = [
        (series "smartctl_device_critical_warning" (drive "nvme0n1") "0x3 4x80")
        (series "smartctl_device_smart_status" (drive "nvme1n1") "1x3 0x80")
        (series "smartctl_device_available_spare" (drive "nvme2n1") "100x3 9x80")
        (series "smartctl_device_available_spare_threshold" (drive "nvme2n1") "10x83")
        (series "smartctl_device_media_errors" (drive "nvme3n1") "2x3 3x80")
        (series "smartctl_device_critical_warning" (drive "nvme4n1") "0x5 2 0x77")
        (series "smartctl_device_smart_status" (drive "nvme4n1") "1x83")
        (series "smartctl_device_available_spare" (drive "nvme4n1") "100x83")
        (series "smartctl_device_available_spare_threshold" (drive "nvme4n1") "10x83")
        (series "smartctl_device_media_errors" (drive "nvme4n1") "5x83")
      ];
      alert_rule_test = [
        (expect "7m" "DriveFailing" "fleet" [ ])
        (expect "10m" "DriveFailing" "fleet" (
          map driveFailing [
            "nvme0n1"
            "nvme1n1"
            "nvme2n1"
            "nvme3n1"
          ]
        ))
        (expect "75m" "DriveFailing" "fleet" (
          map driveFailing [
            "nvme0n1"
            "nvme1n1"
            "nvme2n1"
          ]
        ))
      ];
    }

    # DriveWearing: one drive passes 80% at 10 minutes, and holds there past
    # the hour; another sits at 50.
    {
      interval = "1m";
      input_series = [
        (series "smartctl_device_percentage_used" (drive "nvme0n1") "79x10 81x80")
        (series "smartctl_device_percentage_used" (drive "nvme1n1") "50x90")
      ];
      alert_rule_test = [
        (expect "65m" "DriveWearing" "fleet" [ ])
        (expect "75m" "DriveWearing" "fleet" [
          {
            instance = "core5";
            device = "nvme0n1";
            severity = "warning";
            summary = "nvme0n1 on core5 has used over 80% of its rated endurance.";
          }
        ])
      ];
    }

    # DriveSectorsFailing: sdb reallocates two sectors at 5 minutes. sda's
    # pending count sits at 1, and sdb's power-on hours and normalized value
    # move, neither of which it reads.
    {
      interval = "1m";
      input_series = [
        (series "smartctl_device_attribute" (sectors "sda" "197") "1x60")
        (series "smartctl_device_attribute" (sectors "sdb" "5") "0x5 2x55")
        (series "smartctl_device_attribute" (
          sectors "sdb" "5" // { attribute_value_type = "value"; }
        ) "100x5 99x55")
        (series "smartctl_device_attribute" (sectors "sdb" "9") "100+1x60")
      ];
      alert_rule_test = [
        (expect "4m" "DriveSectorsFailing" "fleet" [ ])
        (expect "7m" "DriveSectorsFailing" "fleet" [
          {
            instance = "vault";
            device = "sdb";
            severity = "warning";
            summary = "sdb on vault has gained reallocated, pending or uncorrectable sectors in the last day.";
          }
        ])
      ];
    }
    # A boot at 10 minutes swaps sda and sdb, so sda's series rises from 0 to
    # the 8 sectors sdb's drive had reallocated. The drive with 3 pending
    # sectors moves from sdc to sdd, a series with no past. Neither fires.
    {
      interval = "1m";
      input_series = [
        (series "smartctl_device_attribute" (sectors "sda" "5") "0x10 8x50")
        (series "smartctl_device_attribute" (sectors "sdb" "5") "8x10 0x50")
        (series "smartctl_device_attribute" (sectors "sdc" "197") "3x10")
        (series "smartctl_device_attribute" (sectors "sdd" "197") "_x10 3x50")
      ];
      alert_rule_test = [
        (expect "12m" "DriveSectorsFailing" "fleet" [ ])
        (expect "40m" "DriveSectorsFailing" "fleet" [ ])
      ];
    }

    # DriveUnread: core5 watches two drives and has read both, then one stops
    # being read from 10 minutes on, as an exporter restarted into a sandbox
    # that refuses the device would. gate watches one drive and has never
    # read it. lifeline's exporter reads its one drive throughout.
    {
      interval = "1m";
      input_series = [
        (series "smartctl_devices" (node "core5" // { job = "smartctl"; }) "2x60")
        (series "smartctl_device_smartctl_exit_status" (drive "nvme0n1") "0x60")
        (series "smartctl_device_smartctl_exit_status" (drive "nvme1n1") "0x9")
        (series "smartctl_devices" (node "gate" // { job = "smartctl"; }) "1x60")
        (series "smartctl_devices" (node "lifeline" // { job = "smartctl"; }) "1x60")
        (series "smartctl_device_smartctl_exit_status" {
          job = "smartctl";
          instance = "lifeline";
          device = "sda";
        } "0x60")
      ];
      alert_rule_test = [
        (expect "12m" "DriveUnread" "fleet" [ ])
        (expect "20m" "DriveUnread" "fleet" [
          {
            instance = "gate";
            severity = "warning";
            summary = "smartctl_exporter on gate has not read every drive it watches, so their health is unknown.";
          }
        ])
        (expect "45m" "DriveUnread" "fleet" [
          {
            instance = "core5";
            severity = "warning";
            summary = "smartctl_exporter on core5 has not read every drive it watches, so their health is unknown.";
          }
          {
            instance = "gate";
            severity = "warning";
            summary = "smartctl_exporter on gate has not read every drive it watches, so their health is unknown.";
          }
        ])
      ];
    }

    # ArrayDegraded: the array stays mounted and array-b leaves the
    # filesystem at 10 minutes, as in a degraded mount by hand.
    {
      interval = "1m";
      input_series = [
        (series "fleet_array_mounted" (node "vault") "1x30")
        (series "fleet_array_device_present" (vaultDevice "array-a") "1x30")
        (series "fleet_array_device_present" (vaultDevice "array-b") "1x9 0x21")
      ];
      alert_rule_test = [
        (expect "13m" "ArrayDegraded" "fleet" [ ])
        (expect "17m" "ArrayDegraded" "fleet" [ arrayDegraded ])
      ];
    }
    # Both drives present and the array unmounted for 4 minutes at a boot,
    # then from 16 minutes on.
    {
      interval = "1m";
      input_series = [
        (series "fleet_array_mounted" (node "vault") "1x5 0x3 1x6 0x20")
        (series "fleet_array_device_present" (vaultDevice "array-a") "1x35")
        (series "fleet_array_device_present" (vaultDevice "array-b") "1x35")
      ];
      alert_rule_test = [
        (expect "12m" "ArrayDegraded" "fleet" [ ])
        (expect "19m" "ArrayDegraded" "fleet" [ ])
        (expect "23m" "ArrayDegraded" "fleet" [ arrayDegraded ])
      ];
    }

    # ArrayErrors: array-a counts checksum errors from 10 minutes, past the
    # read errors it has held throughout, and an hour on they are history.
    # array-b's drop to 0 at 20 minutes, a replaced drive.
    {
      interval = "1m";
      input_series = [
        (series "fleet_array_device_errors" (vaultDevice "array-a" // { kind = "corruption"; }) "0x9 3x80")
        (series "fleet_array_device_errors" (vaultDevice "array-a" // { kind = "read_io"; }) "2x90")
        (series "fleet_array_device_errors" (vaultDevice "array-b" // { kind = "write_io"; }) "5x19 0x70")
      ];
      alert_rule_test = [
        (expect "8m" "ArrayErrors" "fleet" [ ])
        (expect "12m" "ArrayErrors" "fleet" [
          {
            instance = "vault";
            device = "array-a";
            severity = "warning";
            summary = "array-a in the array on vault has counted new read, write, flush, checksum or generation errors in the last hour.";
          }
        ])
        (expect "25m" "ArrayErrors" "fleet" [
          {
            instance = "vault";
            device = "array-a";
            severity = "warning";
            summary = "array-a in the array on vault has counted new read, write, flush, checksum or generation errors in the last hour.";
          }
        ])
        (expect "75m" "ArrayErrors" "fleet" [ ])
      ];
    }

    # TangBindingStale: lifeline's keys stop matching at 5 minutes. core5
    # stops answering at 10, which is no verdict.
    {
      interval = "1m";
      input_series = [
        (series "fleet_tang_binding_answered" (tangServer "lifeline") "1x25")
        (series "fleet_tang_binding_current" (tangServer "lifeline") "1x4 0x21")
        (series "fleet_tang_binding_answered" (tangServer "core5") "1x9 0x16")
        (series "fleet_tang_binding_current" (tangServer "core5") "1x9 _x16")
      ];
      alert_rule_test = [
        (expect "3m" "TangBindingStale" "fleet" [ ])
        (expect "20m" "TangBindingStale" "fleet" [
          {
            instance = "vault";
            server = "lifeline";
            severity = "warning";
            summary = "vault's disk binding no longer matches lifeline's Tang keys, so it unlocks through the other server alone.";
          }
        ])
      ];
    }

    # ArrayStateStale: written throughout, and through a reboot's short gap,
    # is quiet. Last written at 5 minutes: 15 minutes old at 20, firing 5
    # later. Gone at 10 with node_exporter answering, as after a boot that
    # never writes it, fires; gone with vault down is HostDown's.
    {
      interval = "1m";
      input_series = [
        (series "up" (node "vault") "1x40")
        (series "node_textfile_mtime_seconds" arrayState "${atS 0}+60x9 _x3 ${atS 780}+60x27")
      ];
      alert_rule_test = [ (expect "35m" "ArrayStateStale" "fleet" [ ]) ];
    }
    {
      interval = "1m";
      input_series = [
        (series "up" (node "vault") "1x40")
        (series "node_textfile_mtime_seconds" arrayState "${atS 0}+60x5 ${atS 300}x35")
      ];
      alert_rule_test = [
        (expect "19m" "ArrayStateStale" "fleet" [ ])
        (expect "28m" "ArrayStateStale" "fleet" [ arrayStateStale ])
      ];
    }
    {
      interval = "1m";
      input_series = [
        (series "up" (node "vault") "1x40")
        (series "node_textfile_mtime_seconds" arrayState "${atS 0}+60x9 _x30")
      ];
      alert_rule_test = [
        (expect "12m" "ArrayStateStale" "fleet" [ ])
        (expect "25m" "ArrayStateStale" "fleet" [ arrayStateStale ])
      ];
    }
    {
      interval = "1m";
      input_series = [
        (series "up" (node "vault") "1x9 0x30")
        (series "node_textfile_mtime_seconds" arrayState "${atS 0}+60x9 _x30")
      ];
      alert_rule_test = [ (expect "30m" "ArrayStateStale" "fleet" [ ]) ];
    }
  ];

  # DiskFilling, over hours: a root 90% full, seen again through /nix/store,
  # is one alert; a root half full and filling at 100 MB a minute is another;
  # /run gaining a megabyte a minute is not, though at that rate it would be
  # full in under a day. Nor is gate's /boot taking a new kernel and initrd
  # at once, 57 MB of its 1 GB, which the 6 hours' fit draws as a slope that
  # fills it in a day. vault's array, 90% full through each of its seven
  # mounts, which name it /dev/dm-2, is one alert by its crypttab name, and
  # so is its root through two subvolumes.
  disk =
    let
      fsOn =
        device: instance: mountpoint: fstype: size: avail:
        let
          labels = node instance // {
            inherit mountpoint fstype device;
          };
        in
        [
          (series "node_filesystem_size_bytes" labels "${toString size}x180")
          (series "node_filesystem_avail_bytes" labels avail)
        ];
      fs = fsOn "/dev/root";
      array =
        lib.concatMap (m: fsOn "/dev/dm-2" "vault" "/srv/${m}" "btrfs" 1000000000000 "100000000000x180")
          [
            "photos"
            "drive"
            "music"
            "phones"
            "backups"
            "snapshots"
            "top"
          ];
      root =
        lib.concatMap (m: fsOn "/dev/mapper/cryptroot" "vault" m "btrfs" 100000000000 "10000000000x180")
          [
            "/"
            "/var/log"
          ];
      # node_exporter's names for the device-mapper devices.
      mappers =
        lib.mapAttrsToList
          (
            device: name:
            series "node_disk_device_mapper_info" (node "vault" // { inherit device name; }) "1x180"
          )
          {
            dm-0 = "cryptroot";
            dm-2 = "array-a";
          };
      filling = [
        {
          instance = "core4";
          mountpoint = "/";
          severity = "warning";
          summary = "/ on core4 is over 85% full, or at its rate will be full within 3 days.";
        }
        {
          instance = "lifeline";
          mountpoint = "/";
          severity = "warning";
          summary = "/ on lifeline is over 85% full, or at its rate will be full within 3 days.";
        }
        {
          instance = "vault";
          device = "array-a";
          severity = "warning";
          summary = "The btrfs filesystem on array-a, on vault, is over 85% full, or at its rate will be full within 3 days.";
        }
        {
          instance = "vault";
          device = "cryptroot";
          severity = "warning";
          summary = "The btrfs filesystem on cryptroot, on vault, is over 85% full, or at its rate will be full within 3 days.";
        }
      ];
    in
    [
      {
        interval = "1m";
        input_series =
          fs "lifeline" "/" "ext4" 100000000000 "10000000000x180"
          ++ fs "lifeline" "/nix/store" "ext4" 100000000000 "10000000000x180"
          ++ fs "core4" "/" "ext4" 100000000000 "50000000000-100000000x180"
          ++ fs "core5" "/run" "tmpfs" 1000000000 "1000000000-1000000x180"
          ++ fs "gate" "/boot" "vfat" 1000000000 "941000000x59 884000000x120"
          ++ array
          ++ root
          ++ mappers;
        alert_rule_test = [
          (expect "30m" "DiskFilling" "fleet" [ ])
          (expect "90m" "DiskFilling" "fleet" filling)
          (expect "170m" "DiskFilling" "fleet" filling)
        ];
      }
    ];

  # RevisionBehind and WireGuardPeerSilent, over days, evaluated hourly.
  # Series that hold a time count from vmalert-tool's clock, which starts at
  # 2000-01-01, so `at h` is a timestamp h hours in.
  start = 946684800;
  at = h: toString (start + h * 3600);
  atS = s: toString (start + s);
  scrubStale = {
    instance = "vault";
    severity = "warning";
    summary = "The array on vault has had no completed scrub in 40 days.";
  };
  offsite =
    drive: series "fleet_offsite_last_success_timestamp_seconds" (node "vault" // { inherit drive; });
  noneRecent = {
    instance = "vault";
    severity = "warning";
    summary = "No offsite drive has taken a backup from vault in 35 days.";
  };
  long = [
    # core4 runs an old revision throughout, core5 main's head, and gate and
    # vault the same old one, which, deployed by hand, they may do for a week.
    {
      interval = "1h";
      input_series = [
        (series "fleet_revision_info" (node "core4" // { revision = "old"; }) "1x172")
        (series "fleet_revision_info" (node "core5" // { revision = "head"; }) "1x172")
        (series "fleet_revision_info" (node "gate" // { revision = "old"; }) "1x172")
        (series "fleet_revision_info" (node "vault" // { revision = "old"; }) "1x172")
        (series "fleet_main_revision_info" (node "core5" // { revision = "head"; }) "1x172")
        (series "fleet_main_revision_checked_timestamp_seconds" (node "core5") "${at 0}+3600x172")
      ];
      alert_rule_test =
        let
          core4 = {
            instance = "core4";
            severity = "warning";
            summary = "core4 has not run main's head for 36 hours, so it missed a night's upgrade.";
          };
          week = instance: {
            inherit instance;
            severity = "warning";
            summary = "${instance} has not run main's head for 7 days.";
          };
        in
        [
          (expect "34h" "RevisionBehind" "fleet" [ ])
          (expect "38h" "RevisionCheckStale" "fleet" [ ])
          (expect "38h" "RevisionBehind" "fleet" [ core4 ])
          (expect "166h" "RevisionBehind" "fleet" [ core4 ])
          (expect "170h" "RevisionBehind" "fleet" [
            core4
            (week "gate")
            (week "vault")
          ])
        ];
    }
    # main's head last read 5 hours in: by 38 hours it is too old to judge by,
    # and from 11 hours that is an alert of its own.
    {
      interval = "1h";
      input_series = [
        (series "fleet_revision_info" (node "core4" // { revision = "old"; }) "1x48")
        (series "fleet_main_revision_info" (node "core5" // { revision = "head"; }) "1x48")
        (series "fleet_main_revision_checked_timestamp_seconds" (node "core5") "${at 0}+3600x5 ${at 5}x43")
      ];
      alert_rule_test = [
        (expect "38h" "RevisionBehind" "fleet" [ ])
        (expect "11h" "RevisionCheckStale" "fleet" [ ])
        (expect "13h" "RevisionCheckStale" "fleet" [
          {
            instance = "core5";
            severity = "warning";
            summary = "core5 has not read main's head for 6 hours, so RevisionBehind is judging no host.";
          }
        ])
      ];
    }
    # The file gone 2 hours in, as after a boot whose reads all fail: absent
    # for 6 hours is the same fault.
    {
      interval = "1h";
      input_series = [
        (series "fleet_main_revision_checked_timestamp_seconds" (node "core5") "${at 0}+3600x2 _x20")
      ];
      alert_rule_test = [
        (expect "7h" "RevisionCheckStale" "fleet" [ ])
        (expect "10h" "RevisionCheckStale" "fleet" [
          {
            instance = "core5";
            severity = "warning";
            summary = "core5 has not read main's head for 6 hours, so RevisionBehind is judging no host.";
          }
        ])
      ];
    }

    # ScrubStale: vault's last completed scrub ended 24 hours in, and one
    # canceled at 841 hours replaced it in the status file. 40 days from the
    # completed one is 984 hours.
    {
      interval = "1h";
      input_series = [
        (series "fleet_array_mounted" (node "vault") "1x1100")
        (series "fleet_array_scrub_last_end_timestamp_seconds" (
          node "vault" // { result = "completed"; }
        ) "_x23 ${at 24}x816")
        (series "fleet_array_scrub_last_end_timestamp_seconds" (
          node "vault" // { result = "canceled"; }
        ) "_x840 ${at 841}x259")
      ];
      alert_rule_test = [
        (expect "980h" "ScrubStale" "reminders" [ ])
        (expect "990h" "ScrubStale" "reminders" [ scrubStale ])
      ];
    }
    # No scrub ever: an alert only once fleet-btrfs has written for 39 days.
    {
      interval = "1h";
      input_series = [ (series "fleet_array_mounted" (node "vault") "1x1000") ];
      alert_rule_test = [
        (expect "930h" "ScrubStale" "reminders" [ ])
        (expect "940h" "ScrubStale" "reminders" [ scrubStale ])
      ];
    }

    # BackupStale: offsite-a took its last backup at the start, offsite-b at
    # 300 hours. The newest is 35 days old at 1140 hours, offsite-a's own 70
    # days at 1680.
    {
      interval = "1h";
      input_series = [
        (series "fleet_array_mounted" (node "vault") "1x1700")
        (offsite "offsite-a" "${at 0}x1700")
        (offsite "offsite-b" "_x300 ${at 300}x1400")
      ];
      alert_rule_test = [
        (expect "1130h" "BackupStale" "reminders" [ ])
        (expect "1150h" "BackupStale" "reminders" [ noneRecent ])
        (expect "1690h" "BackupStale" "reminders" [
          noneRecent
          {
            instance = "vault";
            drive = "offsite-a";
            severity = "warning";
            summary = "Offsite drive offsite-a has taken no backup from vault in 70 days.";
          }
        ])
      ];
    }
    # Each drive every 30 days, 15 days apart: quiet throughout.
    {
      interval = "1h";
      input_series = [
        (series "fleet_array_mounted" (node "vault") "1x1700")
        (offsite "offsite-a" "${at 0}x719 ${at 720}x719 ${at 1440}x300")
        (offsite "offsite-b" "_x360 ${at 360}x719 ${at 1080}x660")
      ];
      alert_rule_test = [
        (expect "1000h" "BackupStale" "reminders" [ ])
        (expect "1700h" "BackupStale" "reminders" [ ])
      ];
    }
    # No drive has ever taken a backup: the array has been up 35 days at 840
    # hours.
    {
      interval = "1h";
      input_series = [ (series "fleet_array_mounted" (node "vault") "1x900") ];
      alert_rule_test = [
        (expect "830h" "BackupStale" "reminders" [ ])
        (expect "850h" "BackupStale" "reminders" [ noneRecent ])
      ];
    }
    # OffsiteDriveFilling: offsite-a's run at 10 hours reads 79% used, its
    # next at 20 hours 81%. offsite-b, at half, stays quiet.
    {
      interval = "1h";
      input_series =
        let
          room = drive: used: size: [
            (series "fleet_offsite_used_bytes" (node "vault" // { inherit drive; }) used)
            (series "fleet_offsite_size_bytes" (node "vault" // { inherit drive; }) size)
          ];
        in
        room "offsite-a" "_x10 790x10 810x10" "_x10 1000x20" ++ room "offsite-b" "500x30" "1000x30";
      alert_rule_test = [
        (expect "15h" "OffsiteDriveFilling" "reminders" [ ])
        (expect "25h" "OffsiteDriveFilling" "reminders" [
          {
            instance = "vault";
            drive = "offsite-a";
            severity = "warning";
            summary = "Offsite drive offsite-a for vault is 81% full.";
          }
        ])
      ];
    }
    # ImmichDumpStale: dumps at 0, 24 and 48 hours, then none. Two days past
    # the last at 96 hours.
    {
      interval = "1h";
      input_series = [
        (series "fleet_immich_dump_last_timestamp_seconds" (node "vault")
          "${at 0}x23 ${at 24}x23 ${at 48}x100"
        )
      ];
      alert_rule_test = [
        (expect "90h" "ImmichDumpStale" "reminders" [ ])
        (expect "100h" "ImmichDumpStale" "reminders" [
          {
            instance = "vault";
            severity = "warning";
            summary = "Immich on vault has dumped no database in 2 days.";
          }
        ])
      ];
    }
    # NavidromeBackupStale: as ImmichDumpStale.
    {
      interval = "1h";
      input_series = [
        (series "fleet_navidrome_backup_last_timestamp_seconds" (node "vault")
          "${at 0}x23 ${at 24}x23 ${at 48}x100"
        )
      ];
      alert_rule_test = [
        (expect "90h" "NavidromeBackupStale" "reminders" [ ])
        (expect "100h" "NavidromeBackupStale" "reminders" [
          {
            instance = "vault";
            severity = "warning";
            summary = "Navidrome on vault has made no backup in 2 days.";
          }
        ])
      ];
    }
    # SnapshotStale: drive snapshotted daily throughout, music until 48 hours.
    {
      interval = "1h";
      input_series =
        let
          snapshot =
            subvolume:
            series "fleet_array_snapshot_last_timestamp_seconds" (node "vault" // { inherit subvolume; });
        in
        [
          (snapshot "drive" "${at 0}x23 ${at 24}x23 ${at 48}x23 ${at 72}x23 ${at 96}x10")
          (snapshot "music" "${at 0}x23 ${at 24}x23 ${at 48}x100")
        ];
      alert_rule_test = [
        (expect "90h" "SnapshotStale" "reminders" [ ])
        (expect "100h" "SnapshotStale" "reminders" [
          {
            instance = "vault";
            subvolume = "music";
            severity = "warning";
            summary = "The array on vault has no snapshot of music from the last 2 days.";
          }
        ])
      ];
    }
    # A subvolume with no snapshot at all reads 0.
    {
      interval = "1h";
      input_series = [
        (series "fleet_array_snapshot_last_timestamp_seconds" (
          node "vault" // { subvolume = "phones"; }
        ) "0x10")
      ];
      alert_rule_test = [
        (expect "1h" "SnapshotStale" "reminders" [
          {
            instance = "vault";
            subvolume = "phones";
            severity = "warning";
            summary = "The array on vault has no snapshot of phones from the last 2 days.";
          }
        ])
      ];
    }

    # 100 days of gate's view of three peers. phone connected in the first
    # hour and never again, and has read 0 since gate rebooted on day 50. forge connected every hour until gate rebooted 6
    # days ago, and has not since, so it reads 0. new appears 10 days ago and
    # has never connected: the store has not seen it long enough to say.
    {
      interval = "1h";
      input_series = [
        (series "fleet_wireguard_last_handshake_timestamp_seconds" {
          job = "node";
          instance = "gate";
          peer = "phone";
        } "${at 1}x1200 0x1200")
        (series "fleet_wireguard_last_handshake_timestamp_seconds" {
          job = "node";
          instance = "gate";
          peer = "forge";
        } "${at 0}+3600x2256 0x144")
        (series "fleet_wireguard_last_handshake_timestamp_seconds" {
          job = "node";
          instance = "gate";
          peer = "new";
        } "_x2160 0x240")
      ];
      alert_rule_test = [
        (expect "2399h" "WireGuardPeerSilent" "reminders" [
          {
            instance = "gate";
            peer = "phone";
            severity = "info";
            summary = "WireGuard peer phone has not connected in 90 days. Review it, or revoke it (lib/wireguard-keys.nix).";
          }
        ])
      ];
    }
  ];

  file =
    name: evaluation_interval: tests:
    fileWith rules name evaluation_interval tests;
  fileWith =
    ruleFile: name: evaluation_interval: tests:
    pkgs.writeText "${name}.json" (
      builtins.toJSON {
        rule_files = [ ruleFile ];
        inherit evaluation_interval tests;
      }
    );
in
pkgs.runCommand "alert-rules" { nativeBuildInputs = [ pkgs.victoriametrics ]; } ''
  # A dry run first, so a rule vmalert cannot load fails here by name.
  vmalert -dryRun -rule=${rules} -rule=${logRules}
  vmalert-tool unittest \
    --files ${file "short" "1m" short} \
    --files ${file "disk" "1m" disk} \
    --files ${file "probes" "30s" probes} \
    --files ${file "long" "1h" long} \
    --files ${fileWith idleRules "exit-idle" "1m" exitIdleTests} \
    --files ${fileWith carriedRules "exit-carried" "1m" exitCarriedTests}
  touch $out
''
