# Each drive's own health, read from its SMART or NVMe health log by
# smartctl_exporter: the critical-warning field, the SMART verdict, the spare
# and its threshold, media errors and wear, and a SATA drive's attributes,
# which the Drive rules read (modules/alert-rules.nix). A function of the
# devices to read, imported by each host in net.driveHealthTargets, which the
# collector scrapes (modules/metrics.nix).
#
# nixpkgs' module as it is: a dynamic user in the `disk` group, with
# CAP_SYS_RAWIO and CAP_SYS_ADMIN for smartctl's passthrough commands and
# DeviceAllow for disk and NVMe devices alone. Its udev rule grants NVMe
# controllers (/dev/nvme0) to the exporter only when the device is added, so
# after a switch, until the next boot, only a namespace (/dev/nvme0n1), which
# `disk` can already read, is readable. Name namespaces.
#
# A listed device that is absent is not read, and DriveUnread says so; the
# others are read as usual.
{ devices }:
{
  lib,
  hostname,
  net,
  ...
}:
let
  host = net.hosts.${hostname};
  collector = net.hosts.${net.metricsCollector};
  port = net.ports.smartctlExporter;
  # Loopback on the collector, which scrapes itself, as modules/blackbox.nix.
  # Elsewhere the host's own address, as modules/node-exporter.nix.
  local = hostname == net.metricsCollector;
in
{
  assertions = [
    {
      assertion = lib.elem hostname net.driveHealthTargets;
      message = ''
        ${hostname} imports modules/smartctl.nix but is not in
        net.driveHealthTargets, so the collector would not scrape it.
      '';
    }
    {
      # The exporter labels each device with its path, less /dev/ and
      # /dev/disk/by-id/. A by-id path holds the drive's serial number, which
      # would then be in every series. And no devices at all means a scan.
      assertion =
        devices != [ ] && lib.all (d: builtins.match "/dev/(nvme[0-9]+n[0-9]+|sd[a-z]+)" d != null) devices;
      message = ''
        modules/smartctl.nix on ${hostname} needs at least one device, each a
        kernel name such as /dev/nvme0n1 or /dev/sda, not a /dev/disk path.
      '';
    }
  ];

  services.prometheus.exporters.smartctl = {
    enable = true;
    listenAddress = if local then "127.0.0.1" else host.ip;
    inherit port devices;
  };

  # From the collector's address alone, as node_exporter's rule.
  networking.firewall.extraCommands = lib.mkIf (!local) ''
    iptables -A nixos-fw -i ${host.iface} -p tcp --dport ${toString port} -s ${collector.ip} -j nixos-fw-accept
  '';
}
