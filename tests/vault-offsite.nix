# vault's offsite drives (hosts/vault/offsite.nix), prepared with
# docs/vault.md's commands: plugging one in backs up each subvolume's newest
# snapshot and locks the drive again, the next run builds on the last, and
# the passphrase alone opens it. With no fresh snapshot, or no array, it
# refuses and leaves the drive locked.
#
# The array is a tmpfs here, its snapshots plain directories, and the drive a
# virtio disk "plugged in" by a udev add event. Its disks have no SMART.
{ ... }:
let
  key = "/var/lib/nas-keys/offsite.key";
  password = "/var/lib/nas-keys/restic-drive.password";
  unit = "offsite-drive@offsite-a.service";
in
{
  name = "vault-offsite";

  nodes.vault =
    { lib, pkgs, ... }:
    {
      imports = [ (import ../hosts/vault/offsite.nix { smart = false; }) ];
      # modules/alerts.nix, which needs the hosts' secrets, as far as the
      # module sets it.
      options.fleetAlerts = lib.mkOption {
        type = lib.types.attrsOf (lib.types.listOf lib.types.str);
        default = { };
      };
      config = {
        virtualisation.emptyDiskImages = [ 512 ];
        environment.systemPackages = [
          pkgs.cryptsetup
          pkgs.jq
        ];
      };
    };

  testScript = ''
    # The instance is unloaded once it ends, so its ends are read from the
    # journal, not its properties.
    ends = "journalctl -u ${unit} -o cat --no-pager | grep -E 'Deactivated successfully|Failed with result'"

    def plug(ok):
        before = int(vault.succeed(f"{ends} -c || true").strip())
        vault.succeed("udevadm trigger --action=add --settle /dev/vdb1")
        vault.wait_until_succeeds(f"test \"$({ends} -c)\" -gt {before}", timeout=120)
        last = vault.succeed(f"{ends} | tail -n 1")
        assert ("Deactivated successfully" in last) == ok, last
        vault.succeed("test ! -e /dev/mapper/offsite-a")

    def snapshot(stamp, song):
        for s in ("photos", "drive", "music", "phones"):
            vault.succeed(f"mkdir -p /srv/top/snapshots/{s}.{stamp}")
        vault.succeed(f"echo {song} > /srv/top/snapshots/music.{stamp}/song")

    r = "restic -r /mnt/offsite/restic --password-file ${password} --no-cache --no-lock"

    vault.wait_for_unit("multi-user.target")
    vault.succeed("mount --mkdir -t tmpfs tmpfs /srv/top")
    today = vault.succeed("date +%Y%m%d").strip()
    snapshot(f"{today}T0230", "one")

    with subtest("the runbook's preparation: a passphrase slot and the key file's"):
        vault.succeed(
            "install -d -m 0700 /var/lib/nas-keys",
            "dd if=/dev/urandom of=${key} bs=4096 count=1 status=none",
            "chmod 0400 ${key}",
            "(umask 077; head -c 32 /dev/urandom | base64 > ${password})",
            "printf 'label: gpt\\nname=offsite-a\\n' | sfdisk /dev/vdb",
            "udevadm settle",
            "echo -n supersecret | cryptsetup luksFormat --batch-mode --label offsite-a /dev/disk/by-partlabel/offsite-a -",
            "echo -n supersecret | cryptsetup luksAddKey --key-file - /dev/disk/by-partlabel/offsite-a ${key}",
            "cryptsetup open --key-file ${key} /dev/disk/by-partlabel/offsite-a offsite-a",
            "mkfs.ext4 -q /dev/mapper/offsite-a",
            "mount --mkdir /dev/mapper/offsite-a /mnt/offsite",
            "restic init -r /mnt/offsite/restic --password-file ${password}",
            "umount /mnt/offsite",
            "cryptsetup close offsite-a",
        )

    with subtest("plugged in: backed up, locked again, recorded with its room"):
        # offsite-b's success time from before the room was recorded.
        vault.succeed("echo 946684800 > /var/lib/offsite-drives/offsite-b")
        plug(True)
        prom = vault.succeed("cat /run/fleet-metrics/offsite.prom")
        values = dict(line.rsplit(" ", 1) for line in prom.splitlines() if not line.startswith("#"))
        for name in ("last_success_timestamp_seconds", "used_bytes", "size_bytes"):
            assert f'fleet_offsite_{name}{{drive="offsite-a"}}' in values, prom
        used = int(values['fleet_offsite_used_bytes{drive="offsite-a"}'])
        assert 0 < used <= int(values['fleet_offsite_size_bytes{drive="offsite-a"}']), prom
        assert values['fleet_offsite_last_success_timestamp_seconds{drive="offsite-b"}'] == "946684800", prom
        assert 'fleet_offsite_used_bytes{drive="offsite-b"}' not in values, prom

    with subtest("the passphrase alone opens it, and the snapshot holds every subvolume"):
        vault.succeed(
            "echo -n supersecret | cryptsetup open --readonly /dev/disk/by-label/offsite-a offsite-a -",
            "mount --mkdir -o ro /dev/mapper/offsite-a /mnt/offsite",
        )
        assert vault.succeed(f"{r} snapshots --json | jq length").strip() == "1"
        listing = vault.succeed(f"{r} ls latest")
        for s in ("photos", "drive", "music", "phones"):
            assert f"/run/offsite/source/{s}" in listing, listing
        assert vault.succeed(f"{r} dump latest /run/offsite/source/music/song").strip() == "one"
        vault.succeed("umount /mnt/offsite", "cryptsetup close offsite-a")

    with subtest("the next night's snapshot: a second run, on the first as its parent"):
        snapshot(f"{today}T2359", "two")
        plug(True)
        vault.succeed("journalctl -u ${unit} --no-pager -o cat | grep -q 'using parent snapshot'")
        vault.succeed(
            "echo -n supersecret | cryptsetup open --readonly /dev/disk/by-label/offsite-a offsite-a -",
            "mount --mkdir -o ro /dev/mapper/offsite-a /mnt/offsite",
        )
        assert vault.succeed(f"{r} snapshots --json | jq length").strip() == "2"
        assert vault.succeed(f"{r} dump latest /run/offsite/source/music/song").strip() == "two"
        vault.succeed("umount /mnt/offsite", "cryptsetup close offsite-a")

    with subtest("refused: no snapshot from the last two days, then no array"):
        vault.succeed("rm -r /srv/top/snapshots", "mkdir /srv/top/snapshots")
        snapshot("20200101T0230", "old")
        plug(False)
        vault.succeed("umount /srv/top")
        plug(False)
  '';
}
