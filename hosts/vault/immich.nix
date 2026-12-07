# Immich, the photo library (docs/vault.md, "Photos"). The originals and the
# database's nightly dumps live on the array's photos subvolume, so btrbk and
# the offsite drives carry them. The thumbnails and transcodes, which Immich
# regenerates, stay on flash (disko.nix).
{
  lib,
  pkgs,
  net,
  ...
}:
let
  media = "/srv/photos";
  derived = "/var/lib/immich-derived";
  regenerated = [
    "thumbs"
    "encoded-video"
  ];
  dumps = "${media}/backups";
  textfileDir = "/run/fleet-metrics";

  # When Immich last dumped its database, for ImmichDumpStale. Before the
  # first dump, when it made the folder: its birth, which a failed dump's
  # temporary file does not move, so a new install is not stale and one that
  # never dumps becomes so. No folder reads as never.
  state = pkgs.writeShellApplication {
    name = "fleet-immich";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
    ];
    text = ''
      newest=0
      if [ -d ${dumps} ]; then
        newest=$(find ${dumps} -maxdepth 1 -name 'immich-db-backup-*.sql.gz' -printf '%T@\n' | sort -n | tail -n 1)
        [ -n "$newest" ] || newest=$(stat -c %W ${dumps})
      fi
      tmp=$(mktemp -p ${textfileDir})
      {
        echo '# HELP fleet_immich_dump_last_timestamp_seconds When Immich last dumped its database.'
        echo '# TYPE fleet_immich_dump_last_timestamp_seconds gauge'
        echo "fleet_immich_dump_last_timestamp_seconds ''${newest%.*}"
      } >"$tmp"
      chmod 0644 "$tmp"
      mv "$tmp" ${textfileDir}/immich.prom
    '';
  };
in
{
  services.immich = {
    enable = true;
    port = net.ports.immich;
    environment.IMMICH_MACHINE_LEARNING_URL = lib.mkForce "http://localhost:${toString net.ports.immichMachineLearning}";
    machine-learning.environment.IMMICH_PORT = lib.mkForce (toString net.ports.immichMachineLearning);
    mediaLocation = media;
    # Declared, so the admin page shows them read-only.
    settings = {
      # btrbk snapshots the subvolume at 02:30 (array.nix).
      backup.database = {
        enabled = true;
        cronExpression = "0 02 * * *";
        keepLastAmount = 14;
      };
      # Folders by date, which read without Immich.
      storageTemplate = {
        enabled = true;
        template = "{{y}}/{{y}}-{{MM}}-{{dd}}/{{filename}}";
      };
      # Its tiles come from Immich's servers.
      map.enabled = false;
      # It asks Immich's servers, and nixpkgs sets the version anyway.
      newVersionCheck.enabled = false;
    };
  };

  # The module's rule would own the mountpoint beneath the array when that is
  # unmounted. The server sets the owner itself, once the array is there.
  systemd.tmpfiles.settings.immich = lib.mkForce { };
  systemd.tmpfiles.settings.immich-derived =
    lib.genAttrs (map (d: "${derived}/${d}") regenerated)
      (_: {
        d = {
          user = "immich";
          group = "immich";
          mode = "0700";
        };
      });

  # Fixed, since the array outlives the SSD: after a reinstall, or a restore
  # from an offsite drive, its files' numeric owner is still Immich.
  users.users.immich.uid = 390;
  users.groups.immich.gid = 390;

  systemd.services.immich-server = {
    # Started by the mount, not the boot, as array.nix's units are: a drive
    # missing leaves nothing waiting on it.
    wantedBy = lib.mkForce [ "srv-photos.mount" ];
    # Without the array, ${media} is an empty folder on the SSD.
    unitConfig.RequiresMountsFor = [
      media
      derived
    ];
    serviceConfig = {
      ExecStartPre = lib.mkBefore [
        "+${pkgs.coreutils}/bin/chown immich:immich ${media}"
        "+${pkgs.coreutils}/bin/chmod 0700 ${media}"
      ];
      # In this unit alone, so the snapshots hold the folders empty.
      BindPaths = map (d: "${derived}/${d}:${media}/${d}") regenerated;
    };
  };

  # Redis is Immich's job queue, whose saves need no host-wide overcommit.
  services.redis.vmOverCommit = false;

  systemd.tmpfiles.settings.fleet-metrics.${textfileDir}.d.mode = "0755";
  systemd.services.fleet-immich = {
    description = "Write Immich's last database dump for node_exporter";
    # Reads the array when it is there and never mounts it, as fleet-btrfs.
    unitConfig.ConditionPathIsMountPoint = media;
    serviceConfig = import ../../lib/hardening.nix // {
      Type = "oneshot";
      ExecStart = lib.getExe state;
      ReadWritePaths = [ textfileDir ];
    };
  };
  systemd.timers.fleet-immich = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      Persistent = true;
    };
  };

  fleetAlerts.failure = [
    "immich-server"
    "immich-machine-learning"
    "postgresql"
    "redis-immich"
    "fleet-immich"
  ];
}
