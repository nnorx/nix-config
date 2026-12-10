# Navidrome, the music library's stream server (docs/vault.md, "Music"). It
# reads the array's music through the `array` group, read-only in its
# sandbox, and writes its nightly backups into a folder of its own there, so
# btrbk and the offsite drives carry them. Its database stays on the SSD.
{
  lib,
  pkgs,
  net,
  ...
}:
let
  music = "/srv/music";
  # A dot folder, which the scanner skips.
  backups = "${music}/.navidrome";
  # On the SSD alone, read by systemd rather than Navidrome.
  keyFile = "/var/lib/navidrome/password-key.env";
  textfileDir = "/run/fleet-metrics";

  # For NavidromeBackupStale, read as immich.nix's fleet-immich reads dumps.
  state = pkgs.writeShellApplication {
    name = "fleet-navidrome";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
    ];
    text = ''
      newest=0
      if [ -d ${backups} ]; then
        newest=$(find ${backups} -maxdepth 1 -name 'navidrome_backup_*.db' -printf '%T@\n' | sort -n | tail -n 1)
        [ -n "$newest" ] || newest=$(stat -c %W ${backups})
      fi
      tmp=$(mktemp -p ${textfileDir})
      {
        echo '# HELP fleet_navidrome_backup_last_timestamp_seconds When Navidrome last backed up its database.'
        echo '# TYPE fleet_navidrome_backup_last_timestamp_seconds gauge'
        echo "fleet_navidrome_backup_last_timestamp_seconds ''${newest%.*}"
      } >"$tmp"
      chmod 0644 "$tmp"
      mv "$tmp" ${textfileDir}/navidrome.prom
    '';
  };

  prepare = pkgs.writeShellApplication {
    name = "navidrome-prepare";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.openssl
    ];
    text = ''
      if [ ! -s ${keyFile} ]; then
        umask 077
        key=$(openssl rand -hex 32)
        printf 'ND_PASSWORDENCRYPTIONKEY=%s\n' "$key" >${keyFile}.new
        mv ${keyFile}.new ${keyFile}
      fi
      install -d -o navidrome -g navidrome ${backups}
      # Without the music folder's setgid bit.
      chmod 00700 ${backups}
    '';
  };
in
{
  services.navidrome = {
    enable = true;
    # For navidrome-cli, which passes it on.
    environmentFile = keyFile;
    settings = {
      Port = net.ports.navidrome;
      MusicFolder = music;
      # Nothing leaves vault on Navidrome's account: no insights, Last.fm,
      # Deezer, ListenBrainz, metadata agents or login backgrounds.
      EnableExternalServices = false;
      # A share link opens without a login.
      EnableSharing = false;
      Plugins.Enabled = false;
      # The clients' offline copies.
      EnableDownloads = true;
      Scanner.IgnoreDotFolders = true;
      # btrbk snapshots the subvolume at 02:30 (array.nix).
      Backup = {
        Path = backups;
        Schedule = "0 2 * * *";
        Count = 14;
      };
    };
  };

  # The module's rule would make the music folder on the SSD, owned by
  # Navidrome, whenever the array is unmounted.
  systemd.tmpfiles.settings.navidromeDirs.${music} = lib.mkForce { };

  # Fixed, since its backups on the array outlive the SSD.
  users.users.navidrome = {
    uid = 391;
    extraGroups = [ "array" ];
  };
  users.groups.navidrome.gid = 391;

  systemd.services.navidrome = {
    # Started by the mount, not the boot, as array.nix's units are.
    wantedBy = lib.mkForce [ "srv-music.mount" ];
    unitConfig.RequiresMountsFor = [ music ];
    serviceConfig = {
      # The key before the first start, and the backup folder on the array
      # alone, as root. A `+` command keeps the unit's root and binds but
      # not ReadOnlyPaths, so the music is writable to it alone.
      ExecStartPre = [ "+${lib.getExe prepare}" ];
      # The module's, less the music, bound below, and the CA bundle and
      # resolver, which serve calls out.
      BindReadOnlyPaths = lib.mkForce [
        builtins.storeDir
        "/etc"
      ];
      BindPaths = lib.mkForce [
        music
        # Missing before the first start, as is the key.
        "-${backups}"
      ];
      # Within the unit's root, which `+` names.
      ReadOnlyPaths = [ "+${music}" ];
      EnvironmentFile = lib.mkForce [ "-${keyFile}" ];
    };
  };

  systemd.tmpfiles.settings.fleet-metrics.${textfileDir}.d.mode = "0755";
  systemd.services.fleet-navidrome = {
    description = "Write Navidrome's last backup for node_exporter";
    unitConfig.ConditionPathIsMountPoint = music;
    serviceConfig = import ../../lib/hardening.nix // {
      Type = "oneshot";
      ExecStart = lib.getExe state;
      ReadWritePaths = [ textfileDir ];
    };
  };
  systemd.timers.fleet-navidrome = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      Persistent = true;
    };
  };

  fleetAlerts.failure = [
    "navidrome"
    "fleet-navidrome"
  ];
}
