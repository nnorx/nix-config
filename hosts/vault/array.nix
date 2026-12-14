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
  # user over SFTP, `taken` ones set by the service that owns them, the rest
  # root's. `diag`, outside the `array` group, reads none. `top` is the
  # volume's top level, where btrbk reaches the subvolumes.
  shared = [
    "music"
    "phones"
  ];
  # Immich (immich.nix) and OpenCloud (opencloud.nix).
  taken = [
    "photos"
    "drive"
  ];
  closed = [
    "backups"
    "snapshots"
    "top"
  ];
  mountpoint = name: "/srv/${name}";
  inherit (import ./snapshots.nix) top snapshotted;

  # The array's state for node_exporter's textfile collector: mounted or not,
  # each member in the filesystem or not, its error counters, and how the
  # last scrub ended. A drive that drops off its bus takes no root with it,
  # and smartctl_exporter goes on serving its last reading, so this is what
  # sees it go. Unmounted, it reads the open members' superblocks and the
  # scrub's status file on the root, never /srv.
  textfileDir = "/run/fleet-metrics";
  state = pkgs.writeShellApplication {
    name = "fleet-btrfs";
    runtimeInputs = with pkgs; [
      btrfs-progs
      util-linux
      gnused
      gawk
      coreutils
      findutils
    ];
    text = ''
      mounted=0
      if mountpoint -q ${top}; then mounted=1; fi
      # By the label docs/vault.md gives it, which finds it mounted or not.
      show=$(btrfs filesystem show array 2>/dev/null) || show=""
      uuid=$(sed -n 's/.*uuid: \([0-9a-f-]*\)$/\1/p' <<<"$show")
      status=/var/lib/btrfs/scrub.status.$uuid

      tmp=$(mktemp -p ${textfileDir})
      {
        echo '# HELP fleet_array_mounted Whether the array is mounted at ${top}.'
        echo '# TYPE fleet_array_mounted gauge'
        echo "fleet_array_mounted $mounted"
        # Every member, so one gone reads 0 rather than missing. One opened
        # but not yet replaced into the filesystem is not present either.
        echo '# HELP fleet_array_device_present Whether a crypttab member is open and in the filesystem.'
        echo '# TYPE fleet_array_device_present gauge'
        for m in ${toString members}; do
          present=0
          if grep -q " path /dev/mapper/$m$" <<<"$show"; then present=1; fi
          echo "fleet_array_device_present{device=\"$m\"} $present"
        done
        if [ "$mounted" = 1 ]; then
          echo '# HELP fleet_array_device_errors Error counters of each member, by kind, from btrfs device stats.'
          echo '# TYPE fleet_array_device_errors gauge'
          { btrfs device stats ${top} || true; } |
            sed -En 's#^\[/dev/mapper/(${lib.concatStringsSep "|" members})\]\.([a-z_]+)_errs +([0-9]+)$#fleet_array_device_errors{device="\1",kind="\2"} \3#p'
          # Read from btrbk's names, as offsite.nix does; none reads 0.
          echo '# HELP fleet_array_snapshot_last_timestamp_seconds When btrbk last snapshotted each subvolume.'
          echo '# TYPE fleet_array_snapshot_last_timestamp_seconds gauge'
          for s in ${toString snapshotted}; do
            snap=$(find ${top}/snapshots -mindepth 1 -maxdepth 1 -name "$s.*" 2>/dev/null | sort | tail -n 1 || true)
            stamp=''${snap##*.}
            taken=$(date -d "''${stamp:0:8} ''${stamp:9:2}:''${stamp:11:2}" +%s 2>/dev/null || echo 0)
            echo "fleet_array_snapshot_last_timestamp_seconds{subvolume=\"$s\"} $taken"
          done
        fi
        # A line per device scrubbed. The scrub has ended once each has
        # finished, and completed unless one was canceled, as an I/O error
        # cancels it.
        if [ -n "$uuid" ] && [ -r "$status" ]; then
          awk -F'|' '
            NR > 1 {
              for (i = 2; i <= NF; i++) { split($i, kv, ":"); f[kv[1]] = kv[2] }
              n++; ended += f["finished"]; canceled += f["canceled"]
              if (f["t_start"] + f["duration"] > end) end = f["t_start"] + f["duration"]
            }
            END {
              if (!n || ended < n) exit
              print "# HELP fleet_array_scrub_last_end_timestamp_seconds When the last scrub ended, and how."
              print "# TYPE fleet_array_scrub_last_end_timestamp_seconds gauge"
              printf "fleet_array_scrub_last_end_timestamp_seconds{result=\"%s\"} %d\n", canceled ? "canceled" : "completed", end
            }' "$status"
        fi
      } >"$tmp"
      chmod 0644 "$tmp"
      mv "$tmp" ${textfileDir}/array.prom
    '';
  };
in
{
  environment.etc.crypttab.text = lib.concatMapStrings (
    m: "${m} /dev/disk/by-partlabel/${m} ${key} luks,nofail,headless=true\n"
  ) members;

  fileSystems = lib.genAttrs (map mountpoint (shared ++ taken ++ closed)) (path: {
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
  # Drop-ins on the template's instance, which a whole unit would replace.
  systemd.timers."btrfs-scrub@srv-top" = {
    overrideStrategy = "asDropin";
    timerConfig.AccuracySec = lib.mkForce "1min";
  };
  systemd.services."btrfs-scrub@srv-top" = {
    overrideStrategy = "asDropin";
    unitConfig.RequiresMountsFor = [ top ];
  };

  # Root's, for btrfs's ioctls and the members' superblocks, and so it writes
  # into node_exporter's directory without owning it. Made here too, since
  # this may run before the units that make it.
  systemd.tmpfiles.settings.fleet-metrics.${textfileDir}.d.mode = "0755";
  systemd.services.fleet-btrfs = {
    description = "Write the array's state for node_exporter";
    serviceConfig = import ../../lib/hardening.nix // {
      Type = "oneshot";
      ExecStart = lib.getExe state;
      ReadWritePaths = [ textfileDir ];
    };
  };
  # After boot, by when a missing drive's mount has been given up on.
  systemd.timers.fleet-btrfs = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "5min";
    };
  };
}
