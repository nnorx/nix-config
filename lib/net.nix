# The fleet's network topology, the one source of LAN addressing. Consumers
# read attribute names, never values, so renumbering touches one file. Nothing
# here identifies hardware: a device has a role name and an address, and its
# MAC is in gate's sops file (docs/network.md, "Naming a device").
{
  # The third octet is the VLAN id. gate holds .1 in every segment
  # (`gateway`); below .100 is statics and reservations, .100-.240 the pool,
  # and .241+ is left alone. 192.168 rather than 10/8, because a managed VPN
  # client on one laptop routes a wide slice of 10/8 into its tunnel.
  # `subnet` is explicit because Kea and nftables want CIDR.
  segments = {
    # Laptops and phones. Full access, but for SSH and `adminPorts` on
    # servers, which are the admin machines' alone.
    trusted = {
      id = 10;
      subnet = "192.168.10.0/24";
      gateway = "192.168.10.1";
      prefixLength = 24;
      pool = {
        first = "192.168.10.100";
        last = "192.168.10.240";
      };
    };

    # The Pis, the switch, the AP. Reachable from trusted. Its own segment
    # because the port-53 redirect keeps the client's source only across
    # subnets: on one, the reply comes from an address the client never asked.
    #
    # No `pool`: its devices are static, so they do not depend on DHCP, and
    # Kea stays off the trunk parent `lan0`, where raw sockets also see tagged
    # frames (AF_PACKET before VLAN demux) and would hand iot devices servers
    # addresses. hosts/gate/routing.nix serves DHCP only where a pool exists.
    servers = {
      id = 20;
      subnet = "192.168.20.0/24";
      gateway = "192.168.20.1";
      prefixLength = 24;

      # Never in `exitSegments`: it carries what recovery needs, which must
      # never wait on the provider. modules/net-assertions.nix reads `exit`.
      exit = false;
    };

    # Cameras, plugs, TVs. No LAN access, WAN only.
    iot = {
      id = 30;
      subnet = "192.168.30.0/24";
      gateway = "192.168.30.1";
      prefixLength = 24;
      pool = {
        first = "192.168.30.100";
        last = "192.168.30.240";
      };
    };

    # One centrally managed laptop. Isolated both ways: its software cannot be
    # audited from here, and the house's traffic has no business reaching a
    # machine held to someone else's policy. It reaches the internet and the
    # fleet resolvers on port 53, and nothing else.
    work = {
      id = 50;
      subnet = "192.168.50.0/24";
      gateway = "192.168.50.1";
      prefixLength = 24;

      # Filtered but not logged, since a record of that machine's lookups is
      # not ours to hold. modules/adguardhome.nix reads this on every resolver.
      logQueries = false;

      # Never in `exitSegments`: it has its own managed VPN.
      exit = false;
      pool = {
        first = "192.168.50.100";
        last = "192.168.50.240";
      };
    };

    # Visitors. Internet only, client isolation on.
    guest = {
      id = 40;
      subnet = "192.168.40.0/24";
      gateway = "192.168.40.1";
      prefixLength = 24;
      pool = {
        first = "192.168.40.100";
        last = "192.168.40.240";
      };
    };

    # Devices the house does not manage. Filtered like trusted, but not
    # logged and out `wan`: their lookups are not ours to hold, nor their
    # traffic ours to route through the exit.
    #
    # Three costs, accepted (docs/privacy.md, "The household segment"):
    # with `exitResolvers` the Pis recurse through the exit tunnel, so geo-DNS
    # answers for the exit city; a list that breaks an app leaves no log line
    # to say which; and a phone set to strict Private DNS gets no DNS, since
    # 853 is refused.
    household = {
      id = 70;
      subnet = "192.168.70.0/24";
      gateway = "192.168.70.1";
      prefixLength = 24;
      logQueries = false;

      # Never in `exitSegments`: staying out of it is the segment's purpose.
      exit = false;
      pool = {
        first = "192.168.70.100";
        last = "192.168.70.240";
      };
    };

    # Remote peers over WireGuard on gate ("Inbound remote access" in
    # docs/router.md). Not a VLAN: `id` keeps the third-octet convention and
    # keeps 60 out of use as a tag. No pool. A peer's address is its identity
    # in gate's firewall, authenticated by its key: WireGuard drops a packet
    # whose source is not the address bound to the key that sent it.
    vpn = {
      id = 60;
      subnet = "192.168.60.0/24";
      gateway = "192.168.60.1";
      prefixLength = 24;
      peers = {
        forge = "192.168.60.10";
        phone = "192.168.60.20";
      };

      # What each peer may reach beyond DNS, read by gate's forward rules:
      #   ssh       SSH to every server, and to gate itself
      #   internet  out `wan`, for a full-tunnel profile
      #   <service> a `services` entry: its host's 443, where the proxy admits
      #             the peer to that site alone, behind the service's login
      # The phone gets DNS only, as the device most likely to be lost.
      #
      # DNS is every peer's and not a grant, because it cannot be refused: port
      # 53 is redirected on the tunnel too, ahead of every tunnel rule. The
      # tunnel does not work from the LAN, where a packet to gate's public
      # address arrives on a LAN interface. modules/net-assertions.nix checks
      # every entry.
      grants = {
        forge = [
          "ssh"
          "internet"
          "photos"
          "music"
          "drive"
        ];
        phone = [ ];
      };

      # Each but `internet` is a forward rule in hosts/gate/wireguard.nix,
      # which asserts that its rules and this list agree.
      grantNames = [
        "ssh"
        "internet"
      ];
    };
  };

  # Per-host wired NIC. The Pi 4 and 5 name their onboard NIC end0.
  hosts = {
    core4 = {
      ip = "192.168.20.32";

      iface = "end0";
      segment = "servers";
      sshInterfaces = [ "end0" ];
    };
    core5 = {
      ip = "192.168.20.49";

      iface = "end0";
      segment = "servers";
      sshInterfaces = [ "end0" ];
    };

    # Second, independent DNS path.
    lifeline = {
      ip = "192.168.20.11";

      iface = "end0";
      segment = "servers";
      sshInterfaces = [ "end0" ];
    };

    # The NAS, deployed by hand as gate is. `lan` is a role name, given to its
    # one wired port by a .link file in hosts/vault.
    vault = {
      ip = "192.168.20.40";

      iface = "lan";
      segment = "servers";
      sshInterfaces = [ "lan" ];
    };

    # gate (CWWK N100, 4x i226) has no `ip` or `iface`, which serve
    # hosts/common's one address and gateway: it holds .1 in every segment
    # (hosts/gate/routing.nix) and routes out `wan`. The WAN port is
    # `wanIface`, not `iface`, so an `ip` added here cannot configure a LAN
    # address on the port facing the internet. Nothing may assume gate has an
    # `ip`: consumers read `.ip` unguarded for the hosts a list names, so a list
    # that may name gate reads it another way, as `metricsTargets` does.
    gate = {
      # The segment gate's exporters bind and are scraped on, at its gateway
      # address. modules/net-assertions.nix holds it to the collector's
      # segment, so a scrape never crosses gate's forward chain.
      metricsSegment = "servers";

      # Listed rather than derived, because this is a security control: a new
      # interface must not become an SSH surface unasked. Never `wan`. Before
      # removing one, prove SSH over another. `br-trusted` holds the admin
      # machines; `lan0` is the trunk, untagged servers. Read literally: an
      # interface name is not a stable description of what is behind it.
      sshInterfaces = [
        "lan0"
        "br-trusted"
      ];

      # Role names, pinned to PCI paths by .link files in hosts/gate; the
      # kernel never generates names in this shape. A PCI path rather than a
      # MAC, so a systemd naming change cannot reorder the ports and no
      # hardware id enters the repo; a MAC check after the rename catches
      # firmware renumbering the buses. Sockets ETH0-ETH3 map in order.
      #   wan   ETH0  the modem
      #   lan0  ETH1  tagged trunk to the Flex switch, every segment on it
      #   lan1  ETH2  untagged trusted, a dedicated 2.5G run to one machine,
      #               bridged (see hosts/gate/routing.nix)
      #   lan2  ETH3  spare, left down
      nics = {
        wan = "pci-0000:02:00.0";
        lan0 = "pci-0000:03:00.0";
        lan1 = "pci-0000:04:00.0";
        lan2 = "pci-0000:05:00.0";
      };
      wanIface = "wan";

      # Named here beside `wanIface` so hosts/gate reads one copy of each,
      # which follows a rename. modules/net-assertions.nix holds each to `nics`.
      trunkIface = "lan0";
      wiredIface = "lan1";

      # Not in `sshInterfaces`, which would open SSH to every peer;
      # hosts/gate/wireguard.nix opens it per peer.
      vpnIface = "wg0";

      # gate's client tunnel to the VPN provider, hosts/gate/exit.nix.
      exitIface = "wg-exit";
    };
  };

  # Devices a rule names, by role. Each one's MAC is `mac-<name>` in
  # secrets/gate.yaml, and its address sits below the pool, so Kea leases it
  # to nothing else. A role name says what a rule needs: no model, no room.
  #
  # `admin` marks a machine with a key in lib/ssh-keys.nix: on trusted, only
  # these reach SSH and `adminPorts` on servers.
  devices = {
    forge = {
      segment = "trusted";
      ip = "192.168.10.10";
      admin = true;
    };
    wsl = {
      segment = "trusted";
      ip = "192.168.10.11";
      admin = true;
    };
    govee-1 = {
      segment = "iot";
      ip = "192.168.30.21";
    };
    govee-2 = {
      segment = "iot";
      ip = "192.168.30.22";
    };
    govee-3 = {
      segment = "iot";
      ip = "192.168.30.23";
    };
  };

  # For hosts/gate/govee.nix and core5. Named rather than derived from
  # `devices`: a rule reads a role, not "every device on iot".
  goveeLights = [
    "govee-1"
    "govee-2"
    "govee-3"
  ];

  # The UIs that administer something, as names in `ports`, which from trusted
  # only the admin `devices` reach on servers, as with SSH. The rest of trusted
  # keeps everything else there, Home Assistant and DNS among it. A UI behind a
  # host's proxy is an `admin` entry in `services` instead, so this holds only
  # one that cannot sit behind a proxy.
  adminPorts = [ ];

  # The tunnel MTU, on gate and every peer. Over a mobile hotspot,
  # don't-fragment pings found 1376 the largest inner packet to survive (1436
  # on the wire); larger ones vanished silently, so WireGuard's default 1420
  # left the tunnel up and carrying nothing. 1280 is the floor, because IPv6
  # inside the tunnel refuses anything smaller: 1340 on the wire. Peers set by
  # hand need it in their app.
  vpnMtu = 1280;

  # Segments whose internet traffic leaves through the exit tunnel rather than
  # `wan`, failing closed (docs/router.md, "Exit tunnel"). Each is turned on
  # in a deploy of its own. Never a segment marked `exit = false`.
  exitSegments = [ "trusted" ];

  # The exit tunnel's routing table, and its MTU: don't-fragment pings of 1392
  # bytes crossed the provider with `wan` at 1500, and nothing larger did.
  exitTable = {
    id = 100;
    name = "exit";
  };
  exitMtu = 1420;

  # Whether the resolvers' port 53 out of the house, their recursion, takes
  # the exit tunnel, failing closed as a segment does. gate marks it with
  # `exitMark` and routes the mark into the exit table.
  exitResolvers = true;
  exitMark = 100;

  # AdGuard over Unbound, handed out by DHCP and the target of gate's port-53
  # redirect. Named by host, so consumers read both address and segment.
  resolvers = [
    "core4"
    "lifeline"
  ];

  # What core5's probe asks each resolver (modules/blackbox.nix). Unbound
  # answers it NXDOMAIN itself, so the probe needs neither the WAN nor the
  # cache, and AdGuard leaves it out of its log (modules/adguardhome.nix).
  resolverProbe = "resolver-probe.lan";

  # For what must not depend on the fleet's own: AdGuard's bootstrap, core5
  # and guest. Two operators, so one outage does not take both, and not
  # Google, which the fleet exists partly to keep out of its DNS path.
  publicResolvers = [
    "1.1.1.1" # Cloudflare
    "9.9.9.9" # Quad9
  ];

  # DNS over TLS: forge's away from home (hosts/forge/dns.nix), and all of
  # core5's (hosts/core5/dns.nix). One operator, since systemd-resolved stays
  # on whichever server last answered, so a second would collect lookups after
  # any hiccup in the first. Quad9 keeps no client addresses and refuses
  # known-malicious names, as AdGuard does.
  encryptedResolvers = [
    {
      ip = "9.9.9.9";
      name = "dns.quad9.net";
    }
    {
      ip = "149.112.112.112";
      name = "dns.quad9.net";
    }
  ];

  # core5's time (hosts/core5/dns.nix): Cloudflare's.
  timeServers = [
    "162.159.200.1"
    "162.159.200.123"
  ];

  # Where each Unbound fetches the root zone (RFC 8806, modules/unbound.nix):
  # the list from Unbound's example configuration, IPv4 alone as Unbound
  # recurses over IPv4. Losing them all costs the local copy, not resolution.
  rootZoneSources = [
    "170.247.170.2" # b.root-servers.net
    "192.33.4.12" # c.root-servers.net
    "199.7.91.13" # d.root-servers.net
    "192.5.5.241" # f.root-servers.net
    "192.112.36.4" # g.root-servers.net
    "193.0.14.129" # k.root-servers.net
    "192.0.47.132" # xfr.cjr.dns.icann.org
    "192.0.32.132" # xfr.lax.dns.icann.org
  ];

  # The Govee LAN API's scan group. It is SSDP's, but gate lets only
  # `ports.goveeScan` through to iot.
  goveeGroup = "239.255.255.250";

  # Named rather than derived from `hosts`, since each target opens a port to
  # the collector (docs/observability.md). gate is scraped at `metricsSegment`.
  # Each target also uploads its journal to the collector (modules/logs.nix).
  metricsCollector = "core5";
  metricsTargets = [
    "core4"
    "lifeline"
    "core5"
    "gate"
    "vault"
  ];

  # Targets whose drives the collector also scrapes, through smartctl_exporter
  # (modules/smartctl.nix), which each imports with its drives' names. Named
  # here because the collector cannot see another host's imports.
  driveHealthTargets = [
    "core5"
    "vault"
  ];

  # Hosts deployed by hand, which RevisionBehind gives a week rather than a
  # night's upgrade.
  deployedByHand = [
    "gate"
    "vault"
  ];

  # Ports forming contracts between hosts, so they cannot live in one module:
  # each resolver's AdGuard dials its own unbound.
  ports = {
    unbound = 5335;

    adguardWeb = 3000; # on each resolver's loopback behind its proxy

    # UniFi controller, in containers on core5, which the switch and AP reach.
    unifiUi = 8443; # HTTPS admin UI, on core5's loopback behind its proxy
    unifiInform = 8080; # devices POST their state here
    unifiStun = 3478; # UDP, keeps devices reachable behind NAT
    unifiDiscovery = 10001; # UDP, device discovery

    homeAssistant = 8123; # on core5's loopback behind its proxy

    # Govee's LAN API, fixed in the lights' firmware; see hosts/gate/govee.nix.
    goveeScan = 4001; # UDP, multicast discovery, to the lights
    goveeReply = 4002; # UDP, scan replies and status, to core5
    goveeCommand = 4003; # UDP, control, to each light

    # The metrics stack (docs/observability.md). vmauth holds the store's
    # default port and passes reads alone, so a query there goes through it.
    # Grafana is at 3030, since 3000 is adguardWeb.
    nodeExporter = 9100;
    victoriaMetrics = 8428;
    victoriaMetricsStore = 8430;
    grafana = 3030;

    # The fleet's journals (modules/logs.nix): the store on the collector's
    # loopback, and a vmauth on its address passing journal uploads alone.
    victoriaLogs = 9428;
    victoriaLogsInsert = 9429;
    # A second vmauth, on loopback, passing reads alone.
    victoriaLogsQuery = 9430;

    # On the collector's loopback (modules/alerting.nix). vmalert's default,
    # 8880, is the UniFi guest portal on the same host.
    vmalert = 8881;
    # The second vmalert, over VictoriaLogs.
    vmalertLogs = 8882;
    alertmanager = 9093;

    # Kea's pool usage, from its control socket, on gate's metricsSegment.
    keaExporter = 9547;

    # Unbound's statistics, from its control socket (modules/unbound.nix).
    unboundExporter = 9167;

    # core5's DNS and ICMP probes, on its loopback (modules/blackbox.nix).
    blackboxExporter = 9115;

    # Immich and its machine learning, on vault's loopback (hosts/vault/immich.nix).
    immich = 2283;
    immichMachineLearning = 3003;

    # Navidrome, on vault's loopback (hosts/vault/navidrome.nix).
    navidrome = 4533;

    # OpenCloud, on vault's loopback (hosts/vault/opencloud.nix): its proxy,
    # and each internal service at a number from opencloudInternal to
    # opencloudInternalLast, since their defaults take nodeExporter's and
    # blackboxExporter's. Its LDAP's number is fixed in OpenCloud.
    opencloud = 9200;
    opencloudInternal = 9700;
    opencloudInternalLast = 9799;
    opencloudLdap = 9236;

    # Drives' health logs (modules/smartctl.nix): on the collector's loopback,
    # and on each other driveHealthTarget's address.
    smartctlExporter = 9633;

    # Tang on core5 and lifeline, which vault's initrd asks to unlock its disk.
    tang = 7654;

    # WireGuard on gate's WAN. 443 rather than 51820, because restrictive
    # Wi-Fi blocks unusual UDP ports more often than HTTP/3's.
    wireguard = 443;
  };

  # The house's web UIs, at https://<name>.<domain> through each host's proxy;
  # <domain> is `services-domain` in sops, never here. `upstream` ("http"),
  # `grantable` (true) and `admin` (false) are optional, defaulted in the
  # readers, and modules/net-assertions.nix refuses an attribute it does not
  # know.
  services = {
    grafana = {
      host = "core5";
      # A name in `ports`: where the service listens, on loopback.
      port = "grafana";
      # Segments that reach it; what a peer reaches is `segments.vpn.grants`.
      segments = [ "trusted" ];
      # From those segments, the admin `devices` alone.
      admin = true;
      # What core5's probe asks for. It must answer without a login.
      probe = "/api/health";
      # The offboxPush entry backing up its state; null, as it is provisioned.
      backup = null;
    };
    photos = {
      host = "vault";
      port = "immich";
      segments = [ "trusted" ];
      probe = "/api/server/ping";
      # On the array, which btrbk snapshots and the offsite drives copy.
      backup = "array";
    };
    music = {
      host = "vault";
      port = "navidrome";
      segments = [ "trusted" ];
      probe = "/ping";
      backup = "array";
    };
    drive = {
      host = "vault";
      port = "opencloud";
      segments = [ "trusted" ];
      probe = "/status.php";
      backup = "array";
    };
    unifi = {
      host = "core5";
      port = "unifiUi";
      segments = [ "trusted" ];
      admin = true;
      # It administers the network, so no tunnel peer may hold it.
      grantable = false;
      # The controller serves TLS itself, with its own certificate.
      upstream = "https";
      probe = "/status";
      backup = "unifi-backup";
    };
    home-assistant = {
      host = "core5";
      port = "homeAssistant";
      segments = [ "trusted" ];
      probe = "/manifest.json";
      backup = "home-assistant-backup";
    };
    # One per resolver, so each UI depends on its own host alone.
    adguard-core4 = {
      host = "core4";
      port = "adguardWeb";
      segments = [ "trusted" ];
      admin = true;
      probe = "/login.html";
      # Configured from this repo; its state is statistics and the query log.
      backup = null;
    };
    adguard-lifeline = {
      host = "lifeline";
      port = "adguardWeb";
      segments = [ "trusted" ];
      admin = true;
      probe = "/login.html";
      backup = null;
    };
  };
}
