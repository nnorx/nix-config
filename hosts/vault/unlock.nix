# The system disk unlocks in the initrd through Tang on core5 or lifeline,
# from a clevis binding in the LUKS header made on the host after install, or
# by the passphrase at the console, whichever comes first. Shared with
# tests/vault-unlock.nix, whose VM names its NIC by MAC instead.
{ hostname, net, ... }:
let
  host = net.hosts.${hostname};
in
{
  # The one wired port takes its role name by driver, not PCI path: it is the
  # only igb device, and a graphics card fitted or pulled renumbers the buses.
  # The initrd gets this file too.
  systemd.network.links."10-${host.iface}" = {
    matchConfig.Driver = "igb";
    linkConfig.Name = host.iface;
  };

  boot.initrd = {
    systemd.enable = true;
    availableKernelModules = [ "igb" ];
    systemd.network = {
      enable = true;
      networks."10-${host.iface}" = {
        matchConfig.Name = host.iface;
        address = [ "${host.ip}/${toString net.segments.${host.segment}.prefixLength}" ];
      };
    };
    # Answers the passphrase request from the binding, retrying until a Tang
    # server answers, while the console prompt stays open. With no binding it
    # does nothing, and the prompt is the way in.
    clevisLuksAskpass = {
      enable = true;
      useTang = true;
    };
  };
}
