# A fleet resolver: AdGuard Home in front of the host's own Unbound, and its
# UI behind the host's own proxy.
#
# hosts/common imports this on every host lib/net.nix lists in `resolvers`, so
# the list DHCP hands out, gate redirects stray DNS to and core5 scrapes and
# probes is also what runs the services. A host cannot be handed out as a
# resolver without running one, and the resolvers cannot drift apart, since
# they share this one body. What is a resolver's own, its header comment
# above all, stays in hosts/<name>.
{
  hostname,
  net,
  ...
}:
let
  host = net.hosts.${hostname};
in
{
  imports = [
    (import ../../modules/adguardhome.nix { adminUser = hostname; })
    (import ../../modules/unbound.nix { })
    ../../modules/proxy.nix
  ];

  # Resolve through own AGH instance
  networking.nameservers = [ "127.0.0.1" ];

  # DNS, on the LAN interface only. Unbound and AdGuard's UI bind loopback
  # alone, and the proxy opens its own 443.
  networking.firewall.interfaces.${host.iface} = {
    allowedTCPPorts = [ 53 ];
    allowedUDPPorts = [ 53 ];
  };
}
