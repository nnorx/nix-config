# vault's Navidrome (hosts/vault/navidrome.nix): with the array missing it
# does not run, even when asked, and nothing is made where the music would
# be. Mounting the array starts it, and music vault's user wrote there,
# readable by the `array` group alone, is scanned, listed and downloaded
# through the Subsonic API. In its sandbox the music is read-only and the
# other subvolumes absent, nothing calls out, sharing and plugins are off,
# the password key outlives a restart, and its backups land on the array.
#
# The array is one btrfs disk, made once booted, with the music subvolume and
# another. The backup runs each minute rather than nightly.
{ net }:
{
  name = "vault-navidrome";

  node.specialArgs = { inherit net; };

  nodes.vault =
    { lib, pkgs, ... }:
    let
      subvolume = name: {
        device = "/dev/disk/by-label/array";
        fsType = "btrfs";
        options = [
          "subvol=${name}"
          "nofail"
          "x-systemd.device-timeout=5s"
        ];
      };
    in
    {
      imports = [
        ../hosts/vault/navidrome.nix
        ../hosts/vault/library-journal.nix
      ];
      # modules/alerts.nix, which needs the hosts' secrets, as far as the
      # module sets it.
      options.fleetAlerts = lib.mkOption {
        type = lib.types.attrsOf (lib.types.listOf lib.types.str);
        default = { };
      };
      config = {
        services.navidrome.settings.Backup.Schedule = lib.mkForce "* * * * *";
        virtualisation = {
          emptyDiskImages = [ 512 ];
          fileSystems."/srv/music" = subvolume "music";
          fileSystems."/srv/drive" = subvolume "drive";
        };
        # array.nix, as far as the music needs it.
        users.groups.array = { };
        users.users.vault = {
          isNormalUser = true;
          extraGroups = [ "array" ];
        };
        environment.systemPackages = [
          pkgs.btrfs-progs
          pkgs.jq
        ];
        # Two tagged tracks of an album.
        environment.etc.music.source =
          pkgs.runCommand "music" { nativeBuildInputs = [ pkgs.ffmpeg-headless ]; }
            ''
              mkdir $out
              for t in One Two; do
                ffmpeg -loglevel error -f lavfi -i sine=duration=1 \
                  -metadata title=$t -metadata artist=Tester -metadata album=Tests $out/$t.flac
              done
            '';
      };
    };

  testScript = ''
    import json

    base = "http://localhost:${toString net.ports.navidrome}"
    rest = "u=admin&p=p&v=1.16.1&c=test&f=json"
    album = "/srv/music/Tester/Tests"
    key = "/var/lib/navidrome/password-key.env"

    def subsonic(method, args=""):
        return f"curl -sf '{base}/rest/{method}?{rest}{args}' | jq -e '.[\"subsonic-response\"]"

    # Nothing at /srv/music but, at most, an empty folder of root's.
    nothing_made = "[ ! -e /srv/music ] || [ \"$(stat -c %U /srv/music)$(ls -A /srv/music)\" = root ]"

    vault.wait_for_unit("multi-user.target")

    with subtest("no array: Navidrome does not run, and nothing is made"):
        vault.wait_until_fails("systemctl list-jobs | grep -q srv-music", timeout=60)
        vault.fail("systemctl is-active navidrome")
        vault.fail("systemctl start navidrome")
        vault.succeed(nothing_made)

    with subtest("the array: Navidrome starts, its backup folder on the array"):
        vault.succeed(
            "mkfs.btrfs -q -L array /dev/vdb",
            "udevadm settle",
            "mount --mkdir /dev/vdb /mnt",
            "btrfs -q subvolume create /mnt/music /mnt/drive",
            "umount /mnt",
        )
        vault.succeed("systemctl start srv-music.mount srv-drive.mount")
        # As array.nix's array-modes leaves the shared subvolumes.
        vault.succeed("chown root:array /srv/music /srv/drive", "chmod 2770 /srv/music /srv/drive")
        vault.wait_for_unit("navidrome")
        vault.wait_for_open_port(${toString net.ports.navidrome})
        backups = vault.succeed("stat -c '%U %G %a' /srv/music/.navidrome").strip()
        assert backups == "navidrome navidrome 700", backups

    with subtest("the password key: root's on the SSD, handed in at the first start"):
        assert vault.succeed(f"stat -c '%U %a' {key}").strip() == "root 600"
        pid = vault.succeed("systemctl show -P MainPID navidrome").strip()
        vault.succeed(f"tr '\\0' '\\n' </proc/{pid}/environ | grep -qxF \"$(cat {key})\"")
        vault.succeed("journalctl --namespace=library -u navidrome | grep -q 'New PasswordEncryptionKey set'")
        vault.fail(f"systemctl cat navidrome | grep -qF \"$(cut -d= -f2 {key})\"")

    token = json.loads(vault.succeed(f"curl -sf --json '{{\"username\": \"admin\", \"password\": \"p\"}}' {base}/auth/createAdmin"))["token"]

    with subtest("music vault's user wrote, the array group's alone, is scanned and served"):
        vault.succeed(
            f"runuser -u vault -- install -d -m 0750 {album}",
            f"runuser -u vault -- install -m 0640 /etc/music/One.flac /etc/music/Two.flac {album}",
            "runuser -u vault -- install -m 0640 /etc/music/One.flac /srv/drive/elsewhere.flac",
        )
        assert vault.succeed(f"stat -c '%U %G %a' {album}/One.flac").strip() == "vault array 640"
        vault.succeed(subsonic("startScan") + ".status == \"ok\"'")
        vault.wait_until_succeeds(
            subsonic("getRandomSongs", "&size=10") + " | [.randomSongs.song[].title] | sort == [\"One\", \"Two\"]'",
            timeout=60,
        )
        song = vault.succeed(subsonic("search3", "&query=One") + ".searchResult3.song[0].id' -r").strip()
        vault.succeed(f"curl -sf -o /tmp/one.flac '{base}/rest/download?{rest}&id={song}'", f"cmp /tmp/one.flac {album}/One.flac")

    with subtest("in its sandbox, the music is read-only and the other subvolumes absent"):
        root = f"/proc/{pid}/root"
        out = vault.fail(f"touch {root}/srv/music/written 2>&1")
        assert "Read-only file system" in out, out
        vault.fail("test -e /srv/music/written")
        assert vault.succeed(f"ls -A {root}/srv").split() == ["music"]

    with subtest("nothing calls out, and sharing and plugins are off"):
        vault.succeed("journalctl --namespace=library -u navidrome | grep -q 'All external integrations are DISABLED'")
        config = json.loads(vault.succeed(f"curl -sf -H 'X-ND-Authorization: Bearer {token}' {base}/api/config/config"))["config"]
        assert not config["EnableExternalServices"], config
        assert not config["EnableSharing"], config
        assert not config["Plugins"]["Enabled"], config
        assert config["EnableDownloads"], config

    with subtest("its backup lands on the array"):
        vault.wait_until_succeeds("ls /srv/music/.navidrome/navidrome_backup_*.db", timeout=120)

    with subtest("fleet-navidrome: the newest backup's time"):
        # A backup each minute may land between the two reads.
        vault.wait_until_succeeds(
            "systemctl start fleet-navidrome && "
            "grep -qx \"fleet_navidrome_backup_last_timestamp_seconds $(stat -c %Y $(ls -t /srv/music/.navidrome/navidrome_backup_*.db | head -n 1))\" /run/fleet-metrics/navidrome.prom",
            timeout=60,
        )

    with subtest("a restart keeps the key, and the logins it encrypted"):
        vault.succeed("systemctl restart navidrome")
        vault.wait_for_open_port(${toString net.ports.navidrome})
        vault.succeed(subsonic("ping") + ".status == \"ok\"'")
        vault.fail("journalctl --namespace=library -u navidrome | grep -q 'Password Encryption Key changed'")

    with subtest("the array unmounted: Navidrome stops, and nothing is left beneath"):
        vault.succeed("systemctl stop srv-music.mount")
        vault.fail("systemctl is-active navidrome")
        vault.succeed(nothing_made)
  '';
}
