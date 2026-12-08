# The offsite drives (docs/vault.md, "Offsite drives"): two USB drives,
# rotated, one always offsite. Plugging one in backs up the night's
# snapshots of the array to the restic repository on it, then locks it
# again and pushes that it is done.
#
# Each is a GPT partition, LUKS2 labelled offsite-a or offsite-b, unlocked
# here by a key file and elsewhere by its passphrase, with ext4 inside and the
# repository at its root. `smart` is off in the VM test, whose disks have none.
{
  smart ? true,
}:
{
  lib,
  pkgs,
  ...
}:
let
  inherit (import ./snapshots.nix) top snapshotted;
  drives = [
    "offsite-a"
    "offsite-b"
  ];
  key = "/var/lib/nas-keys/offsite.key";
  password = "/var/lib/nas-keys/restic-drive.password";
  last = "/var/lib/offsite-drives";
  textfileDir = "/run/fleet-metrics";

  # Each drive's file holds when it last took a backup, for BackupStale, then
  # its filesystem's used and total bytes at that run, for
  # OffsiteDriveFilling, which older files lack. Rewritten at boot, since
  # /run starts empty.
  state = pkgs.writeShellApplication {
    name = "fleet-offsite";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      series() {
        echo "# HELP fleet_offsite_$1 $2"
        echo "# TYPE fleet_offsite_$1 gauge"
        for f in ${last}/*; do
          [ -f "$f" ] || continue
          read -r -a v <"$f"
          [ -n "''${v[$3]:-}" ] || continue
          echo "fleet_offsite_$1{drive=\"''${f##*/}\"} ''${v[$3]}"
        done
      }
      tmp=$(mktemp -p ${textfileDir})
      {
        series last_success_timestamp_seconds "When each offsite drive last took a backup." 0
        series used_bytes "Bytes used on each offsite drive at its last backup." 1
        series size_bytes "Each offsite drive's filesystem size at its last backup." 2
      } >"$tmp"
      chmod 0644 "$tmp"
      mv "$tmp" ${textfileDir}/offsite.prom
    '';
  };

  run = pkgs.writeShellApplication {
    name = "offsite-drive";
    runtimeInputs = with pkgs; [
      coreutils
      findutils
      util-linux
      cryptsetup
      restic
      smartmontools
      state
    ];
    text = ''
      label=$1
      dev=/dev/disk/by-label/$label
      drive=/run/offsite/drive
      source=/run/offsite/source

      mountpoint -q ${top} || {
        echo "the array is not mounted at ${top}" >&2
        exit 1
      }
      ${lib.optionalString smart ''
        disk=/dev/$(lsblk -no PKNAME "$dev")
        # smartctl's exit status also counts a USB bridge's quirks, so the
        # verdict line decides. A bridge it does not know needs -d sat.
        verdict=$(smartctl -H "$disk" || true)
        if ! grep -q PASSED <<<"$verdict"; then
          verdict=$(smartctl -d sat -H "$disk" || true)
        fi
        grep -q PASSED <<<"$verdict" || {
          echo "$disk has no passing SMART verdict" >&2
          exit 1
        }
      ''}
      # Each subvolume's newest snapshot, bound where every run finds it, so
      # restic compares against the last run rather than reading it all.
      # btrbk names them <subvolume>.<YYYYMMDDTHHMM>[_N]; a snapshot keeps
      # its source's times, so its age is read from the name.
      for s in ${toString snapshotted}; do
        snap=$(find ${top}/snapshots -mindepth 1 -maxdepth 1 -name "$s.*" 2>/dev/null | sort | tail -n 1 || true)
        stamp=''${snap##*.}
        taken=$(date -d "''${stamp:0:8} ''${stamp:9:2}:''${stamp:11:2}" +%s 2>/dev/null || echo 0)
        if (($(date +%s) - taken > 2 * 86400)); then
          echo "$s has no snapshot from the last two days" >&2
          exit 1
        fi
        mkdir -p "$source/$s"
        mount --bind -o ro "$snap" "$source/$s"
      done

      close() {
        umount "$drive" 2>/dev/null || true
        cryptsetup close "$label" 2>/dev/null || true
      }
      trap close EXIT
      cryptsetup open --key-file ${key} "$dev" "$label"
      mkdir -p "$drive"
      mount -o noatime "/dev/mapper/$label" "$drive"

      export RESTIC_REPOSITORY=$drive/restic RESTIC_PASSWORD_FILE=${password}
      restic backup --no-cache --host vault "$source"
      restic forget --no-cache --keep-last 12 --prune
      restic check --no-cache --read-data-subset=10%
      # As root, ext4's reserve is room too, so the whole size counts.
      read -r used size < <(df --output=used,size -B1 "$drive" | tail -n 1)
      # Not close: the push says unplug, so a drive left mounted or open
      # fails the run instead.
      umount "$drive"
      cryptsetup close "$label"

      echo "$(date +%s) $used $size" >${last}/"$label"
      fleet-offsite
    '';
  };
in
{
  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="block", ENV{ID_FS_TYPE}=="crypto_LUKS", ENV{ID_FS_LABEL}=="${lib.concatStringsSep "|" drives}", TAG+="systemd", ENV{SYSTEMD_WANTS}+="offsite-drive@$env{ID_FS_LABEL}.service"
  '';

  systemd.services."offsite-drive@" = {
    description = "Back up the array to offsite drive %i";
    # After, not Requires: with the array down the run fails itself, and pushes.
    after = [ "srv-top.mount" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${lib.getExe run} %i";
      # Its mounts are its own, and go with it.
      PrivateMounts = true;
      TemporaryFileSystem = "/run/offsite";
      StateDirectory = baseNameOf last;
      # The first run copies everything.
      TimeoutStartSec = "infinity";
      Nice = 10;
      IOSchedulingClass = "idle";
    };
  };

  systemd.tmpfiles.settings.fleet-metrics.${textfileDir}.d.mode = "0755";
  systemd.services.fleet-offsite = {
    description = "Write the offsite drives' last backups for node_exporter";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = import ../../lib/hardening.nix // {
      Type = "oneshot";
      ExecStart = lib.getExe state;
      ReadWritePaths = [ textfileDir ];
      StateDirectory = baseNameOf last;
    };
  };

  fleetAlerts.failure = [ "offsite-drive@" ];
  fleetAlerts.success = [ "offsite-drive@" ];

  environment.systemPackages = [ pkgs.restic ];
}
