# The system SSD alone: a 1G ESP, then LUKS2 over btrfs, as forge's disk.
# The data drives are not declared here, because disko formats every disk it
# declares at install; the array is made on the host by hand.
#
# `device` is read only when disko formats. After that, boot and mounts go
# through partition labels. A by-path name, never by-id, which embeds the
# drive's serial.
{
  disko.devices.disk.system = {
    type = "disk";
    device = "/dev/disk/by-path/pci-0000:06:00.0-ata-1";
    content = {
      type = "gpt";
      partitions = {
        ESP = {
          size = "1G";
          type = "EF00";
          content = {
            type = "filesystem";
            format = "vfat";
            mountpoint = "/boot";
            mountOptions = [ "umask=0077" ];
          };
        };
        luks = {
          size = "100%";
          content = {
            type = "luks";
            name = "cryptroot";
            # Copied here by nixos-anywhere's --disk-encryption-keys, read once
            # at format. It must not end in a newline (docs/laptop.md, step 7).
            passwordFile = "/tmp/secret.key";
            settings.allowDiscards = true;
            content = {
              type = "btrfs";
              extraArgs = [ "-f" ];
              subvolumes =
                let
                  mountOptions = [
                    "compress=zstd"
                    "noatime"
                  ];
                in
                {
                  "/root" = {
                    mountpoint = "/";
                    inherit mountOptions;
                  };
                  "/nix" = {
                    mountpoint = "/nix";
                    inherit mountOptions;
                  };
                  "/log" = {
                    mountpoint = "/var/log";
                    inherit mountOptions;
                  };
                  # Immich's thumbnails and transcodes, which it regenerates,
                  # kept on flash and out of the array's backups.
                  "/derived" = {
                    mountpoint = "/var/lib/immich-derived";
                    inherit mountOptions;
                  };
                };
            };
          };
        };
      };
    };
  };
}
