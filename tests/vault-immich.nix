# vault's Immich (hosts/vault/immich.nix): with the array missing it waits,
# writing nothing to the folder beneath, and fleet-immich does not mount it.
# Mounting the array starts it, and a photo lands in a dated
# folder on the array, its thumbnails on flash, and the nightly dump on the
# array, whose time fleet-immich writes.
#
# The array's photos subvolume is an ext4 disk that appears once formatted.
# Machine learning is off: its models come from the internet.
{ net }:
{
  name = "vault-immich";

  node.specialArgs = { inherit net; };

  nodes.vault =
    { lib, pkgs, ... }:
    {
      imports = [
        ../hosts/vault/immich.nix
        ../hosts/vault/library-journal.nix
      ];
      # modules/alerts.nix, which needs the hosts' secrets, as far as the
      # module sets it.
      options.fleetAlerts = lib.mkOption {
        type = lib.types.attrsOf (lib.types.listOf lib.types.str);
        default = { };
      };
      config = {
        services.immich.machine-learning.enable = false;
        virtualisation = {
          cores = 2;
          memorySize = 2048;
          diskSize = 4096;
          emptyDiskImages = [ 1024 ];
          fileSystems."/srv/photos" = {
            device = "/dev/disk/by-label/photos";
            fsType = "ext4";
            options = [
              "nofail"
              "x-systemd.device-timeout=5s"
            ];
          };
        };
        environment.systemPackages = [ pkgs.immich-cli ];
        # A photo taken on a known day, by its EXIF date.
        environment.etc."photo.jpg".source =
          pkgs.runCommand "photo.jpg"
            {
              nativeBuildInputs = [
                pkgs.imagemagick
                pkgs.exiftool
              ];
            }
            ''
              magick -size 64x64 xc:red photo.jpg
              exiftool -q -overwrite_original -DateTimeOriginal='2024:05:06 12:00:00' photo.jpg
              mv photo.jpg $out
            '';
      };
    };

  testScript = ''
    import json

    port = ${toString net.ports.immich}
    api = f"http://localhost:{port}/api"

    vault.wait_for_unit("multi-user.target")

    with subtest("no array: Immich waits, and nothing is written beneath"):
        vault.wait_until_fails("systemctl list-jobs | grep -q photos", timeout=60)
        vault.fail("systemctl is-active immich-server")
        vault.succeed("test -z \"$(ls -A /srv/photos)\"")
        vault.succeed("systemctl start fleet-immich")
        vault.fail("findmnt /srv/photos")
        vault.fail("test -e /run/fleet-metrics/immich.prom")

    with subtest("the array: Immich owns its folder and serves"):
        vault.succeed("mkfs.ext4 -q -L photos /dev/vdb", "udevadm settle")
        vault.succeed("systemctl start srv-photos.mount")
        vault.wait_for_unit("immich-server")
        vault.wait_for_open_port(port)
        vault.succeed("findmnt /srv/photos")
        assert vault.succeed("stat -c '%U %a' /srv/photos").strip() == "immich 700"

    vault.succeed(f"curl -sf --json '{{\"email\": \"a@example.com\", \"name\": \"A\", \"password\": \"p\"}}' {api}/auth/admin-sign-up")
    token = json.loads(vault.succeed(f"curl -sf --json '{{\"email\": \"a@example.com\", \"password\": \"p\"}}' {api}/auth/login"))["accessToken"]
    auth = f"-H 'Cookie: immich_access_token={token}'"
    key = json.loads(vault.succeed(f"curl -sf {auth} --json '{{\"name\": \"t\", \"permissions\": [\"all\"]}}' {api}/api-keys"))["secret"]
    vault.succeed(f"immich login {api} {key}")

    with subtest("the declared settings hold: no map, no version check"):
        config = json.loads(vault.succeed(f"curl -sf {auth} {api}/system-config"))
        assert not config["map"]["enabled"], config["map"]
        assert not config["newVersionCheck"]["enabled"], config["newVersionCheck"]

    with subtest("a photo: the original by its date on the array, thumbnails on flash"):
        vault.succeed("immich upload /etc/photo.jpg")
        vault.wait_until_succeeds("test -f /srv/photos/library/admin/2024/2024-05-06/photo.jpg", timeout=120)
        vault.wait_until_succeeds("find /var/lib/immich-derived/thumbs -name '*.webp' | grep -q .", timeout=120)
        # Outside the server's unit, the array's own folders stay empty.
        vault.fail("find /srv/photos/thumbs /srv/photos/encoded-video -mindepth 1 | grep -q .")

    with subtest("the dump lands on the array, and fleet-immich writes its time"):
        vault.succeed("systemctl start fleet-immich")
        # Before the first dump, the folder's birth: neither never nor stale.
        born = vault.succeed("stat -c %W /srv/photos/backups").strip()
        assert born != "0", born
        vault.succeed(f"grep -qx 'fleet_immich_dump_last_timestamp_seconds {born}' /run/fleet-metrics/immich.prom")
        vault.succeed(f"curl -sf -X PUT {auth} --json '{{\"command\": \"start\"}}' {api}/jobs/backupDatabase")
        vault.wait_until_succeeds("ls /srv/photos/backups/immich-db-backup-*.sql.gz", timeout=120)
        newest = vault.succeed("stat -c %Y /srv/photos/backups/immich-db-backup-*.sql.gz").strip()
        vault.succeed("systemctl start fleet-immich")
        vault.succeed(f"grep -qx 'fleet_immich_dump_last_timestamp_seconds {newest}' /run/fleet-metrics/immich.prom")
  '';
}
