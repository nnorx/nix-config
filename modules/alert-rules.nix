# The alert rules vmalert evaluates on the collector (modules/alerting.nix), as
# vmalert's rule file. A function rather than a module, so that
# tests/alert-rules.nix can check the same rules against series of its own
# without evaluating a host. docs/observability.md has the table.
#
# Labels are the alert's name, `instance` (a host's name, which
# modules/metrics.nix sets at scrape and ntfy's template shows), `severity`,
# and where one is needed, a name: a segment or a WireGuard peer from
# lib/net.nix, a mountpoint, a drive's kernel name. Never an address, a serial
# number or a value, since every label and annotation leaves the house in the
# push.
{
  lib,
  net,
  hostname,
}:
let
  # The router, which is judged apart from the Pis wherever it differs: it
  # holds the WAN and the DHCP pools, and it upgrades by hand.
  router = "gate";

  # When hosts/gate/metrics.nix last wrote its facts, as node_exporter's
  # textfile collector reports it: by the file's full path.
  routerFacts = ''node_textfile_mtime_seconds{instance="${router}", file="/run/fleet-metrics/${router}.prom"}'';

  # net.deployedByHand as one regular expression, for RevisionBehind.
  byHand = lib.concatStringsSep "|" net.deployedByHand;

  # How old main's head may be, in hours, and still be judged by: past it,
  # RevisionBehind stops and RevisionCheckStale says so. modules/alerting.nix
  # reads the head every 30 minutes, so this is a dozen reads failing in a row.
  headFresh = 6;

  # Whether anything rides the exit tunnel. Until something does, an outage
  # takes nothing offline, so it is not worth a high-priority push.
  exitCarries = net.exitSegments != [ ] || net.exitResolvers;

  # Kea's statistics by segment rather than subnet, so no address leaves the
  # house. Shared with the DHCP dashboard.
  kea = import ../lib/kea-segments.nix { inherit lib net; };
in
{
  groups = [
    {
      name = "fleet";
      rules = [
        {
          # Always firing, and routed to healthchecks.io alone, which alerts
          # when its pings stop. vmalert, Alertmanager and the way out of the
          # house all have to work for one to arrive.
          alert = "Watchdog";
          expr = "vector(1)";
          labels.severity = "none";
          annotations.summary = "The alerting pipeline on ${hostname} is working.";
        }
        {
          # A missing exporter reads as down too: a generation older than
          # node_exporter, such as a fallback boot, is silent here.
          alert = "HostDown";
          expr = ''max by (instance) (up{job="node"}) == 0'';
          for = "5m";
          labels.severity = "critical";
          annotations.summary = "{{ $labels.instance }} has not answered a scrape for 5 minutes.";
        }
        {
          # Every other source, whose silence would leave the rules that read
          # it nothing to read, quiet rather than firing. unbound and kea keep
          # `instance`, the host they run on, so HostDown holds them back when
          # the whole host is down. A probe job's targets are all asked of the
          # blackbox exporter here, and probe-ping's `instance` is a public
          # resolver's address, so a probe job is down when all its targets
          # are, and is named for this host. A probe that fails still answers
          # its scrape, with probe_success 0.
          #
          # Not the store, vmalert or Alertmanager, which scrape themselves:
          # with one of them down this rule is not evaluated or its alert not
          # delivered, and the Watchdog's silence says so from outside. 10
          # minutes is past a restart: in the store's first 4 days, to
          # 2026-10-15, unbound and kea missed two minutes' scrapes at most.
          alert = "ScrapeDown";
          expr = ''
            max by (job, instance) (up{job!~"node|probe-.*|victoriametrics|vmalert|alertmanager"}) == 0
              or label_replace(max by (job) (up{job=~"probe-.*"}) == 0, "instance", "${hostname}", "", "")
          '';
          for = "10m";
          labels.severity = "warning";
          annotations.summary = "{{ $labels.job }} on {{ $labels.instance }} has not answered a scrape for 10 minutes.";
        }
        {
          # gate's own view of its uplink, and the house's view through it:
          # the link, the lease, the default route, and both public resolvers
          # going unanswered at once, which is traffic not leaving. One alert
          # for all four, so a link that drops and takes the lease with it is
          # one push. Every term carries gate's name, which the last adds.
          alert = "WanDown";
          expr = ''
            (max by (instance) (node_network_carrier{job="node", instance="${router}", device="${net.hosts.${router}.wanIface}"}) == 0)
            or (max by (instance) (fleet_wan_addresses{instance="${router}"}) == 0)
            or (max by (instance) (fleet_wan_default_routes{instance="${router}"}) == 0)
            or label_replace(max(probe_success{job="probe-ping"}) == 0, "instance", "${router}", "", "")
          '';
          for = "2m";
          labels.severity = "critical";
          annotations.summary = "${router}'s WAN is down: no link, no lease or no default route, or neither public resolver answers a ping.";
        }
        {
          # With keepalive at 25 seconds a live tunnel re-handshakes about
          # every 2 minutes, and the failover watchdog switches servers at 3,
          # so 5 is past a failover that worked. The handshake reads 0 until
          # the first one after the tunnel comes up; 0 does not raise the
          # largest reading over the window, so it counts as down once it has
          # lasted that long, as a stale handshake does. What rides the tunnel
          # fails closed meanwhile, which is what makes it critical.
          alert = "ExitTunnelDown";
          expr = ''
            time() - max by (instance) (max_over_time(fleet_exit_last_handshake_timestamp_seconds{instance="${router}"}[5m])) > 300
          '';
          for = "3m";
          labels.severity = if exitCarries then "critical" else "warning";
          annotations.summary =
            "${router}'s exit tunnel has not handshaken for 5 minutes"
            + (if exitCarries then ", so what it carries is offline." else ". Nothing rides it yet.");
        }
        {
          # Opened by hand for a long outage, and it pushes on open and close
          # itself. This holds while it is open, since that segment's traffic
          # reaches the ISP unhidden until it closes.
          alert = "ExitBypassOpen";
          expr = ''max by (instance, segment) (fleet_exit_bypass_open{instance="${router}"}) == 1'';
          labels.severity = "warning";
          annotations.summary = "{{ $labels.segment }} is bypassing ${router}'s exit tunnel and leaves by the WAN until exit-bypass closes.";
        }
        {
          # A tunneled segment routed to `wan` while the tunnel is up: its
          # `iif` rule or the exit table has gone, and the leak drop is all
          # that holds. While the tunnel is down, those drops are failing
          # closed as designed, and ExitTunnelDown says so. Rising in every 2
          # minutes for 5, so drops counted just before a recovery do not
          # fire once the handshake is fresh.
          alert = "ExitLeakWhileUp";
          expr = ''
            max by (instance) (increase(fleet_exit_leak_dropped_packets_total{instance="${router}"}[2m])) > 0
              and on (instance) (time() - max by (instance) (fleet_exit_last_handshake_timestamp_seconds{instance="${router}"}) < 300)
          '';
          for = "5m";
          labels.severity = "critical";
          annotations.summary = "${router} dropped traffic from a tunneled segment headed for the WAN while the exit tunnel was up.";
        }
        {
          # Either the resolver does not answer core5's probe, a name Unbound
          # answers itself, or it answers but recursion is failing. The ratio
          # leaves out Unbound's `nodata`, which counts NOERROR answers with
          # nothing in them a second time.
          #
          # The ratio needs at least 100 answers in the window. In the quiet
          # hours a resolver answers 30 to 80 every 15 minutes, 30 of them
          # core5's own probes (measured 2026-10-13), and 5% of that is two or
          # three SERVFAILs, which one device retrying a broken name makes on
          # its own. 100 is above every quiet hour, and below core4's busy
          # ones; lifeline, the second resolver, rarely reaches it, so for
          # lifeline this is mostly the probe.
          alert = "ResolverFailing";
          expr = ''
            (max by (instance) (probe_success{job="probe-resolver"}) == 0)
            or (
              sum by (instance) (rate(unbound_answer_rcodes_total{rcode="SERVFAIL"}[15m]))
                / sum by (instance) (rate(unbound_answer_rcodes_total{rcode!="nodata"}[15m]))
                > 0.05
              and sum by (instance) (increase(unbound_answer_rcodes_total{rcode!="nodata"}[15m])) >= 100
            )
          '';
          for = "5m";
          labels.severity = "critical";
          annotations.summary = "{{ $labels.instance }} is failing DNS: it does not answer core5's probe, or over 5% of its answers are SERVFAIL.";
        }
        {
          # AdGuard's counts going missing, and only that: AdGuard not serving
          # is the DNS probe's, above. The read reaches the store through
          # node_exporter rather than a scrape of its own, and writes
          # fleet_adguard_up 0 when AdGuard does not answer it. 30 minutes:
          # the counts feed dashboards, and SecurityListBlocked, whose blocks
          # stay in the query log.
          alert = "AdGuardStatsMissing";
          expr = "max by (instance) (fleet_adguard_up) == 0";
          for = "30m";
          labels.severity = "warning";
          annotations.summary = "AdGuard's statistics on {{ $labels.instance }} have not been read for 30 minutes.";
        }
        {
          # A device asked for a name on a malware or phishing list. The count
          # is the last 15 minutes' (modules/adguardhome.nix), so the alert
          # holds that long after the last such block, and a device that keeps
          # asking is one push. Which device and which name are in that
          # resolver's query log, and stay there.
          alert = "SecurityListBlocked";
          expr = "max by (instance, list) (fleet_adguard_security_blocked) > 0";
          labels.severity = "warning";
          annotations.summary = "{{ $labels.instance }} blocked a lookup on {{ $labels.list }}. Its query log names the device.";
        }
        {
          # The service, its proxy, or a certificate the probe cannot verify.
          # `instance` is the service's host, so HostDown holds it back.
          alert = "ServiceDown";
          expr = ''max by (instance, service) (probe_success{job="probe-https"}) == 0'';
          for = "5m";
          labels.severity = "warning";
          annotations.summary = "{{ $labels.service }} on {{ $labels.instance }} has failed its HTTPS probe for 5 minutes.";
        }
        {
          # One certificate per host, which lego renews with 30 days left. The
          # verified chain's expiry, so an old cross-sign that the chain to the
          # system's roots does not need cannot fire it.
          alert = "CertificateExpiring";
          expr = ''min by (instance) (probe_ssl_last_chain_expiry_timestamp_seconds{job="probe-https"}) - time() < 14 * 86400'';
          labels.severity = "warning";
          annotations.summary = "The services' certificate on {{ $labels.instance }} expires in under 14 days.";
        }
        {
          # Public DNS has a record for a name nothing here publishes, so the
          # zone was changed by someone else. On answered probes alone: a
          # timeout, a SERVFAIL or the way out being down reports no records,
          # so it neither starts the alert nor ends it. Two answers from one
          # resolver and type among the last four probes (21 minutes at the
          # job's 5), so one stray answer stays quiet. Named for this host, as
          # ScrapeDown's probe jobs are, rather than the resolver's address.
          alert = "PublicNameAnswered";
          expr = ''
            label_replace(
              max by (service) (count_gt_over_time(probe_dns_answer_rrs{job="probe-public-name"}[21m], 0)) >= 2,
              "instance", "${hostname}", "", "")
          '';
          labels.severity = "critical";
          annotations.summary = "Public DNS has a record for {{ $labels.service }}, which nothing here publishes.";
        }
        {
          alert = "ConntrackPressure";
          expr = ''
            max by (instance) (node_nf_conntrack_entries{instance="${router}"} / node_nf_conntrack_entries_limit{instance="${router}"}) > 0.8
          '';
          for = "10m";
          labels.severity = "warning";
          annotations.summary = "{{ $labels.instance }}'s conntrack table is over 80% of its limit.";
        }
        {
          # Each pool's share leased, by segment: lib/kea-segments.nix says
          # which of Kea's series that reads, and why. The DHCP dashboard draws
          # the same ratio, with this threshold marked.
          alert = "DhcpPoolLow";
          expr = ''
            ${kea.poolUsed}
              > ${builtins.toJSON kea.poolLow}
          '';
          for = "15m";
          labels.severity = "warning";
          annotations.summary = "The {{ $labels.segment }} segment's DHCP pool on {{ $labels.instance }} is over ${toString kea.poolLowPercent}% leased.";
        }
        {
          # The count risen above its lowest in 15 minutes, which holds that
          # long, so a device's arrival is one push. Not increase(), for the
          # reason DriveFailing gives. Which device stays in gate's leases.
          alert = "NewTrustedClient";
          expr = ''
            max by (instance) (fleet_kea_new_trusted_clients_total{instance="${router}"})
              > max by (instance) (min_over_time(fleet_kea_new_trusted_clients_total{instance="${router}"}[15m]))
          '';
          labels.severity = "warning";
          annotations.summary = "A device new to ${router} joined the trusted segment. ${router}'s DHCP leases say which.";
        }
        {
          # gate-metrics-facts rewrites the file every 30 seconds, and a failed
          # run leaves the last one in place, so its series read flat rather
          # than missing. Or the file is gone while node_exporter answers, as
          # when no run has worked since boot. Its age peaked at 52 seconds in
          # the week before this; 3 minutes past 2 is past a boot.
          alert = "RouterFactsStale";
          expr = ''
            time() - max by (instance) (${routerFacts}) > 120
              or (max by (instance) (up{job="node", instance="${router}"}) == 1 unless on (instance) ${routerFacts})
          '';
          for = "3m";
          labels.severity = "warning";
          annotations.summary = "${router}'s WAN, WireGuard, exit tunnel and new-device metrics have not been written for 2 minutes, so the alerts on them see nothing change.";
        }
        {
          # The same for gate-trusted-clients, every minute, whose count
          # NewTrustedClient reads: old, or never written since boot. Only
          # while gate.prom is fresh, since the count's age is read from it,
          # and RouterFactsStale already says when it is not.
          alert = "TrustedClientCountStale";
          expr = ''
            (
              time() - max by (instance) (fleet_kea_new_trusted_clients_updated_timestamp_seconds{instance="${router}"}) > 300
                or (max by (instance) (${routerFacts}) unless on (instance) fleet_kea_new_trusted_clients_updated_timestamp_seconds)
            )
              and on (instance) (time() - max by (instance) (${routerFacts}) < 120)
          '';
          for = "5m";
          labels.severity = "warning";
          annotations.summary = "${router} has not counted new trusted devices for 5 minutes, so NewTrustedClient sees none.";
        }
        {
          # /nix/store is a second mount of the root, and ramfs reports no size
          # and drops out. tmpfs counts for fullness but not for the trend: a
          # few megabytes written to /run read as a steep rate, and on core5
          # predicted it full once in the 3 days before this. The rate is the
          # last 6 hours', and either has to hold for an hour. A single write
          # still reads as a slope while it stays in the window: an upgrade
          # that adds a kernel, 57 MB to gate's 1 GB /boot or 2.8 GB to
          # lifeline's 59 GB root, predicted each full in under 3 days. So the
          # trend counts only on a filesystem already over half full, as in
          # node_exporter's own mixin.
          #
          # A btrfs filesystem is mounted once per subvolume, every mount the
          # same size, so it is judged once by device, named as crypttab names
          # it. The array's mounts report /dev/dm-N, which node_exporter's
          # device-mapper info names; the kernel name stands in without it.
          alert = "DiskFilling";
          expr =
            let
              filling = fs: ''
                1 - node_filesystem_avail_bytes{${fs}} / node_filesystem_size_bytes{${fs}} > 0.85
                or (
                  predict_linear(node_filesystem_avail_bytes{${fs}, fstype!="tmpfs"}[6h], 3 * 86400) < 0
                  and 1 - node_filesystem_avail_bytes / node_filesystem_size_bytes > 0.5
                )'';
              btrfs = ''label_replace(${filling ''fstype="btrfs"''}, "device", "$1", "device", "/dev/(?:mapper/)?(.+)")'';
              mapper = "node_disk_device_mapper_info";
            in
            ''
              max by (instance, mountpoint) (${filling ''mountpoint!="/nix/store", fstype!="btrfs"''})
                or max by (instance, device) (
                  label_replace(${btrfs} * on (instance, device) group_left (name) ${mapper}, "device", "$1", "name", "(.+)")
                    or (${btrfs} unless on (instance, device) ${mapper})
                )
            '';
          for = "1h";
          labels.severity = "warning";
          annotations.summary = "{{ if $labels.mountpoint }}{{ $labels.mountpoint }} on {{ $labels.instance }}{{ else }}The btrfs filesystem on {{ $labels.device }}, on {{ $labels.instance }},{{ end }} is over 85% full, or at its rate will be full within 3 days.";
        }
        {
          # node_exporter has no trip points, so one figure: 75°C, under the
          # Pis' 80°C throttle. The same for gate, though its CPU throttles at
          # 105°C: its case is fanless and shares the heat with an NVMe drive
          # whose own limit is 80°C, and its package peaked at 47°C in the
          # week before this. Its other zone, acpitz, reads a constant 27.8°C.
          alert = "HostHot";
          expr = "max by (instance) (node_thermal_zone_temp) > 75";
          for = "15m";
          labels.severity = "warning";
          annotations.summary = "{{ $labels.instance }} has been above 75°C for 15 minutes.";
        }
        {
          # The drive's own verdict, from its health log (modules/smartctl.nix).
          # Each term is a field the NVMe specification defines as a fault,
          # judged against the drive's own figures rather than ours. The
          # critical-warning field is a bit set: spare under its threshold,
          # temperature past the drive's limit, reliability degraded by media
          # or internal errors, the media read-only, or its volatile backup
          # failed. smartctl's verdict fails on the same bits. The spare's
          # threshold is the drive's, from the same log. Media errors are
          # unrecovered integrity errors, and any new one is data lost; the
          # count a drive arrives with is history, so the term is the count
          # risen above its lowest in the last hour, which holds for an hour
          # and is one push. Not increase(): VictoriaMetrics counts a new
          # series' first value, if small, as an increase from 0, so a drive
          # with old errors would push at its first scrape. 5 minutes, so that
          # the temperature bit, which a burst of writes can set and clear,
          # has to persist.
          alert = "DriveFailing";
          expr = ''
            max by (instance, device) (
              smartctl_device_critical_warning > 0
              or smartctl_device_smart_status == 0
              or smartctl_device_available_spare < smartctl_device_available_spare_threshold
              or smartctl_device_media_errors > min_over_time(smartctl_device_media_errors[1h])
            )
          '';
          for = "5m";
          labels.severity = "critical";
          annotations.summary = "{{ $labels.device }} on {{ $labels.instance }} says it is failing: a critical warning, a failed SMART verdict, spare under its threshold, or new media errors.";
        }
        {
          # The drive's estimate of its rated endurance used, which may pass
          # 100 and goes on working there. 80 leaves a fifth of the rating: at
          # the rate that used the first four fifths, a quarter as long again,
          # which is years on any drive that took years to get there, and time
          # to buy one rather than react to DriveFailing. It only rises, so it
          # stays firing, and Alertmanager repeats it every 30 days.
          alert = "DriveWearing";
          expr = "max by (instance, device) (smartctl_device_percentage_used) > 80";
          for = "1h";
          labels.severity = "warning";
          annotations.summary = "{{ $labels.device }} on {{ $labels.instance }} has used over 80% of its rated endurance.";
        }
        {
          # A SATA drive's reallocated (5), pending (197) and
          # offline-uncorrectable (198) sectors, by their raw counts, risen
          # above their lowest in the last day, as DriveFailing judges media
          # errors. SATA kernel names can swap at boot, which moves one
          # drive's counts onto another's series and reads there as a rise. So
          # the host's total for the attribute must rise too, which a swap
          # leaves alone. 5-minute steps keep the day's subquery small.
          alert = "DriveSectorsFailing";
          expr =
            let
              sectors = ''smartctl_device_attribute{attribute_id=~"5|197|198", attribute_value_type="raw"}'';
              total = "sum by (instance, attribute_id) (${sectors})";
            in
            ''
              max by (instance, device) (
                (${sectors} > min_over_time(${sectors}[1d]))
                  and on (instance, attribute_id) (${total} > min_over_time((${total})[1d:5m]))
              )
            '';
          labels.severity = "warning";
          annotations.summary = "{{ $labels.device }} on {{ $labels.instance }} has gained reallocated, pending or uncorrectable sectors in the last day.";
        }
        {
          # A drive the exporter was given but has never read publishes no
          # series at all, while the scrape still answers, so the two rules
          # above and ScrapeDown are all quiet: a sandbox that refuses the
          # device reads as a healthy drive. smartctl_devices counts the
          # drives it was given, and every drive it has read has an exit
          # status, whether or not its log carries a verdict. By host, since
          # an unread drive has no series to carry its name. 15 minutes for a
          # restart, which empties the exporter's cache until its first read.
          alert = "DriveUnread";
          expr = ''
            max by (instance) (smartctl_devices)
              > (
                count by (instance) (smartctl_device_smartctl_exit_status)
                or max by (instance) (smartctl_devices) * 0
              )
          '';
          for = "15m";
          labels.severity = "warning";
          annotations.summary = "smartctl_exporter on {{ $labels.instance }} has not read every drive it watches, so their health is unknown.";
        }
        {
          # vault's array, from fleet-btrfs (hosts/vault/array.nix): not
          # mounted where it belongs, or a member missing from the filesystem,
          # which a degraded mount by hand still is until the replace is done.
          # 5 minutes is the script's interval, past a boot's mounts.
          alert = "ArrayDegraded";
          expr = ''
            max by (instance) (fleet_array_mounted) == 0
              or min by (instance) (fleet_array_device_present) == 0
          '';
          for = "5m";
          labels.severity = "critical";
          annotations.summary = "The array on {{ $labels.instance }} is not mounted, or a drive is missing from it.";
        }
        {
          # Any of a member's error counters risen above its lowest in the
          # hour, as DriveFailing judges media errors. A replaced drive's
          # counters start again at 0, under its label.
          alert = "ArrayErrors";
          expr = ''
            max by (instance, device) (fleet_array_device_errors > min_over_time(fleet_array_device_errors[1h]))
          '';
          labels.severity = "warning";
          annotations.summary = "{{ $labels.device }} in the array on {{ $labels.instance }} has counted new read, write, flush, checksum or generation errors in the last hour.";
        }
        {
          # fleet-btrfs failing leaves array.prom as it last was, and after a
          # boot there is none: the two rules above then see nothing change.
          # Three runs missed, or no file in the day since one, with
          # node_exporter answering. A boot writes it within 2 minutes.
          alert = "ArrayStateStale";
          expr =
            let
              written = ''node_textfile_mtime_seconds{file="/run/fleet-metrics/array.prom"}'';
            in
            ''
              time() - max by (instance) (${written}) > 900
                or (
                  max by (instance) (present_over_time(${written}[1d]))
                    and on (instance) max by (instance) (up{job="node"}) == 1
                    unless on (instance) ${written}
                )
            '';
          for = "5m";
          labels.severity = "warning";
          annotations.summary = "The array's state on {{ $labels.instance }} has not been written for 15 minutes, so ArrayDegraded and ArrayErrors see nothing change.";
        }
        {
          # A Tang server whose keys no longer match the binding, as after a
          # reinstall: vault unlocks through the other alone. One that did
          # not answer has no verdict, and HostDown speaks for it.
          alert = "TangBindingStale";
          expr = "max by (instance, server) (fleet_tang_binding_current) == 0";
          labels.severity = "warning";
          annotations.summary = "{{ $labels.instance }}'s disk binding no longer matches {{ $labels.server }}'s Tang keys, so it unlocks through the other server alone.";
        }
        {
          # Frames that arrived damaged or could not be sent, which a healthy
          # link does not count. Not drops, which count ordinary things such
          # as frames for a protocol nothing here speaks. Every interface on
          # every host counted none over the store's first 4 days, to
          # 2026-10-15, so any error is a fault once it persists: some in
          # every 10 minutes for 30, as a failing cable, port or driver keeps
          # up, and a link reseated or renegotiating, a burst of seconds,
          # does not.
          #
          # Not tunnels, type 65534 (no link layer), which is WireGuard here.
          # Their errors are policy, not faults: a peer sending from an address
          # it is not allowed, as forge's full profile does with IPv6.
          alert = "InterfaceErrors";
          expr = ''
            sum by (instance, device) (increase({__name__=~"node_network_(receive|transmit)_errs_total"}[10m])) > 0
              unless on (instance, device) node_network_protocol_type == 65534
          '';
          for = "30m";
          labels.severity = "warning";
          annotations.summary = "{{ $labels.device }} on {{ $labels.instance }} has counted receive or transmit errors for 30 minutes.";
        }
        {
          # A link that keeps dropping. A drop and its return are 2 changes,
          # so this is more than 5 drops in an hour. HostDown misses it, since
          # the host answers in between. One push however many hosts it
          # reaches: all of them is the switch, one is its cable or port.
          #
          # The fleet's ports on the switch, and gate's wan, which changed
          # twice in their worst hour over 60 days to 2026-12-24. Not gate's
          # port for a wired client, which counts 11 as that machine sleeps
          # and wakes.
          alert = "LinkFlapping";
          expr = ''
            sum by (instance, device) (increase(node_network_carrier_changes_total{job="node", device=~"end0|lan|lan0|wan"}[1h])) > 10
          '';
          labels.severity = "warning";
          annotations.summary = "{{ $labels.device }} on {{ $labels.instance }} has lost its link more than 5 times in an hour.";
        }
        {
          # main's head unread for `headFresh` hours, which turns
          # RevisionBehind off. One failed read is a GitHub hiccup, which is
          # why fleet-main-revision is not in fleetAlerts; a dozen in a row is
          # not. A failed read leaves the last one in place, so the first term
          # sees it age. The second is the file missing altogether: it is in
          # /run, so after core5 boots it is gone until a read succeeds, and a
          # read that never does is the same fault, held to the same hours from
          # the last sample the store has. Named for this host, which reads the
          # head, so HostDown holds it back when the series stops with the rest
          # of core5's. 10 minutes for a new store, empty until the first read,
          # 2 minutes after boot.
          alert = "RevisionCheckStale";
          expr = ''
            label_replace(
              time() - max(fleet_main_revision_checked_timestamp_seconds) > ${toString headFresh} * 3600
                or absent_over_time(fleet_main_revision_checked_timestamp_seconds[${toString headFresh}h]),
              "instance", "${hostname}", "", ""
            )
          '';
          for = "10m";
          labels.severity = "warning";
          annotations.summary = "{{ $labels.instance }} has not read main's head for ${toString headFresh} hours, so RevisionBehind is judging no host.";
        }
      ]
      ++
        map
          (
            {
              hosts,
              for,
              why,
            }:
            {
              # How long a host has run something other than main's head,
              # judged only while that head is known: read in the last
              # `headFresh` hours. A head that has gone stale would flag every
              # host that upgraded past it. The revision is dropped, so a host
              # that upgrades but is still behind keeps its clock running.
              alert = "RevisionBehind";
              expr = ''
                max by (instance) (fleet_revision_info{${hosts}} unless on (revision) fleet_main_revision_info)
                  and on () (time() - max(fleet_main_revision_checked_timestamp_seconds) < ${toString headFresh} * 3600)
              '';
              inherit for;
              labels.severity = "warning";
              annotations.summary = "{{ $labels.instance }} has not run main's head for ${why}.";
            }
          )
          [
            # A day and a half has missed a night's upgrade: from a merge to
            # the next upgrade is a day at most, or a little more when the
            # first night outruns cache.yml.
            {
              hosts = ''instance!~"${byHand}"'';
              for = "36h";
              why = "36 hours, so it missed a night's upgrade";
            }
            # A host deployed by hand is behind after every merge until it is
            # deployed, so this is a reminder rather than a fault.
            {
              hosts = ''instance=~"${byHand}"'';
              for = "7d";
              why = "7 days";
            }
          ];
    }
    {
      # Hourly, since each rule reads weeks of samples.
      name = "reminders";
      interval = "1h";
      rules = [
        {
          # A peer's last handshake reads 0 until it connects after gate
          # boots, so its current value cannot say how long it has been
          # silent. The largest value over the window can: 0 does not raise
          # it, and any handshake in the window does. Only once the store has
          # held the peer for the whole window, or a new store would read every
          # peer as silent.
          alert = "WireGuardPeerSilent";
          expr = ''
            max by (instance, peer) (max_over_time(fleet_wireguard_last_handshake_timestamp_seconds[90d])) < time() - 90 * 86400
              and on (instance, peer) max by (instance, peer) (present_over_time(fleet_wireguard_last_handshake_timestamp_seconds[1d] offset 89d))
          '';
          labels.severity = "info";
          annotations.summary = "WireGuard peer {{ $labels.peer }} has not connected in 90 days. Review it, or revoke it (lib/wireguard-keys.nix).";
        }
        {
          # The latest end of a completed scrub in 40 days, which may itself
          # be older: the status file keeps the last scrub alone, so one
          # canceled since is read past. Or none, once fleet-btrfs has
          # written for the whole window.
          alert = "ScrubStale";
          expr =
            let
              completed = ''max by (instance) (max_over_time(fleet_array_scrub_last_end_timestamp_seconds{result="completed"}[40d]))'';
            in
            ''
              time() - ${completed} > 40 * 86400
                or (max by (instance) (present_over_time(fleet_array_mounted[1d] offset 39d)) unless on (instance) ${completed})
            '';
          labels.severity = "warning";
          annotations.summary = "The array on {{ $labels.instance }} has had no completed scrub in 40 days.";
        }
        {
          # The offsite drives (hosts/vault/offsite.nix), swapped monthly: the
          # newest backup across them past 35 days is a missed swap, and one
          # drive's own past 70, a drive that missed its turn. Or none at all
          # once the array has been up 35 days.
          alert = "BackupStale";
          expr =
            let
              newest = "max by (instance) (fleet_offsite_last_success_timestamp_seconds)";
            in
            ''
              time() - ${newest} > 35 * 86400
                or time() - max by (instance, drive) (fleet_offsite_last_success_timestamp_seconds) > 70 * 86400
                or (max by (instance) (present_over_time(fleet_array_mounted[1d] offset 35d)) unless on (instance) ${newest})
            '';
          labels.severity = "warning";
          annotations.summary = "{{ if $labels.drive }}Offsite drive {{ $labels.drive }} has taken no backup from {{ $labels.instance }} in 70 days.{{ else }}No offsite drive has taken a backup from {{ $labels.instance }} in 35 days.{{ end }}";
        }
        {
          # As of each drive's last run. A full drive fails its backup before
          # prune, so this leaves room to act at the next swap.
          alert = "OffsiteDriveFilling";
          expr = "max by (instance, drive) (fleet_offsite_used_bytes / fleet_offsite_size_bytes) > 0.8";
          labels.severity = "warning";
          annotations.summary = "Offsite drive {{ $labels.drive }} for {{ $labels.instance }} is {{ $value | humanizePercentage }} full.";
        }
        {
          # Immich dumps its database nightly onto the array (hosts/vault/immich.nix).
          # Two nights missed, so one slow night is not an alert.
          alert = "ImmichDumpStale";
          expr = "time() - max by (instance) (fleet_immich_dump_last_timestamp_seconds) > 2 * 86400";
          labels.severity = "warning";
          annotations.summary = "Immich on {{ $labels.instance }} has dumped no database in 2 days.";
        }
        {
          alert = "NavidromeBackupStale";
          expr = "time() - max by (instance) (fleet_navidrome_backup_last_timestamp_seconds) > 2 * 86400";
          labels.severity = "warning";
          annotations.summary = "Navidrome on {{ $labels.instance }} has made no backup in 2 days.";
        }
        {
          # Written only while the array is mounted: ArrayStateStale and ArrayDegraded cover it unmounted.
          alert = "SnapshotStale";
          expr = "time() - max by (instance, subvolume) (fleet_array_snapshot_last_timestamp_seconds) > 2 * 86400";
          labels.severity = "warning";
          annotations.summary = "The array on {{ $labels.instance }} has no snapshot of {{ $labels.subvolume }} from the last 2 days.";
        }
      ];
    }
  ];
}
