# vault's array (hosts/vault/array.nix), made and repaired with
# docs/vault.md's commands: both drives unlock from the key file after the
# root mounts, every subvolume mounts, and only vault's user reaches the
# shared ones. With a drive gone, vault boots with the array unmounted, and
# the runbook's replace onto a new drive brings it back whole.
{ ... }:
let
  shared = [
    "drive"
    "music"
    "phones"
  ];
  array = ../hosts/vault/array.nix;
  subvolumes = shared ++ [
    "photos"
    "backups"
    "snapshots"
  ];
in
{
  name = "vault-array";

  nodes.vault =
    { lib, pkgs, ... }:
    {
      _module.args.hostname = "vault";
      imports = [ array ];
      # A test VM mounts its own fileSystems alone (qemu-vm.nix), so the
      # array's are handed to it.
      virtualisation.fileSystems =
        (import array {
          inherit lib pkgs;
          hostname = "vault";
        }).fileSystems;

      # Two drives, and a third that replaces one.
      virtualisation.emptyDiskImages = [
        512
        512
        512
      ];
      users.users = {
        vault.isNormalUser = true;
        # Outside the group, as diag is.
        diag.isNormalUser = true;
      };
      # A missing drive is given up on in seconds, not the default 90.
      systemd.settings.Manager.DefaultDeviceTimeoutSec = lib.mkForce "10s";
    };

  testScript = ''
    key = "/var/lib/nas-keys/array.key"

    def reboot():
        vault.succeed("sync")
        vault.crash()
        vault.start()
        vault.wait_for_unit("multi-user.target")

    vault.wait_for_unit("multi-user.target")

    def make(disk, member):
        part = f"/dev/disk/by-partlabel/{member}"
        vault.succeed(
            f"printf 'label: gpt\\nname={member}\\n' | sfdisk -q /dev/{disk}",
            "udevadm settle",
            f"cryptsetup luksFormat -q --iter-time=1 --key-file {key} {part}",
            f"echo -n supersecret | cryptsetup luksAddKey -q --iter-time=1 --key-file {key} {part} -",
            f"cryptsetup open --key-file {key} {part} {member}",
        )

    with subtest("make the array"):
        vault.succeed(
            f"dd if=/dev/urandom of={key} bs=4096 count=1 status=none",
            f"chmod 0400 {key}",
        )
        make("vdb", "array-a")
        make("vdc", "array-b")
        vault.succeed(
            "mkfs.btrfs -q -L array -d raid1 -m raid1 /dev/mapper/array-a /dev/mapper/array-b",
            "mount --mkdir /dev/mapper/array-a /mnt",
            "cd /mnt && btrfs -q subvolume create ${toString subvolumes}",
            "umount /mnt",
        )

    with subtest("both drives: unlocked, mounted, raid1"):
        reboot()
        vault.wait_for_unit("array-modes.service")
        for name in "${toString subvolumes}".split():
            vault.succeed(f"findmnt /srv/{name}")
        vault.succeed("btrfs filesystem df /srv/music | grep 'Data, RAID1'")
        vault.succeed("echo -n supersecret | cryptsetup open --test-passphrase /dev/disk/by-partlabel/array-a -")

    with subtest("vault's user writes the shared subvolumes; diag reads nothing"):
        for name in "${toString shared}".split():
            vault.succeed(f"runuser -u vault -- sh -c 'umask 022; echo x > /srv/{name}/f'")
            vault.fail(f"runuser -u diag -- ls /srv/{name}")
            vault.fail(f"runuser -u diag -- cat /srv/{name}/f")
        for name in ("photos", "backups", "snapshots"):
            vault.fail(f"runuser -u vault -- ls /srv/{name}")

    with subtest("a drive gone: vault boots, the array stays unmounted"):
        vault.succeed("sfdisk -q --part-label /dev/vdc 1 gone")
        reboot()
        vault.wait_until_succeeds("! systemctl list-jobs | grep -q srv-", timeout=60)
        for name in "${toString subvolumes}".split():
            vault.fail(f"mountpoint -q /srv/{name}")
        vault.fail("runuser -u vault -- touch /srv/music/f")
        vault.fail("systemctl is-active array-modes.service")

    with subtest("the runbook's replace onto a new drive: whole again"):
        make("vdd", "array-b")
        vault.succeed("mount --mkdir -o degraded /dev/mapper/array-a /mnt/array")
        vault.succeed("btrfs filesystem show /mnt/array | grep -qi missing")
        # array-b was the second device made, so its id is 2.
        vault.succeed(
            "btrfs replace start -B 2 /dev/mapper/array-b /mnt/array",
            "btrfs balance start -dconvert=raid1,soft -mconvert=raid1,soft /mnt/array",
            "btrfs scrub start -B /mnt/array",
            "umount /mnt/array",
        )
        reboot()
        vault.wait_for_unit("array-modes.service")
        vault.fail("btrfs filesystem show /srv/music | grep -qi missing")
        assert vault.succeed("cat /srv/music/f").strip() == "x"
  '';
}
