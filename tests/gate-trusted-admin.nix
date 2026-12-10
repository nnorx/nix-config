# gate's admin ports from trusted, end to end in VMs: an admin machine, at its
# reservation and with its MAC, reaches SSH and every admin UI on servers, on
# either port of the trusted bridge; any other trusted device reaches Home
# Assistant, the UniFi devices' port and DNS there, while SSH and the admin
# UIs are dropped and counted. One that takes an admin machine's address is
# dropped everywhere, and counted apart.
#
# `nix build .#checks.x86_64-linux.gate-trusted-admin`. It needs KVM, which
# forge's daemon has; CI's vm-tests job runs it on pull requests.
#
# The topology is ./lib/gate-topology.nix's, with one host on servers
# listening on every port the rules name. gate filters by port, so which
# server holds each service does not matter here.
{ net }:
let
  topology = import ./lib/gate-topology.nix { inherit net; };
  inherit (topology) filteredName testMac;
  seg = net.segments;
  resolver = net.hosts.${builtins.head net.resolvers}.ip;
  server = net.hosts.core5.ip;

  # Two, one behind the AP and one on gate's wired port.
  admins = builtins.filter (d: net.devices.${d}.admin or false) (builtins.attrNames net.devices);
  tagged = builtins.elemAt admins 0;
  wired = builtins.elemAt admins 1;
  addressOf = d: net.devices.${d}.ip;

  adminPorts = [ 22 ] ++ map (p: net.ports.${p}) net.adminPorts;
  openPorts = map (p: net.ports.${p}) [
    "homeAssistant"
    "unifiInform"
  ];

  client =
    { pkgs, ... }:
    {
      environment.systemPackages = [
        pkgs.dnsutils
        (topology.probe pkgs)
      ];
    };

  onTrusted = address: {
    imports = [
      (topology.onSegment "trusted" address)
      client
    ];
  };
in
{
  name = "gate-trusted-admin";

  node.specialArgs = { inherit net; };

  nodes = {
    gate = topology.router { };
    fleet = topology.fleet;

    server =
      { lib, pkgs, ... }:
      {
        imports = [ (topology.onServers [ server ]) ];
        systemd.services = lib.listToAttrs (
          map (port: {
            name = "listen-${toString port}";
            value = {
              wantedBy = [ "multi-user.target" ];
              script = "${pkgs.socat}/bin/socat TCP-LISTEN:${toString port},fork,reuseaddr EXEC:${pkgs.coreutils}/bin/true";
            };
          }) (adminPorts ++ openPorts)
        );
      };

    admin = {
      imports = [ (onTrusted (addressOf tagged)) ];
      networking.interfaces.trusted.macAddress = testMac.${tagged};
    };

    wiredAdmin = {
      imports = [ client ];
      virtualisation.interfaces.wired.vlan = topology.wire.wired;
      networking = {
        useDHCP = false;
        interfaces.wired = {
          macAddress = testMac.${wired};
          ipv4.addresses = [
            {
              address = addressOf wired;
              inherit (seg.trusted) prefixLength;
            }
          ];
        };
        defaultGateway = {
          address = seg.trusted.gateway;
          interface = "wired";
        };
      };
    };

    plain = onTrusted seg.trusted.pool.first;
  };

  testScript = ''
    import json

    start_all()

    admins = (admin, wiredAdmin)

    gate.wait_for_unit("nftables.service")
    for port in ${builtins.toJSON (adminPorts ++ openPorts)}:
        server.wait_for_open_port(port)
    fleet.wait_for_unit("dnsmasq.service")
    for h in (*admins, plain):
        h.wait_for_unit("network.target")
        h.wait_until_succeeds("ping -c1 -W1 ${server}", timeout=60)

    def counter(name):
        out = json.loads(gate.succeed(f"nft -j list counter inet nixos-fw {name}"))
        return next(o["counter"]["packets"] for o in out["nftables"] if "counter" in o)

    def reaches(host, port):
        return host.succeed(f"probe ${server} {port}").strip()

    def resolves(host):
        answer = host.succeed("dig +short +tries=1 +time=3 @${resolver} ${filteredName}").strip()
        assert answer == "0.0.0.0", f"the resolver answered {answer!r}"

    print(gate.succeed("nft list chain inet nixos-fw forward-allow"))

    def holds_pairs():
        pairs = gate.succeed("nft list set inet nixos-fw trusted-admin-pairs")
        for mac, ip in ${
          builtins.toJSON (
            map (d: [
              testMac.${d}
              (addressOf d)
            ]) admins
          )
        }:
            assert f"{mac} . {ip}" in pairs, f"{mac} . {ip} is not in the set:\n{pairs}"

    with subtest("gate holds each admin machine's mac with its address, after a reload too"):
        holds_pairs()
        gate.succeed("systemctl reload nftables")
        holds_pairs()

    with subtest("each admin machine reaches ssh and every admin ui, uncounted"):
        before = counter("trusted-admin-dropped"), counter("trusted-admin-spoofed")
        for h in admins:
            for port in ${builtins.toJSON adminPorts}:
                assert reaches(h, port) == "open", f"{h.name} did not reach {port}"
        after = counter("trusted-admin-dropped"), counter("trusted-admin-spoofed")
        assert after == before, f"the admin machines' connections were counted: {before} to {after}"

    with subtest("another trusted device keeps Home Assistant, the UniFi devices' port and DNS"):
        for port in ${builtins.toJSON openPorts}:
            assert reaches(plain, port) == "open", f"trusted did not reach {port}"
        resolves(plain)

    with subtest("another trusted device is dropped at ssh and every admin ui, and counted"):
        for port in ${builtins.toJSON adminPorts}:
            before = counter("trusted-admin-dropped")
            assert reaches(plain, port) == "timeout", f"trusted reached {port}"
            assert counter("trusted-admin-dropped") > before, f"the drop at {port} was not counted"

    with subtest("each admin machine keeps the rest, uncounted"):
        before = counter("trusted-admin-spoofed")
        for h in admins:
            for port in ${builtins.toJSON openPorts}:
                assert reaches(h, port) == "open", f"{h.name} did not reach {port}"
            resolves(h)
        assert counter("trusted-admin-spoofed") == before, "the admin machines' traffic was counted as spoofed"

    # Last, since the device's ARP points gate at it for the address.
    with subtest("a trusted device at an admin machine's address, with its own mac, is dropped and counted"):
        plain.succeed(
            "ip addr flush dev trusted",
            "ip addr add ${addressOf tagged}/${toString seg.trusted.prefixLength} dev trusted",
            "ip route add default via ${seg.trusted.gateway} dev trusted",
        )
        for port in (22, ${toString (builtins.head openPorts)}):
            before = counter("trusted-admin-spoofed")
            assert reaches(plain, port) == "timeout", f"the device at the admin address reached {port}"
            assert counter("trusted-admin-spoofed") > before, f"the drop at {port} was not counted"
  '';
}
