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
  # the `array` group, reads none. `top` is the volume's top level, where
  # btrbk reaches the subvolumes.
  shared = [
    "drive"
    "music"
    "phones"
  ];
  closed = [
    "photos"
    "backups"
    "snapshots"
    "top"
  ];
  mountpoint = name: "/srv/${name}";
  top = mountpoint "top";

  # Snapshotted nightly into `snapshots`. `backups` is restic's, whose packs
  # never change.
  snapshotted = [
    "photos"
    "drive"
    "music"
    "phones"
  ];
in
{
  environment.etc.crypttab.text = lib.concatMapStrings (
    m: "${m} /dev/disk/by-partlabel/${m} ${key} luks,nofail,headless=true\n"
  ) members;

  fileSystems = lib.genAttrs (map mountpoint (shared ++ closed)) (path: {
    device = "/dev/mapper/array-a";
    fsType = "btrfs";
    options = [
      (if path == top then "subvolid=5" else "subvol=${baseNameOf path}")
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

  # Root's own unit rather than services.btrbk, whose `btrbk` user reaches
  # btrfs through sudo, which is wheel's alone here.
  environment.etc."btrbk/array.conf".text = ''
    timestamp_format long
    snapshot_preserve_min latest
    snapshot_preserve 14d 8w
    volume ${top}
      snapshot_dir snapshots
    ${lib.concatMapStrings (s: "  subvolume ${s}\n") snapshotted}'';

  systemd.services.btrbk = {
    description = "Snapshots of the array's subvolumes";
    unitConfig.RequiresMountsFor = [ top ];
    path = [ pkgs.btrfs-progs ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.btrbk}/bin/btrbk -c /etc/btrbk/array.conf run";
      Nice = 10;
    };
  };
  systemd.timers.btrbk = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "02:30";
      Persistent = true;
    };
  };

  # The first Monday of each month, away from the night's jobs: autoScrub's
  # own day of slack would let it start at any hour.
  services.btrfs.autoScrub = {
    enable = true;
    fileSystems = [ top ];
    interval = "Mon *-*-01..07 09:00";
  };
  systemd.timers.btrfs-scrub-srv-top.timerConfig.AccuracySec = lib.mkForce "1min";
  systemd.services.btrfs-scrub-srv-top.unitConfig.RequiresMountsFor = [ top ];
}
