# The data drives: one GPT partition each, LUKS2, then one btrfs raid1
# across both, made by hand (docs/vault.md). They unlock once the root is
# mounted, from a key file on it, so whatever unlocked the root unlocks them.
#
# Every entry is nofail: with a drive missing, vault boots with the array
# unmounted, and mounting it degraded is Nick's decision, not the boot's. An
# empty mountpoint is root's 0755, so no login writes onto the SSD beneath
# it; a service that uses the array carries `RequiresMountsFor` on its paths.
{
  lib,
  pkgs,
  hostname,
  ...
}:
let
  members = [
    "array-a"
    "array-b"
  ];
  key = "/var/lib/nas-keys/array.key";

  # Each subvolume's root, set once mounted: `shared` ones are for vault's
  # user over SFTP, the rest root's until a service takes one. `diag`, outside
  # the `array` group, reads none.
  shared = [
    "drive"
    "music"
    "phones"
  ];
  closed = [
    "photos"
    "backups"
    "snapshots"
  ];
  mountpoint = name: "/srv/${name}";
in
{
  environment.etc.crypttab.text = lib.concatMapStrings (
    m: "${m} /dev/disk/by-partlabel/${m} ${key} luks,nofail,headless=true\n"
  ) members;

  fileSystems = lib.genAttrs (map mountpoint (shared ++ closed)) (path: {
    device = "/dev/mapper/array-a";
    fsType = "btrfs";
    options = [
      "subvol=${baseNameOf path}"
      "compress=zstd"
      "noatime"
      "nofail"
    ]
    ++ map (m: "device=/dev/mapper/${m}") members;
  });

  systemd.tmpfiles.rules = [ "d /var/lib/nas-keys 0700 root root" ];

  # For making the array and replacing a drive.
  environment.systemPackages = [
    pkgs.cryptsetup
    pkgs.btrfs-progs
  ];

  users.groups.array = { };
  users.users.${hostname}.extraGroups = [ "array" ];

  # setgid, so what one login writes stays the group's. Started by the
  # mounts, not the boot: a drive missing leaves nothing waiting on it.
  systemd.services.array-modes = {
    description = "Owners and modes of the array's subvolumes";
    wantedBy = map (name: "srv-${name}.mount") (shared ++ closed);
    unitConfig.RequiresMountsFor = map mountpoint (shared ++ closed);
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      chown root:array ${toString (map mountpoint shared)}
      chmod 2770 ${toString (map mountpoint shared)}
      chown root:root ${toString (map mountpoint closed)}
      chmod 0700 ${toString (map mountpoint closed)}
    '';
  };
}
