# gate's admin ports from trusted, end to end in VMs: an admin machine, at its
# reservation, reaches SSH and every admin UI on servers; any other trusted
# device reaches Home Assistant, the UniFi devices' port and DNS there, while
# SSH and the admin UIs are dropped and counted.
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
  inherit (topology) filteredName;
  seg = net.segments;
  resolver = net.hosts.${builtins.head net.resolvers}.ip;
  server = net.hosts.core5.ip;

  admin = builtins.head (
    builtins.filter (d: net.devices.${d}.admin or false) (builtins.attrNames net.devices)
  );

  adminPorts = [ 22 ] ++ map (p: net.ports.${p}) net.adminPorts;
  openPorts = map (p: net.ports.${p}) [
    "homeAssistant"
    "unifiInform"
  ];

  onTrusted =
    address:
    { pkgs, ... }:
    {
      imports = [ (topology.onSegment "trusted" address) ];
      environment.systemPackages = [
        pkgs.dnsutils
        (topology.probe pkgs)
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

    admin = onTrusted net.devices.${admin}.ip;
    plain = onTrusted seg.trusted.pool.first;
  };

  testScript = ''
    import json

    start_all()

    gate.wait_for_unit("nftables.service")
    for port in ${builtins.toJSON (adminPorts ++ openPorts)}:
        server.wait_for_open_port(port)
    fleet.wait_for_unit("dnsmasq.service")
    for h in (admin, plain):
        h.wait_for_unit("network.target")
        h.wait_until_succeeds("ping -c1 -W1 ${server}", timeout=60)

    def dropped():
        out = json.loads(gate.succeed("nft -j list counter inet nixos-fw trusted-admin-dropped"))
        return next(o["counter"]["packets"] for o in out["nftables"] if "counter" in o)

    def reaches(host, port):
        return host.succeed(f"probe ${server} {port}").strip()

    def resolves(host):
        answer = host.succeed("dig +short +tries=1 +time=3 @${resolver} ${filteredName}").strip()
        assert answer == "0.0.0.0", f"the resolver answered {answer!r}"

    print(gate.succeed("nft list chain inet nixos-fw forward-allow"))

    with subtest("the admin machine reaches ssh and every admin ui, uncounted"):
        before = dropped()
        for port in ${builtins.toJSON adminPorts}:
            assert reaches(admin, port) == "open", f"the admin machine did not reach {port}"
        assert dropped() == before, "the admin machine's connections were counted as dropped"

    with subtest("another trusted device keeps Home Assistant, the UniFi devices' port and DNS"):
        for port in ${builtins.toJSON openPorts}:
            assert reaches(plain, port) == "open", f"trusted did not reach {port}"
        resolves(plain)

    with subtest("another trusted device is dropped at ssh and every admin ui, and counted"):
        for port in ${builtins.toJSON adminPorts}:
            before = dropped()
            assert reaches(plain, port) == "timeout", f"trusted reached {port}"
            assert dropped() > before, f"the drop at {port} was not counted"

    with subtest("the admin machine keeps the rest"):
        for port in ${builtins.toJSON openPorts}:
            assert reaches(admin, port) == "open"
        resolves(admin)
  '';
}
