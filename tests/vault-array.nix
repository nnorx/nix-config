# vault's array (hosts/vault/array.nix), made and repaired with
# docs/vault.md's commands: both drives unlock from the key file after the
# root mounts, every subvolume mounts, and only vault's user reaches the
# shared ones. btrbk snapshots and prunes, and the scrub runs. With a drive
# gone, vault boots with the array unmounted and neither runs, and the
# runbook's replace onto a new drive brings it back whole. fleet-btrfs
# reports each state as ArrayDegraded and ScrubStale read it.
{ ... }:
let
  shared = [
    "music"
    "phones"
  ];
  # Their owners are Immich's and OpenCloud's to set (tests/vault-immich.nix,
  # tests/vault-opencloud.nix).
  taken = [
    "photos"
    "drive"
  ];
  closed = [
    "backups"
    "snapshots"
  ];
  array = ../hosts/vault/array.nix;
  subvolumes = shared ++ taken ++ closed;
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
      # A missing drive is given up on in 30s, not the default 90. A present
      # one can take 10s to open and scan, so less fails at random.
      systemd.settings.Manager.DefaultDeviceTimeoutSec = lib.mkForce "30s";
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

    def state():
        vault.succeed("systemctl start fleet-btrfs.service")
        return vault.succeed("cat /run/fleet-metrics/array.prom")

    def present(text, a, b):
        assert f'fleet_array_device_present{{device="array-a"}} {a}' in text, text
        assert f'fleet_array_device_present{{device="array-b"}} {b}' in text, text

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
        for name in "${toString subvolumes} top".split():
            vault.succeed(f"findmnt /srv/{name}")
        vault.succeed("btrfs filesystem df /srv/music | grep 'Data, RAID1'")
        vault.succeed("echo -n supersecret | cryptsetup open --test-passphrase /dev/disk/by-partlabel/array-a -")

    with subtest("fleet-btrfs: mounted, both present, each one's counters"):
        s = state()
        assert "fleet_array_mounted 1" in s, s
        present(s, 1, 1)
        for m in ("array-a", "array-b"):
            for kind in ("write_io", "read_io", "flush_io", "corruption", "generation"):
                assert f'fleet_array_device_errors{{device="{m}",kind="{kind}"}} 0' in s, s
        assert "scrub" not in s, s

    with subtest("vault's user writes the shared subvolumes; diag reads nothing"):
        for name in "${toString shared}".split():
            vault.succeed(f"runuser -u vault -- sh -c 'umask 022; echo x > /srv/{name}/f'")
            vault.fail(f"runuser -u diag -- ls /srv/{name}")
            vault.fail(f"runuser -u diag -- cat /srv/{name}/f")
        for name in "${toString closed} top".split():
            vault.fail(f"runuser -u vault -- ls /srv/{name}")

    with subtest("btrbk: a read-only snapshot of each data subvolume, pruned past retention"):
        vault.succeed("systemctl list-timers btrbk.timer | grep -q btrbk.service")
        # Snapshots of music as btrbk names them: yesterday's is within its
        # 14 days, a year's is past its 8 weeks.
        kept = vault.succeed("date -d yesterday +%Y%m%dT%H%M").strip()
        pruned = vault.succeed("date -d '1 year ago' +%Y%m%dT%H%M").strip()
        for t in (kept, pruned):
            vault.succeed(f"btrfs -q subvolume snapshot -r /srv/music /srv/snapshots/music.{t}")
        today = vault.succeed("date +%Y%m%d").strip()
        vault.succeed("systemctl start btrbk.service")
        s = state()
        now = int(vault.succeed("date +%s"))
        for name in ("photos", "drive", "music", "phones"):
            line = f'fleet_array_snapshot_last_timestamp_seconds{{subvolume="{name}"}} '
            taken = [int(l.removeprefix(line)) for l in s.splitlines() if l.startswith(line)]
            assert len(taken) == 1 and abs(now - taken[0]) < 600, s
        for name in ("photos", "drive", "music", "phones"):
            vault.succeed(
                f"for s in /srv/snapshots/{name}.{today}T*; do btrfs property get -ts $s ro | grep -qx ro=true || exit 1; done"
            )
        vault.succeed(f"grep -qx x /srv/snapshots/music.{today}T*/f")
        vault.succeed(f"test -e /srv/snapshots/music.{kept}")
        vault.fail(f"test -e /srv/snapshots/music.{pruned}")
        vault.fail("ls /srv/snapshots | grep -q '^backups'")

    with subtest("the monthly scrub: its timer, and a run over the array"):
        vault.succeed("systemctl list-timers btrfs-scrub@srv-top.timer | grep -q btrfs-scrub@srv-top.service")
        vault.succeed("systemctl start btrfs-scrub@srv-top.service")
        vault.wait_until_fails("systemctl is-active btrfs-scrub@srv-top.service", timeout=60)
        assert vault.succeed("systemctl show -P Result btrfs-scrub@srv-top.service").strip() == "success"
        vault.succeed("btrfs scrub status /srv/top | grep -q 'no errors found'")
        assert 'fleet_array_scrub_last_end_timestamp_seconds{result="completed"}' in state()

    with subtest("a drive gone: vault boots, the array stays unmounted, nothing runs on it"):
        vault.succeed("sfdisk -q --part-label /dev/vdc 1 gone")
        reboot()
        vault.wait_until_succeeds("! systemctl list-jobs | grep -q srv-", timeout=60)
        for name in "${toString subvolumes} top".split():
            vault.fail(f"mountpoint -q /srv/{name}")
        vault.fail("runuser -u vault -- touch /srv/music/f")
        vault.fail("systemctl is-active array-modes.service")
        # Together, so they wait out the missing drive's timeout once.
        vault.fail("systemctl start btrbk.service btrfs-scrub@srv-top.service")
        for unit in ("btrbk", "btrfs-scrub@srv-top"):
            assert vault.succeed(f"systemctl show -P ExecMainStartTimestampMonotonic {unit}.service").strip() == "0"
        vault.fail("find /srv/top /srv/snapshots -mindepth 1 | grep -q .")
        # From the survivor and the root, not /srv: the scrub still shows.
        s = state()
        assert "fleet_array_mounted 0" in s, s
        present(s, 1, 0)
        assert "fleet_array_device_errors" not in s, s
        assert '{result="completed"}' in s, s

    with subtest("the runbook's replace onto a new drive: whole again"):
        make("vdd", "array-b")
        vault.succeed("mount --mkdir -o degraded /dev/mapper/array-a /mnt/array")
        vault.succeed("btrfs filesystem show /mnt/array | grep -qi missing")
        # The new drive is open under its label, but not yet in the array.
        present(state(), 1, 0)
        # array-b was the second device made, so its id is 2.
        vault.succeed(
            "btrfs replace start -B 2 /dev/mapper/array-b /mnt/array",
            "btrfs balance start -dconvert=raid1,soft -mconvert=raid1,soft /mnt/array",
            "btrfs scrub start -B /mnt/array",
        )
        present(state(), 1, 1)
        vault.succeed("umount /mnt/array")
        reboot()
        vault.wait_for_unit("array-modes.service")
        vault.fail("btrfs filesystem show /srv/music | grep -qi missing")
        assert vault.succeed("cat /srv/music/f").strip() == "x"
        s = state()
        assert "fleet_array_mounted 1" in s, s
        present(s, 1, 1)
  '';
}
