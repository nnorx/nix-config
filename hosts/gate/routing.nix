# gate routes, for every segment in lib/net.nix. `wan` faces the modem and is
# the house's only route out, so a bad ruleset here is an outage.
#
# `lan0` is the tagged trunk to the Flex switch, with `servers` untagged on it:
# the switch and the AP must reach the controller before they know any tag.
#
# `lan1` is untagged trusted, bridged with the tagged trusted VLAN so a machine
# cabled to gate shares a broadcast domain, and mDNS discovery, with Wi-Fi.
# Bridged frames bypass the forward chain. If `br_netfilter` is ever loaded
# (container runtimes load it), they traverse it, match nothing and are
# dropped, which breaks discovery invisibly in `nft list ruleset`.
#
# Kea requires carrier on every interface it serves, so a dead trunk takes
# DHCP down loudly rather than leaving it running deaf.
#
# Lists are derived from `segmentOn` and lib/net.nix where they can be, so a
# new segment cannot be half-configured here.
{
  config,
  lib,
  net,
  pkgs,
  ...
}:
let
  seg = net.segments;

  trunk = net.hosts.gate.trunkIface; # tagged trunk to the Flex switch; untagged = servers
  wired = net.hosts.gate.wiredIface; # untagged trusted, a dedicated run to one machine
  trustedBr = "br-trusted"; # tagged trusted + `wired`, so they share a domain
  wan = net.hosts.gate.wanIface; # bound here too, since a forward rule names it
  tunnel = net.hosts.gate.vpnIface; # WireGuard, set up in ./wireguard.nix
  exit = net.hosts.gate.exitIface; # the exit tunnel, ./exit.nix

  # 802.1q sub-interface for a tagged segment.
  tagged = name: "${trunk}.${toString seg.${name}.id}";

  # Everything but servers, which is untagged on the trunk. `vlans` is derived
  # from this, so no segment is addressed on an interface never created.
  taggedSegments = [
    "trusted"
    "iot"
    "work"
    "guest"
    "household"
  ];

  # Which segment each routed interface carries. Addresses, Kea subnets, nat
  # internals and firewall scopes are generated from this.
  segmentOn = {
    ${trustedBr} = "trusted";
    ${trunk} = "servers"; # untagged on the trunk
    ${tagged "iot"} = "iot";
    ${tagged "work"} = "work";
    ${tagged "guest"} = "guest";
    ${tagged "household"} = "household";

    # Listed so the tunnel inherits masquerade, the upstream deny and the DNS
    # redirect. No pool, so no DHCP; ./wireguard.nix sets its address.
    ${tunnel} = "vpn";
  };

  segmentIfaces = builtins.attrNames segmentOn;

  # DHCP only where a segment declares a pool. servers declares none, which
  # keeps Kea off the trunk parent `lan0`: see `servers` in lib/net.nix.
  dhcpOn = lib.filterAttrs (_: name: seg.${name} ? pool) segmentOn;
  dhcpIfaces = builtins.attrNames dhcpOn;

  # Private space out `wan`, which is the ISP device's management interface.
  # No segment but trusted should reach the box that terminates the house's
  # internet. The deny is derived by exclusion, so a new segment is denied by
  # default, and private space is never a legitimate destination out `wan`, so
  # it stays correct if the ISP device is ever bridged.
  upstreamPrivate = [
    "10.0.0.0/8"
    "172.16.0.0/12"
    "192.168.0.0/16"
    "169.254.0.0/16"
    "100.64.0.0/10" # CGNAT, which docs/router.md, "WAN", says how to check for
  ];
  managesUpstream = [ trustedBr ];
  deniedUpstream = lib.filter (i: !(builtins.elem i managesUpstream)) segmentIfaces;

  nftSet = xs: "{ ${lib.concatStringsSep ", " xs} }";
  quoted = map (x: "\"${x}\"");

  # The ways to the internet. A segment's denies hold on both, so moving it
  # into the exit tunnel keeps them.
  outward = nftSet (quoted [
    wan
    exit
  ]);

  # Handed out directly rather than proxied by gate, so AdGuard sees each
  # client: nat masquerades only out `wan`. Named by host, so the redirect
  # knows which segment each resolver sits on.
  fleetResolverHosts = net.resolvers;

  # Filtered before dereferencing: Nix forces an assertion and the code it
  # guards in no set order, and an "attribute 'ip' missing" throw would win.
  resolverIsUsable = h: net.hosts ? ${h} && net.hosts.${h} ? ip && net.hosts.${h} ? segment;
  usableResolvers = lib.filter resolverIsUsable fleetResolverHosts;

  fleetResolvers = map (h: net.hosts.${h}.ip) usableResolvers;

  # Derived, so the redirect's exclusion follows a resolver that moves.
  resolverSegments = map (h: net.hosts.${h}.segment) usableResolvers;

  # guest is internet-only, and the fleet's resolvers would need a forward rule
  # into servers.
  publicResolverSegments = [ "guest" ];
  usesFleetResolvers = name: !(builtins.elem name publicResolverSegments);

  resolversFor = name: if usesFleetResolvers name then fleetResolvers else net.publicResolvers;

  # Catch clients with a hardcoded resolver, which would otherwise be
  # unfiltered and absent from AdGuard's log. The redirect keeps the client's
  # source only across subnets: see `servers` in lib/net.nix.
  #
  # guest is excluded: it is not on the fleet's resolvers and has no path into
  # servers. servers is excluded: it is the hairpin case, and it carries the
  # resolvers' own Unbound recursion, which a redirect would loop back onto
  # them. gate's own Unbound is safe because its traffic hits `output`, not
  # `prerouting`. A new segment is redirected by default.
  #
  # Only whole segments can be excluded, so a host that recurses itself, which
  # the redirect would leave with SERVFAIL, needs a segment of its own.
  redirectOn = lib.filterAttrs (
    _: name: usesFleetResolvers name && !(builtins.elem name resolverSegments)
  ) segmentOn;
  redirectIfaces = builtins.attrNames redirectOn;

  # DoT and DoQ (853) are refused wherever 53 is redirected, so a device that
  # falls back to plaintext lands on the redirect. Derived from `redirectOn`
  # so the two cannot drift. `dotExempt` gives a segment its 853 back where
  # refusing it breaks something, such as a managed laptop on work set to
  # require DoT; port 53 stays redirected.
  dotExempt = [ ];
  refuseDotIfaces = builtins.attrNames (
    lib.filterAttrs (_: name: !(builtins.elem name dotExempt)) redirectOn
  );

  # A redirected segment needs port 53 into servers, or the redirect hands
  # every lookup to the default-drop chain. Derived from `redirectOn`, so a
  # new segment resolves the day it is added. trusted reaches servers
  # outright, and the tunnel's DNS is per peer, in ./wireguard.nix.
  resolveOnlyIfaces = lib.subtractLists [
    trustedBr
    tunnel
  ] redirectIfaces;

  # Spread across the resolvers so neither is a single point of failure for
  # clients DHCP cannot repoint. `numgen inc` picks per connection, so a retry
  # usually lands on the other one. That is the only failover: nftables cannot
  # health-check a target.
  resolverMap = lib.concatStringsSep ", " (lib.imap0 (i: ip: "${toString i} : ${ip}") fleetResolvers);

  # sshd's LAN addresses: the gateway of the segment each of gate's
  # `sshInterfaces` carries, so the bind follows what the interface carries
  # (see `sshInterfaces` in lib/net.nix). Filtered so an interface with no
  # segment is reported by the assertion below.
  sshIfaces = net.hosts.gate.sshInterfaces;
  sshAddresses = map (i: seg.${segmentOn.${i}}.gateway) (lib.filter (i: segmentOn ? ${i}) sshIfaces);

  # The fleet's hosts on servers, derived so a new Pi reaches the internet the
  # day it is added. UniFi's containers leave core5 from its address, behind
  # Docker's masquerade. `segment` has a default because gate has none.
  serversFleet = map (h: h.ip) (
    builtins.attrValues (
      lib.filterAttrs (_: h: h ? ip && (h.segment or null) == segmentOn.${trunk}) net.hosts
    )
  );

  # SSH and the admin UIs on servers, which trusted reaches only from the
  # admin machines' reservations. lib/net.nix says which those are.
  adminDevices = lib.filterAttrs (_: d: (d.admin or false) && d.segment == "trusted") net.devices;
  adminSources = map (d: d.ip) (builtins.attrValues adminDevices);
  adminPorts = nftSet (map toString ([ 22 ] ++ map (p: net.ports.${p}) net.adminPorts));

  # Each admin machine's MAC with its reservation, for the spoofing drop.
  # Loaded after each load of the ruleset rather than included in it: a
  # missing or malformed file then leaves the set empty, which drops the admin
  # machines alone, where a failed include would leave gate with no ruleset at
  # boot. nft's error would quote the MACs, so it is replaced.
  adminPairs = config.sops.templates."trusted-admin-pairs.nft";
  loadAdminPairs = pkgs.writeShellScript "trusted-admin-pairs" ''
    if ! ${pkgs.nftables}/bin/nft -f ${adminPairs.path} >/dev/null 2>&1; then
      echo "nft refused ${adminPairs.path}: check the admin devices' mac-* entries in secrets/gate.yaml" >&2
      exit 1
    fi
  '';

  json = pkgs.formats.json { };
  keaConf = config.sops.templates."kea-dhcp4.conf";

  # Each device's address, reserved for its MAC, which stays a placeholder
  # until activation.
  reservationsOn =
    name:
    lib.mapAttrsToList (device: d: {
      hw-address = config.sops.placeholder."mac-${device}";
      ip-address = d.ip;
    }) (lib.filterAttrs (_: d: d.segment == name) net.devices);
in
{
  # Kea's settings, from this file and ./metrics.nix. Not
  # `services.kea.dhcp4.settings`, which nixpkgs takes instead of a
  # `configFile`, never with one.
  imports = [
    ./kea-journal.nix
    {
      options.gate.kea.dhcp4 = lib.mkOption {
        inherit (json) type;
        description = "Kea's DHCPv4 settings, rendered with each reservation's MAC at activation.";
      };
    }
  ];

  # A segment with no interface here would be declared but never addressed or
  # served, and nothing else fails at evaluation. modules/firewall.nix guards
  # its own list the same way.
  assertions = [
    {
      assertion =
        lib.sort (a: b: a < b) (builtins.attrValues segmentOn)
        == lib.sort (a: b: a < b) (builtins.attrNames seg);
      message = ''
        hosts/gate/routing.nix carries segments ${
          lib.concatStringsSep ", " (lib.sort (a: b: a < b) (builtins.attrValues segmentOn))
        }, but lib/net.nix declares ${
          lib.concatStringsSep ", " (lib.sort (a: b: a < b) (builtins.attrNames seg))
        }. Every declared segment needs an interface here, or devices on it get
        no address and no route.
      '';
    }
  ]
  ++ map (h: {
    assertion = resolverIsUsable h;
    message = ''
      lib/net.nix names "${h}" in `resolvers`, but net.hosts has no such host
      with both an `ip` and a `segment`. Both are dereferenced unguarded in
      hosts/gate/routing.nix, to address the DNAT and to work out which segment
      to exclude from it, so without this the failure is an "attribute
      missing" trace naming neither the list nor the host. `gate` is the likely
      mistake: lib/net.nix gives it neither, deliberately.
    '';
  }) fleetResolverHosts
  ++ [
    {
      assertion = lib.all (i: segmentOn ? ${i}) sshIfaces;
      message = ''
        lib/net.nix names ${
          lib.concatStringsSep ", " (lib.filter (i: !(segmentOn ? ${i})) sshIfaces)
        } in gate's `sshInterfaces`, but hosts/gate/routing.nix carries no
        segment on it, so there is no address for sshd to bind. The firewall
        would open port 22 there with nothing listening, which reads as a
        firewall fault. Give the interface a segment, or take it out of that
        list. `wan` is the likely mistake.
      '';
    }
    {
      assertion = fleetResolvers != [ ];
      message = ''
        hosts/gate/routing.nix has no usable fleet resolver, so the DNS redirect
        would have nothing to point at. The nftables rule would render as
        `mod 0` over an empty map, whose error message says nothing about this
        list.
      '';
    }
    {
      assertion = lib.all (name: builtins.elem name (builtins.attrValues redirectOn)) dotExempt;
      message = ''
        hosts/gate/routing.nix exempts ${toString dotExempt} from the port-853
        refusal, but only redirected segments are refused in the first place:
        ${toString (builtins.attrValues redirectOn)}. An exemption naming
        anything else does nothing, so a misspelt one would leave the segment
        it meant still refused.
      '';
    }
    {
      assertion = serversFleet != [ ];
      message = ''
        hosts/gate/routing.nix finds no host in lib/net.nix with an `ip` on
        ${segmentOn.${trunk}}, so `servers-egress` would refuse every host there
        the internet, the Pis' nightly upgrades included. It would also render
        as `ip saddr { }`, an nftables syntax error that says nothing about
        why.
      '';
    }
    {
      assertion = redirectOn != { };
      message = ''
        hosts/gate/routing.nix would redirect port 53 on no interface at all, so
        the rule catching hardcoded resolvers would not exist. Every segment is
        either on public resolvers or holds a resolver itself. This fails here
        rather than at `iifname { }`, which is an nftables syntax error whose
        message says nothing about why the set is empty.
      '';
    }
  ];

  # ./exit.nix routes a segment by the interface carrying it.
  _module.args.segmentOn = segmentOn;

  # NixOS offers a filtered forward chain (`filterForward`) only on nftables.
  networking.nftables.enable = true;

  # sshd on the gateway address of each SSH interface, never the WAN one. The
  # firewall still scopes by interface; modules/ssh.nix has the sysctl that
  # makes binding these safe at boot, and ./wireguard.nix adds the tunnel's.
  services.openssh.listenAddresses = map (addr: { inherit addr; }) sshAddresses;

  # Masquerade and IPv4 forwarding through the nat module, the well-trodden
  # path, rather than hand-rolled NAT on the house router.
  networking.nat = {
    enable = true;
    externalInterface = net.hosts.gate.wanIface;
    internalInterfaces = segmentIfaces;
  };

  # The DNS redirect, appended to the nat module's table as its own base chain,
  # since `pre` is generated as one string. `dstnat + 10` lets an explicit port
  # forward win over it. The counter, in `nft list chain ip nixos-nat
  # dns-redirect`, says whether it has ever matched.
  #
  # `family` is declared because the nat module sets it only under
  # `mkIf networking.nat.enable`; without it, disabling nat fails evaluation
  # with an error naming neither this file nor the cause.
  networking.nftables.tables."nixos-nat" = {
    family = "ip";
    content = ''
      chain dns-redirect {
        type nat hook prerouting priority dstnat + 10;

        iifname ${nftSet (quoted redirectIfaces)} meta l4proto { tcp, udp } th dport 53 ip daddr != ${nftSet fleetResolvers} counter dnat to numgen inc mod ${toString (builtins.length fleetResolvers)} map { ${resolverMap} } comment "catch hardcoded resolvers"
      }
    '';
  };

  # iot's way out: docs/privacy.md, "Internet for iot", has the commands.
  # `iot-wan` counts every iot attempt to open a connection out, by `wan` or
  # the exit tunnel, and one from `iot-trial` is dropped and counted. The set is filled by hand, so no
  # device reaches this repo, and is runtime state: any reload of the ruleset
  # empties it and zeroes the counters.
  #
  # The chain returns rather than accepts, so nat's accept, or the exit
  # tunnel's, stays the one way out; flushing the chain undoes it, no deploy.
  # It drops rather than rejects, so firmware that retries on failure waits
  # out its own timeout. DNS is unaffected: redirected queries are accepted
  # before the jump, and queries to the Pis do not leave by `wan`.
  #
  # servers-egress lets only the fleet's hosts out. The switch, the AP
  # and the rest are dropped and counted, which does not touch managing them,
  # since the controller is on servers too. NTP is the exception, so their
  # clocks keep whatever time source the controller gives them. Firmware
  # upgrades become a deliberate step: docs/unifi.md. IPv4 only, as the house
  # has no global IPv6; the drop fails closed, so IPv6 for the Pis would need
  # an `ip6 saddr` return here.
  #
  # `family` is declared for the reason given at nixos-nat.
  networking.nftables.tables."nixos-fw" = {
    family = "inet";
    content = ''
      set iot-trial {
        type ipv4_addr
        comment "iot devices on trial without the internet, added by hand"
      }

      counter iot-wan {
        comment "iot attempts to open a connection to the internet"
      }

      counter iot-trial-dropped {
        comment "attempts out from iot-trial, dropped"
      }

      chain iot-egress {
        counter name "iot-wan"
        ip saddr @iot-trial counter name "iot-trial-dropped" drop comment "on trial without the internet"
      }

      set trusted-admin-pairs {
        type ether_addr . ipv4_addr
        comment "each admin machine's mac and reservation, loaded after the ruleset"
      }

      counter trusted-admin-spoofed {
        comment "trusted traffic from an admin machine's address but another mac, dropped"
      }

      counter trusted-admin-dropped {
        comment "trusted connections to ssh or an admin ui on servers, not from an admin machine, dropped"
      }

      counter servers-wan-dropped {
        comment "attempts out from servers, not by the fleet's hosts, dropped"
      }

      chain servers-egress {
        ip saddr ${nftSet serversFleet} return comment "the fleet's own hosts"
        udp dport 123 return comment "time, for the switch and the AP"
        counter name "servers-wan-dropped" drop comment "only the fleet's hosts reach the internet"
      }
    '';
  };

  networking = {
    vlans = builtins.listToAttrs (
      map (name: {
        name = tagged name;
        value = {
          id = seg.${name}.id;
          interface = trunk;
        };
      }) taggedSegments
    );

    bridges.${trustedBr}.interfaces = [
      (tagged "trusted")
      wired
    ];

    # Not the tunnel: the WireGuard module creates it and its address in one
    # unit, and a second address unit would race it.
    interfaces = lib.mapAttrs (_: name: {
      ipv4.addresses = [
        {
          address = seg.${name}.gateway;
          inherit (seg.${name}) prefixLength;
        }
      ];
    }) (builtins.removeAttrs segmentOn [ tunnel ]);

    firewall = {
      # Otherwise the forward chain accepts everything.
      filterForward = true;

      # Segment-to-segment accepts, with everything unnamed refused by the
      # default-drop chain, and segment-to-wan denies, which must come ahead of
      # nat's blanket `oifname wan accept`. `mkBefore` pins that order: nixpkgs
      # declares no priority between the two definitions.
      #
      # Redirected segments but trusted reach servers for DNS alone, so their
      # lookups are filtered; Govee's LAN API with core5 is in ./govee.nix.
      #
      # 853 is refused with `reject`, so a client falls back to 53 at once
      # rather than after a timeout. TCP gets a reset, since a bare `reject`
      # sends ICMP, which some stacks retry through.
      #
      # The egress jumps come after both, so they count only what would
      # otherwise reach nat's accept.
      #
      # An admin machine's address from any MAC but its own is dropped first,
      # for every destination: the admin accept below and the admin sites'
      # proxies trust the address, and a proxy sees only gate's MAC. The
      # bridge passes each frame's source MAC through, on both its ports.
      extraForwardRules = lib.mkBefore ''
        ${lib.optionalString (adminSources != [ ]) ''
          iifname "${trustedBr}" ip saddr ${nftSet adminSources} ether saddr . ip saddr != @trusted-admin-pairs counter name "trusted-admin-spoofed" drop comment "an admin machine's address from another mac"
        ''}
        iifname ${nftSet (quoted deniedUpstream)} oifname ${outward} ip daddr ${nftSet upstreamPrivate} drop comment "only trusted reaches upstream management"
        ${lib.optionalString (refuseDotIfaces != [ ]) ''
          iifname ${nftSet (quoted refuseDotIfaces)} oifname ${outward} tcp dport 853 counter reject with tcp reset comment "refuse DoT, so clients fall back to port 53"
          iifname ${nftSet (quoted refuseDotIfaces)} oifname ${outward} udp dport 853 counter reject comment "refuse DoQ, so clients fall back to port 53"
        ''}
        iifname "${tagged "iot"}" oifname ${outward} jump iot-egress comment "iot's way out, counted, and refused for iot-trial"
        iifname "${trunk}" oifname ${outward} jump servers-egress comment "servers' way out, for the fleet's hosts only"
        ${lib.optionalString (adminSources != [ ]) ''
          iifname "${trustedBr}" oifname "${trunk}" ip saddr ${nftSet adminSources} tcp dport ${adminPorts} accept comment "the admin machines reach ssh and the admin uis"
        ''}
        iifname "${trustedBr}" oifname "${trunk}" tcp dport ${adminPorts} counter name "trusted-admin-dropped" drop comment "the rest of trusted does not"
        iifname "${trustedBr}" oifname "${trunk}" accept comment "trusted reaches servers"
        ${lib.optionalString (resolveOnlyIfaces != [ ]) ''
          iifname ${nftSet (quoted resolveOnlyIfaces)} oifname "${trunk}" meta l4proto { tcp, udp } th dport 53 accept comment "resolve via the Pis, nothing else"
        ''}
      '';

      # DHCP requests arrive before the client has an address, so the port is
      # opened per segment interface, never on the WAN side.
      interfaces = lib.genAttrs dhcpIfaces (_: {
        allowedUDPPorts = [ 67 ];
      });
    };
  };

  # A router holds state for every device in the house, and a full table drops
  # connections with "nf_conntrack: table full", which reads as a network fault.
  boot.kernel.sysctl = {
    "net.netfilter.nf_conntrack_max" = 262144;

    # Answer ARP only for addresses on the interface asked, and source requests
    # from the target's subnet. Linux's default answers for any local address
    # on any port, which on a router lets a client renew a lease from the
    # wrong segment.
    "net.ipv4.conf.all.arp_ignore" = 1;
    "net.ipv4.conf.default.arp_ignore" = 1;
    "net.ipv4.conf.all.arp_announce" = 2;
    "net.ipv4.conf.default.arp_announce" = 2;
  };

  # After each interface's address unit, which is what makes it bindable:
  # Kea's stock ordering reaches only network-online.target, which implies no
  # particular interface is configured. The retries below are the safety net.
  systemd.services.kea-dhcp4-server.after = map (i: "network-addresses-${i}.service") dhcpIfaces;

  sops.secrets = lib.mapAttrs' (device: _: lib.nameValuePair "mac-${device}" { }) net.devices;

  # Rendered at activation, so no MAC reaches the store. `kea` is the static
  # user nixpkgs declares, which the unit runs as despite DynamicUser.
  sops.templates."kea-dhcp4.conf" = {
    owner = "kea";
    restartUnits = [ "kea-dhcp4-server.service" ];
    file = json.generate "kea-dhcp4.conf" { Dhcp4 = config.gate.kea.dhcp4; };
  };

  # Rendered at activation, as Kea's config is. Each load of the ruleset
  # empties the set and then fills it, and a changed MAC reloads the ruleset.
  # A failed fill is ignored, since a failed ExecStartPost would run ExecStop,
  # which deletes the ruleset.
  sops.templates."trusted-admin-pairs.nft" = lib.mkIf (adminSources != [ ]) {
    reloadUnits = [ "nftables.service" ];
    content = ''
      flush set inet nixos-fw trusted-admin-pairs
      add element inet nixos-fw trusted-admin-pairs { ${
        lib.concatStringsSep ", " (
          lib.mapAttrsToList (device: d: "${config.sops.placeholder."mac-${device}"} . ${d.ip}") adminDevices
        )
      } }
    '';
  };
  systemd.services.nftables.serviceConfig = lib.mkIf (adminSources != [ ]) {
    ExecStartPost = lib.mkAfter [ "-${loadAdminPairs}" ];
    ExecReload = lib.mkAfter [ "-${loadAdminPairs}" ];
  };

  # nixpkgs restarts Kea when its config's path changes, and the rendered
  # path never does. The template, placeholders and all, changes with the
  # settings, so a deploy still restarts Kea and preflight's brief says so.
  systemd.services.kea-dhcp4-server.restartTriggers = [ keaConf.file ];

  services.kea.dhcp4 = {
    enable = true;
    configFile = keaConf.path;
  };

  gate.kea.dhcp4 = {
    interfaces-config = {
      interfaces = dhcpIfaces;

      # Kea otherwise starts with no socket while an interface is still down,
      # stays up deaf, and the house loses DHCP an hour later at renewal.
      # Retrying and requiring every interface turns that into a failing
      # unit; the cost is a restart loop while a port has no carrier.
      service-sockets-max-retries = 5;
      service-sockets-retry-wait-time = 5000;
      service-sockets-require-all = true;
    };

    # Persisted, so a reboot does not renumber every client, which on a
    # router looks like a fault.
    lease-database = {
      type = "memfile";
      persist = true;
      name = "/var/lib/kea/dhcp4.leases";
    };

    valid-lifetime = 3600;
    renew-timer = 900;
    rebind-timer = 1800;

    # Each subnet pinned to its interface, so a request on the iot VLAN
    # cannot be answered from the trusted pool.
    subnet4 = lib.mapAttrsToList (
      iface: name:
      let
        s = seg.${name};
      in
      {
        inherit (s) id subnet;
        interface = iface;
        pools = [ { pool = "${s.pool.first} - ${s.pool.last}"; } ];
        reservations = reservationsOn name;
        option-data = [
          {
            name = "routers";
            data = s.gateway;
          }
          {
            name = "domain-name-servers";
            data = lib.concatStringsSep ", " (resolversFor name);
          }
        ];
      }
    ) dhcpOn;
  };
}
