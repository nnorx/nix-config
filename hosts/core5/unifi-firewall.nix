# The switch and AP need three UniFi ports: inform for device state, STUN to
# stay reachable, and discovery for adoption. The UI is on loopback, behind
# the proxy. The MongoDB port is deliberately absent, since it is published
# to nothing and lives in the containers' namespace.
#
# They are admitted by source, from `servers` alone: the switch and the AP
# live there, and a reset device comes back on a pool inside it
# (docs/unifi.md). Rootless Podman's pasta holds them as host sockets
# (modules/unifi.nix), so their traffic passes INPUT with the device's own
# source, and discovery's broadcast matches by its sender.
# tests/unifi-podman.nix imports this file, so it tests these rules.
{
  hostname,
  lib,
  net,
  ...
}:
{
  networking.firewall.extraCommands =
    lib.concatMapStrings
      (port: ''
        iptables -A nixos-fw -i ${net.hosts.${hostname}.iface} -p ${port} -s ${net.segments.servers.subnet} -j nixos-fw-accept
      '')
      [
        "tcp --dport ${toString net.ports.unifiInform}"
        "udp --dport ${toString net.ports.unifiStun}"
        "udp --dport ${toString net.ports.unifiDiscovery}"
      ];
}
