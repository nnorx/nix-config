# Tang, which unlocks a disk at boot without a passphrase while its host is
# inside the house: gate's, from its servers address, and vault's. It answers
# those addresses alone, both in the socket's IP filter and in the firewall.
# tangd makes its keys in /var/lib/tang on its first request, so they never
# pass through the store.
{
  hostname,
  lib,
  net,
  ...
}:
let
  host = net.hosts.${hostname};
  port = toString net.ports.tang;
  clients = [
    net.segments.servers.gateway
    net.hosts.vault.ip
  ];
in
{
  services.tang = {
    enable = true;
    listenStream = [ "${host.ip}:${port}" ];
    ipAddressAllow = map (ip: "${ip}/32") clients;
  };

  # The address may not be up yet when sockets.target binds.
  systemd.sockets.tangd.socketConfig.FreeBind = true;

  networking.firewall.extraCommands = lib.concatMapStrings (ip: ''
    iptables -A nixos-fw -i ${host.iface} -p tcp --dport ${port} -s ${ip} -j nixos-fw-accept
  '') clients;
}
