# gate's DHCP, end to end in VMs: Kea's own test passes on the config sops
# renders, every device in lib/net.nix has a reservation, a device on each
# segment that has any takes its reserved address by its MAC, and a client
# that is not one takes a pool address.
#
# `nix build .#checks.x86_64-linux.gate-dhcp`. It needs KVM, which forge's
# daemon has; CI's vm-tests job runs it on pull requests.
#
# The topology is ./lib/gate-topology.nix's, whose sops stand-in renders Kea's
# config with test MACs. gate takes its WAN lease from the internet, as in
# ./gate-metrics.nix.
{ net }:
let
  topology = import ./lib/gate-topology.nix { inherit net; };
  inherit (topology) isp;
  seg = net.segments;

  # The first device by name on each segment that holds one.
  reserved = map builtins.head (
    builtins.attrValues (
      builtins.groupBy (n: net.devices.${n}.segment) (builtins.attrNames net.devices)
    )
  );
  segmentOf = n: net.devices.${n}.segment;
  node = n: "${segmentOf n}device";

  # The stranger asks on the first of those segments.
  strangerSegment = segmentOf (builtins.head reserved);
  pool = seg.${strangerSegment}.pool;
in
{
  name = "gate-dhcp";

  node.specialArgs = { inherit net; };

  nodes = {
    gate = topology.router { dhcp = true; };

    internet = {
      imports = [ topology.internet ];
      services.dnsmasq = {
        enable = true;
        resolveLocalQueries = false;
        settings = {
          port = 0;
          interface = "wan";
          dhcp-range = "${isp.leases.first},${isp.leases.last},255.255.255.0,10m";
          dhcp-option = [ "option:router,${isp.upstream}" ];
        };
      };
    };

    stranger = topology.onSegment strangerSegment null;
  }
  # Each device's VLAN is created with its test MAC, so dhcpcd, whenever it
  # asks, asks with that MAC.
  // builtins.listToAttrs (
    map (n: {
      name = node n;
      value =
        { lib, ... }:
        {
          imports = [ (topology.onSegment (segmentOf n) null) ];
          # NixOS's own script, plus the address.
          systemd.services."${segmentOf n}-netdev".script = lib.mkForce ''
            ip link show dev ${segmentOf n} >/dev/null 2>&1 && ip link delete dev ${segmentOf n}
            ip link add link trunk name ${segmentOf n} address ${topology.testMac.${n}} \
              type vlan id ${toString seg.${segmentOf n}.id}
            ip link set dev ${segmentOf n} up || true
          '';
        };
    }) reserved
  );

  testScript = ''
    import ipaddress
    import json

    start_all()
    gate.wait_for_unit("kea-dhcp4-server.service")

    def address(machine, iface):
        out = machine.wait_until_succeeds(
            f"ip -4 -o addr show dev {iface} scope global | grep inet", timeout=120
        )
        return ipaddress.ip_address(out.split()[3].split("/")[0])

    with subtest("Kea's own test passes on the rendered config"):
        gate.succeed("kea-dhcp4 -t /etc/kea/dhcp4-server.conf")

    with subtest("every device in lib/net.nix is reserved"):
        conf = json.loads(gate.succeed("cat /etc/kea/dhcp4-server.conf"))
        got = sorted(r["ip-address"] for s in conf["Dhcp4"]["subnet4"] for r in s["reservations"])
        want = sorted(${builtins.toJSON (map (d: d.ip) (builtins.attrValues net.devices))})
        assert got == want, f"{got} != {want}"

    ${builtins.concatStringsSep "" (
      map (n: ''
        with subtest("${n} takes its reserved address on ${segmentOf n}"):
            ${node n}.succeed("ip link show ${segmentOf n} | grep -q ${topology.testMac.${n}}")
            got = address(${node n}, "${segmentOf n}")
            assert str(got) == "${net.devices.${n}.ip}", got

      '') reserved
    )}
    with subtest("a client that is no device takes a pool address"):
        got = address(stranger, "${strangerSegment}")
        first = ipaddress.ip_address("${pool.first}")
        last = ipaddress.ip_address("${pool.last}")
        assert first <= got <= last, got
  '';
}
