# A resolver's DNS metrics, end to end in VMs: core5 can scrape Unbound's
# exporter and AdGuard's counts on a resolver, nothing else on servers can, the
# counts answer the DNS dashboard's questions, and the unlogged segments
# and every client and name stay out of them. The resolver also answers the
# house's services' names, under a stand-in for their domain.
#
# `nix build .#checks.x86_64-linux.dns-metrics`. It needs KVM, which forge's
# daemon has; CI's vm-tests job runs it on pull requests.
#
# The resolver is core4's AdGuard and Unbound, from modules/adguardhome.nix and
# modules/unbound.nix, with modules/node-exporter.nix. sops-nix is a stand-in
# that renders templates from test values, since the real secrets decrypt only
# on the hosts. The VMs have no internet, so every recursion fails, which is
# what makes SERVFAIL countable here. The blocklists cannot be fetched, so a
# user rule and two local lists stand in for them. Another host on servers answers
# as the fallback, so AdGuard has one to turn to when Unbound is stopped.
#
# AdGuard's UI is behind the resolver's proxy, with a stand-in certificate,
# which lego's copy places as it would on core4: an admin machine logs in
# through it, another trusted source gets a 403, and core5's probe passes.
# tests/vault-proxy.nix covers the rest of the proxy.
{ net }:
let
  seg = net.segments;
  resolver = net.hosts.core4;
  fallback = net.hosts.lifeline;
  collector = net.hosts.${net.metricsCollector};
  unbound = "http://${resolver.ip}:${toString net.ports.unboundExporter}/metrics";
  node = "http://${resolver.ip}:${toString net.ports.nodeExporter}/metrics";
  blackbox = "http://127.0.0.1:${toString net.ports.blackboxExporter}/probe";
  store = "127.0.0.1:${toString net.ports.victoriaMetrics}";

  # A device on each segment lib/net.nix marks `logQueries = false`, on the
  # same wire as the resolver: an address from that segment's pool, with a
  # route to the resolver on the link, and one back. gate would route between
  # them; the source address AdGuard sees is the same either way.
  unlogged = builtins.filter (name: !(seg.${name}.logQueries or true)) (builtins.attrNames seg);
  clientIp = name: seg.${name}.pool.first;
  unloggedClient =
    name:
    { pkgs, ... }:
    {
      virtualisation.interfaces.end0.vlan = wire;
      environment.systemPackages = [ pkgs.dnsutils ];
      networking = {
        useDHCP = false;
        firewall.enable = false;
        interfaces.end0 = {
          ipv4.addresses = [
            {
              address = clientIp name;
              inherit (seg.${name}) prefixLength;
            }
          ];
          ipv4.routes = [
            {
              address = resolver.ip;
              prefixLength = 32;
            }
          ];
        };
      };
    };
  pyList = xs: "[${builtins.concatStringsSep ", " xs}]";

  # Test values only: the hosts' own are in sops.
  password = "test-metrics-password";
  hash = "$2y$10$2ZMx0m3OrqiM5BJqcxHoi.ABohczlg1.tMY/tMxZyyCdonshadB6q";
  domain = "services.example";
  services = pyList (
    map (name: ''("${name}", "${net.hosts.${net.services.${name}.host}.ip}")'') (
      builtins.attrNames net.services
    )
  );

  # The UI's site, an admin machine and another trusted source, both on the
  # `other` host below, and a root and a leaf for *.<domain>.
  ui = "adguard-core4.${domain}";
  admin =
    (builtins.head (
      builtins.filter (d: d.admin or false && d.segment == "trusted") (builtins.attrValues net.devices)
    )).ip;
  trusted = seg.trusted.pool.first;
  standIn =
    pkgs:
    pkgs.runCommand "stand-in-certificate" { nativeBuildInputs = [ pkgs.openssl ]; } ''
      mkdir $out && cd $out
      ec="-newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes"
      openssl req -x509 $ec -keyout ca.key -out ca.pem -subj /CN=stand-in -days 3650 \
        -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign
      printf 'subjectAltName=DNS:*.${domain}\nextendedKeyUsage=serverAuth\n' >ext
      openssl req $ec -keyout leaf.key -out leaf.csr -subj '/CN=*.${domain}'
      openssl x509 -req -in leaf.csr -CA ca.pem -CAkey ca.key -days 3650 -extfile ext -out leaf.crt
    '';

  # sops-nix, as far as modules/adguardhome.nix and modules/unbound.nix use it:
  # secrets declared, and templates written with each placeholder replaced.
  sopsStub =
    { lib, pkgs, ... }:
    {
      options.sops = {
        secrets = lib.mkOption {
          type = lib.types.attrsOf lib.types.attrs;
          default = { };
        };
        placeholder = lib.mkOption { type = lib.types.attrsOf lib.types.str; };
        templates = lib.mkOption {
          default = { };
          type = lib.types.attrsOf (
            lib.types.submodule (
              { name, config, ... }:
              {
                options.content = lib.mkOption { type = lib.types.str; };
                options.file = lib.mkOption {
                  type = lib.types.path;
                  default = pkgs.writeText name config.content;
                };
                options.path = lib.mkOption {
                  type = lib.types.str;
                  default = toString config.file;
                };
                # Read by nothing here: the store copy is world-readable.
                options.owner = lib.mkOption {
                  type = lib.types.str;
                  default = "root";
                };
                options.restartUnits = lib.mkOption {
                  type = lib.types.listOf lib.types.str;
                  default = [ ];
                };
              }
            )
          );
        };
      };
      config.sops.placeholder = {
        adguard-admin-hash = "$2b$10$00000000000000000000000000000000000000000000000000000";
        adguard-metrics-hash = hash;
        adguard-metrics-password = password;
        services-domain = domain;
      };
    };

  wire = 1;
  onServers =
    ip:
    { pkgs, ... }:
    {
      virtualisation.interfaces.end0.vlan = wire;
      environment.systemPackages = [ pkgs.dnsutils ];
      networking = {
        useDHCP = false;
        firewall.enable = false;
        interfaces.end0.ipv4.addresses = [
          {
            address = ip;
            inherit (seg.servers) prefixLength;
          }
        ];
      };
    };
in
{
  name = "dns-metrics";

  node.specialArgs = {
    inherit net;
    hostname = "core4";
  };

  nodes = {
    resolver =
      { lib, pkgs, ... }:
      {
        imports = [
          sopsStub
          # As hosts/common/resolver.nix imports them, but for the fallback
          # below.
          (import ../modules/adguardhome.nix { adminUser = "core4"; })
          (import ../modules/unbound.nix { })
          ../modules/proxy.nix
          ../modules/node-exporter.nix
          ../modules/kernel-hardening.nix
          {
            options.fleetAlerts = lib.mkOption {
              type = lib.types.attrsOf (lib.types.listOf lib.types.str);
              default = { };
            };
          }
        ];

        # No VM reaches the CA, so lego's run is a stand-in, and the test
        # places its files.
        sops.secrets.services-dns-token.path = toString (pkgs.writeText "token" "stand-in");
        systemd.services.services-certificate = {
          wantedBy = lib.mkForce [ ];
          serviceConfig.ExecStart = lib.mkForce "${pkgs.coreutils}/bin/true";
        };
        environment.etc.stand-in.source = standIn pkgs;

        virtualisation.interfaces.end0.vlan = wire;
        environment.systemPackages = [
          pkgs.dnsutils
          pkgs.jq
        ];
        networking = {
          useDHCP = false;
          interfaces.end0 = {
            ipv4.addresses = [
              {
                address = resolver.ip;
                inherit (seg.servers) prefixLength;
              }
            ];
            ipv4.routes =
              map
                (address: {
                  inherit address;
                  prefixLength = 32;
                })
                (
                  map clientIp unlogged
                  ++ [
                    admin
                    trusted
                  ]
                );
          };
          # As hosts/common/resolver.nix opens it.
          firewall.interfaces.end0 = {
            allowedTCPPorts = [ 53 ];
            allowedUDPPorts = [ 53 ];
          };
        };

        services.adguardhome.settings.user_rules = [ "||blocked.test^" ];
        # One of the security lists and an ad list, under their own names,
        # which is how the module tells them apart. AdGuard reads a list from
        # a file only where its patterns allow.
        services.adguardhome.settings.filters = lib.mkForce (
          lib.imap1
            (id: l: {
              enabled = true;
              inherit id;
              inherit (l) name;
              url = toString (pkgs.writeText "list-${toString id}.txt" "0.0.0.0 ${l.domain}\n");
            })
            [
              {
                name = "Phishing Army";
                domain = "phish.list.test";
              }
              {
                name = "StevenBlack Unified";
                domain = "ads.list.test";
              }
            ]
        );
        services.adguardhome.settings.filtering.safe_fs_patterns = [ "/nix/store/*" ];
        # The public resolvers are out of reach here. Forced, since AdGuard's
        # settings would otherwise join the two lists.
        services.adguardhome.settings.dns.fallback_dns = lib.mkForce [ fallback.ip ];

        # modules/ssh.nix sets it on every host, and the exporters' binds rely
        # on it at boot.
        boot.kernel.sysctl."net.ipv4.ip_nonlocal_bind" = 1;
      };

    # The collector's probes, with a store of its own scraping them every 5
    # seconds, so the scrape jobs and their labels are tested as well as the
    # exporter. Its ping targets are the public resolvers, which no VM reaches.
    core5 =
      { pkgs, ... }:
      {
        imports = [
          sopsStub
          (onServers collector.ip)
          ../modules/blackbox.nix
        ];
        security.pki.certificateFiles = [ "${standIn pkgs}/ca.pem" ];
        services.victoriametrics = {
          enable = true;
          listenAddress = store;
          prometheusConfig.global.scrape_interval = "5s";
        };
      };

    # Another host on servers, as the switch or the AP is, refused by the
    # exporters. It answers DNS as the resolver's fallback, with one address
    # for every name. It also holds an admin machine's address on trusted, and
    # another trusted device's, where gate would route between them.
    other = {
      imports = [ (onServers fallback.ip) ];
      networking.interfaces.end0.ipv4.addresses =
        map
          (address: {
            inherit address;
            inherit (seg.trusted) prefixLength;
          })
          [
            admin
            trusted
          ];
      services.dnsmasq = {
        enable = true;
        resolveLocalQueries = false;
        settings = {
          no-resolv = true;
          address = "/#/192.0.2.1";
        };
      };
    };
  }
  // builtins.listToAttrs (
    map (name: {
      inherit name;
      value = unloggedClient name;
    }) unlogged
  );

  testScript = ''
    import re

    start_all()

    resolver.wait_for_unit("adguardhome.service")
    resolver.wait_for_unit("unbound.service")
    resolver.wait_for_unit("prometheus-unbound-exporter.service")
    resolver.wait_for_unit("prometheus-node-exporter.service")
    other.wait_for_unit("dnsmasq.service")
    unlogged = ${pyList unlogged}
    for m in [core5] + unlogged:
        m.wait_for_unit("network.target")
    resolver.wait_until_succeeds("dig +time=2 +tries=1 @127.0.0.1 example.lan | grep -q 'status: NXDOMAIN'", timeout=60)

    def series(text, name):
        out = []
        for line in text.splitlines():
            m = re.match(r"^([a-zA-Z_:][a-zA-Z0-9_:]*)(?:\{(.*)\})? (\S+)$", line)
            if m and m.group(1) == name:
                labels = dict(re.findall(r'(\w+)="([^"]*)"', m.group(2) or ""))
                out.append((labels, float(m.group(3))))
        return out

    def one(text, name, **want):
        hits = [v for labels, v in series(text, name) if all(labels.get(k) == w for k, w in want.items())]
        assert len(hits) == 1, f"{name} {want}: {hits}"
        return hits[0]

    def total(text, name):
        return sum(v for _, v in series(text, name))

    def scrape(url):
        return core5.wait_until_succeeds(f"curl -sf --max-time 5 {url}", timeout=60)

    def adguard():
        # The timer runs it every 30 seconds; this reads now instead. Asked
        # this often, systemd's start limit would refuse it.
        resolver.succeed("systemctl reset-failed adguard-metrics.service; systemctl start adguard-metrics.service")
        return scrape("${node}")

    def probe(module, target):
        text = core5.succeed(f"curl -sf --max-time 10 '${blackbox}?module={module}&target={target}'")
        return one(text, "probe_success")

    def dig(m, name, n=1):
        for i in range(n):
            m.succeed(f"dig +time=5 +tries=1 @${resolver.ip} {name} > /dev/null")

    with subtest("both exporters bind the resolver's address alone"):
        listening = resolver.succeed("ss -ltnH")
        print(listening)
        for port in ("${toString net.ports.nodeExporter}", "${toString net.ports.unboundExporter}"):
            assert f"${resolver.ip}:{port} " in listening, f"nothing on ${resolver.ip}:{port}"
            for wildcard in ("0.0.0.0", "*", "[::]"):
                assert f"{wildcard}:{port} " not in listening, f"{port} listens on {wildcard}"

    with subtest("another host on servers is refused"):
        other.fail("curl -sf --max-time 5 ${unbound}")
        other.fail("curl -sf --max-time 5 ${node}")

    # From core5, as any trusted client would ask: a name that fails
    # recursion, a local name twice, so the second is a cache hit, and a
    # blocked one.
    dig(core5, "example.com", 3)
    dig(core5, "printer.lan", 2)
    dig(core5, "ads.blocked.test", 4)

    text = scrape("${unbound}")
    stats = adguard()

    with subtest("Unbound: answers by code, cache, latency, DNSSEC, drops"):
        print(f"{sum(1 for l in text.splitlines() if l.startswith('unbound_'))} Unbound series")
        assert one(text, "unbound_up") == 1
        assert one(text, "unbound_answer_rcodes_total", rcode="SERVFAIL") >= 1
        assert one(text, "unbound_answer_rcodes_total", rcode="NXDOMAIN") >= 2
        assert total(text, "unbound_queries_total") >= 5
        assert total(text, "unbound_cache_hits_total") >= 1
        one(text, "unbound_response_time_seconds_count")
        one(text, "unbound_answers_bogus")
        one(text, "unbound_rrset_bogus_total")
        for name in ("unbound_queries_discard_timeout", "unbound_queries_wait_limit", "unbound_request_list_exceeded_total"):
            assert series(text, name), f"no {name}"

    with subtest("AdGuard: queries, blocks, time, and its upstreams by role"):
        print("\n".join(l for l in stats.splitlines() if l.startswith("fleet_adguard")))
        assert one(stats, "fleet_adguard_up") == 1
        assert one(stats, "fleet_adguard_queries_total") >= 9
        assert one(stats, "fleet_adguard_blocked_total") >= 4
        assert one(stats, "fleet_adguard_processing_seconds_total") > 0
        assert one(stats, "fleet_adguard_upstream_responses_total", upstream="primary") >= 1
        assert one(stats, "fleet_adguard_upstream_seconds_total", upstream="primary") > 0
        assert one(stats, "fleet_adguard_upstream_responses_total", upstream="fallback") == 0
        roles = {l["upstream"] for l, _ in series(stats, "fleet_adguard_upstream_responses_total")}
        assert roles == {"primary", "fallback"}, roles

    with subtest("AdGuard: a security list's blocks, by list, and no ad list's"):
        resolver.wait_until_succeeds("curl -sf -u metrics:${password} http://127.0.0.1:${toString net.ports.adguardWeb}/control/filtering/status | jq -e '[.filters[] | select(.rules_count > 0)] | length == 2'", timeout=60)
        before = one(adguard(), "fleet_adguard_security_blocked", list="Phishing Army")
        for name in ("phish.list.test", "ads.list.test"):
            core5.succeed(f"dig +short +time=5 +tries=1 @${resolver.ip} {name} | grep -qx 0.0.0.0")
        dig(core5, "phish.list.test")
        dig(core5, "ads.list.test", 3)
        after = adguard()
        print("\n".join(l for l in after.splitlines() if "security" in l))
        assert one(after, "fleet_adguard_security_blocked", list="Phishing Army") == before + 2
        lists = {l["list"] for l, _ in series(after, "fleet_adguard_security_blocked")}
        assert lists == {"Phishing Army"}, lists

    with subtest("the unlogged segments are counted by Unbound alone, and by no client"):
        before = adguard()
        beforeUnbound = total(scrape("${unbound}"), "unbound_queries_total")
        # Names that reach Unbound, and one that AdGuard blocks.
        for m in unlogged:
            dig(m, f"{m.name}-a.example.net", 5)
            dig(m, "ads.blocked.test", 5)
            dig(m, "phish.list.test", 5)
        after = adguard()
        afterUnbound = total(scrape("${unbound}"), "unbound_queries_total")
        # Not higher: AdGuard's count can only fall, at the top of an hour.
        assert one(after, "fleet_adguard_queries_total") <= one(before, "fleet_adguard_queries_total")
        assert one(after, "fleet_adguard_blocked_total") <= one(before, "fleet_adguard_blocked_total")
        assert one(after, "fleet_adguard_security_blocked", list="Phishing Army") <= one(before, "fleet_adguard_security_blocked", list="Phishing Army")
        assert afterUnbound >= beforeUnbound + 5 * len(unlogged), (beforeUnbound, afterUnbound)

    with subtest("the unlogged segments are still filtered"):
        for m in unlogged:
            for name in ("ads.blocked.test", "phish.list.test"):
                answer = m.succeed(f"dig +short +time=5 +tries=1 @${resolver.ip} {name}").strip()
                assert answer == "0.0.0.0", f"{m.name} got {answer!r} for {name}"

    with subtest("no client address and no name in either source"):
        ours = [l for l in adguard().splitlines() if l.startswith("fleet_adguard")]
        for t in (scrape("${unbound}").splitlines(), ours):
            for line in t:
                if line.startswith("#"):
                    continue
                for needle in ("${collector.ip}", ${
                  builtins.concatStringsSep ", " (map (n: "\"${clientIp n}\"") unlogged)
                }, "example", "blocked.test", "list.test", ".lan"):
                    assert needle not in line, line

    with subtest("core5's probes: each resolver answers, and pings leave"):
        core5.wait_for_unit("prometheus-blackbox-exporter.service")
        before = one(adguard(), "fleet_adguard_queries_total")
        assert probe("resolver", "${resolver.ip}") == 1
        assert probe("ping", "${fallback.ip}") == 1
        # Through the store, under the resolver's name.
        core5.wait_until_succeeds("curl -sf --get http://${store}/api/v1/query --data-urlencode 'query=probe_success{job=\"probe-resolver\",instance=\"core4\"} == 1' | grep -q '\"core4\"'", timeout=60)
        # A failure looks like one: the public resolvers are out of reach here.
        core5.wait_until_succeeds("curl -sf --get http://${store}/api/v1/query --data-urlencode 'query=probe_success{job=\"probe-ping\"} == 0' | grep -q probe-ping", timeout=60)
        # The services' probes, by host and service, and by public resolver,
        # service and record type. Nothing here answers them, and no label
        # carries the domain. The public names' first scrape falls anywhere in
        # their 5 minutes.
        for selector, timeout in (
            ('probe_success{job="probe-https",instance="${net.services.photos.host}",service="photos"}', 60),
            ('probe_dns_answer_rrs{job="probe-public-name",instance="${(builtins.head net.encryptedResolvers).ip}",service="music",type="AAAA"}', 360),
        ):
            core5.wait_until_succeeds(f"curl -sf --get http://${store}/api/v1/query --data-urlencode 'query={selector} == 0' | grep -q '\"service\"'", timeout=timeout)
        labels = core5.succeed("curl -sf --get http://${store}/api/v1/series --data-urlencode 'match[]={job=~\"probe-https|probe-public-name\"}'")
        assert "photos" in labels and "${domain}" not in labels, labels
        # The probes pass through AdGuard without being counted there.
        assert one(adguard(), "fleet_adguard_queries_total") <= before
        # Nor logged, where the queries before them are. AdGuard keeps recent
        # entries in memory, so this asks it rather than reading the file.
        querylog = resolver.succeed("curl -sf -u metrics:${password} 'http://127.0.0.1:${toString net.ports.adguardWeb}/control/querylog?limit=1000'")
        assert "blocked.test" in querylog, "the query log is empty"
        assert "${net.resolverProbe}" not in querylog, "the probe is in the query log"

    with subtest("the services' names: each at its host's address, nothing else under the domain"):
        for name, ip in ${services}:
            answer = core5.succeed(f"dig +short +time=5 +tries=1 @${resolver.ip} {name}.${domain}").strip()
            assert answer == ip, f"{name}.${domain}: {answer!r}"
        for query in ("unknown.${domain}", "_acme-challenge.${domain} TXT"):
            core5.succeed(f"dig +time=5 +tries=1 @${resolver.ip} {query} | grep -q 'status: NXDOMAIN'")

    with subtest("AdGuard's UI: on loopback alone, and through the proxy to an admin machine"):
        for line in resolver.succeed("ss -Htln 'sport = :${toString net.ports.adguardWeb}'").strip().split("\n"):
            assert "127.0.0.1:" in line, line
        other.fail("curl -s --connect-timeout 3 http://${resolver.ip}:${toString net.ports.adguardWeb}/")
        # lego's files, as it leaves them, then the unit's copy and reload.
        state = "/var/lib/services-certificate"
        owner = "-o services-certificate -g services-certificate"
        resolver.succeed(
            f"install -d -m 0700 {owner} {state} {state}/certificates",
            f"install -m 0600 {owner} /etc/stand-in/leaf.crt {state}/certificates/services.crt",
            f"install -m 0600 {owner} /etc/stand-in/leaf.key {state}/certificates/services.key",
            "systemctl start services-certificate.service",
        )
        resolver.wait_for_unit("caddy.service")
        resolver.wait_for_open_port(443, "${resolver.ip}")
        site = "https://${ui}"
        def curl(source, *args):
            return other.succeed(f"curl -s -k --resolve ${ui}:443:${resolver.ip} --interface {source} {' '.join(args)}")
        login = '{"name": "metrics", "password": "${password}"}'
        code = curl("${admin}", "-c /tmp/jar -o /dev/null -w '%{http_code}'", f"--json '{login}'", f"{site}/control/login")
        assert code == "200", code
        assert '"version"' in curl("${admin}", "-f -b /tmp/jar", f"{site}/control/status")
        for source in ("${trusted}", "${fallback.ip}"):
            code = curl(source, "-o /dev/null -w '%{http_code}'", f"{site}/login.html")
            assert code == "403", (source, code)
        # core5's probe, which checks the certificate against its CAs.
        assert probe("https-adguard-core4", "https://${resolver.ip}/login.html") == 1

    with subtest("AdGuard down is fleet_adguard_up 0, with no counters"):
        resolver.succeed("systemctl stop adguardhome.service")
        down = adguard()
        assert one(down, "fleet_adguard_up") == 0
        assert not series(down, "fleet_adguard_queries_total")
        assert probe("resolver", "${resolver.ip}") == 0
        resolver.succeed("systemctl start adguardhome.service")
        resolver.wait_until_succeeds("dig +time=2 +tries=1 @127.0.0.1 example.lan | grep -q 'status: NXDOMAIN'", timeout=60)

    with subtest("Unbound stopped: AdGuard answers from its fallback, and says so"):
        resolver.succeed("systemctl stop unbound.service")
        core5.succeed("dig +time=10 +tries=1 @${resolver.ip} fallback.example.org | grep -q 192.0.2.1")
        stats = adguard()
        assert one(stats, "fleet_adguard_upstream_responses_total", upstream="fallback") >= 1
        # Each failed exchange with Unbound wrote the name to AdGuard's
        # output, and journald dropped the line. The rest of AdGuard's log is
        # still there, so the filter is not dropping everything. --sync waits
        # for journald to take in what was written before it.
        resolver.succeed("journalctl --sync")
        failed = resolver.succeed("journalctl -q --no-pager -o cat -u adguardhome -g 'exchange failed' || true")
        assert failed.strip() == "", f"a failed exchange is in the journal:\n{failed}"
        assert "fallback.example.org" not in resolver.succeed("journalctl -q --no-pager -o cat -u adguardhome")
        resolver.succeed("journalctl -q --no-pager -o cat -u adguardhome -g 'dnsproxy: starting dns proxy server' | grep -q .")
        # Stopping Unbound stopped its exporter, which requires it, and
        # starting Unbound again does not start the exporter with it.
        resolver.succeed("systemctl start unbound.service prometheus-unbound-exporter.service")
        assert one(scrape("${unbound}"), "unbound_up") == 1
  '';
}
