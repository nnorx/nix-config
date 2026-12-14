# vault

The NAS: a Ryzen desktop tower with no integrated graphics, its system on a
SATA SSD, on switch port 4. It deploys by hand with `nrs`, as gate does. Its
disk unlocks at boot through Tang on core5 or lifeline, or by the passphrase
at a console.

## Firmware

From the vendor's optimized defaults. A firmware update, from a stick in the
board's FlashBack port, takes 10 to 15 minutes and resets all of these.

| Setting | Value | Why |
|---|---|---|
| Restore AC Power Loss | Power On | Back after an outlet cycle |
| ErP Ready | Disabled | Wake-on-LAN from soft-off |
| Power On By PCI-E | Enabled | The same |
| Realtek LAN, HD Audio | Disabled | The Intel port is the one in use |
| Global C-state Control | Enabled | Idle power |
| Power Supply Idle Control | Typical Current Idle | Avoids Ryzen idle hangs under Linux |
| Ai Overclock Tuner | Auto | Memory at its standard speed |
| Launch CSM, Fast Boot | Disabled | UEFI only; the keyboard works at POST |
| Wait For 'F1' If Error | Disabled | A headless boot never stops for a key |
| TPM Device Selection | Firmware TPM | |

After an update, answer the firmware TPM prompt **Y**: N brings it back on
every boot, where a headless boot waits on it.

## Install

From forge against the recovery ISO, as laptop.md's steps 1, 2 and 7, with
`vault` for `forge`:

- The ISO boots on gate's `lan1`, since servers has no DHCP; `ip -br a` on
  its console gives the address.
- The SSD's `/dev/disk/by-path` name, checked against `lsblk`, goes in
  `hosts/vault/disko.nix`. disko formats every disk it declares, so the data
  drives are not in it.
- The passphrase is words, since it is typed at a US-layout console.
- First boot is on switch port 4: type the passphrase and log in as `vault`
  at once. Then bind it to Tang and back up the header.

## Unlocking

clevis holds a binding in the LUKS header, to core5 and lifeline with a
threshold of one. In the initrd, `clevisLuksAskpass` answers the passphrase
prompt from whichever answers, retrying while the prompt stays open. Tang's
URLs are addresses, so neither DNS nor gate is involved. Typing the
passphrase instead needs a graphics card fitted.

**Binding**, on vault. clevis shows each server's thumbprint, core5's first;
trust it only if it names a file, less `.jwk`, in that Pi's
`sudo ls /var/lib/private/tang`. tangd makes its keys at its first request,
so `curl` each Pi's `/adv` once first. `<port>` is `ports.tang`.

```zsh
sudo clevis luks bind -d /dev/disk/by-partlabel/disk-system-luks sss \
  '{"t":1,"pins":{"tang":[{"url":"http://<core5>:<port>"},{"url":"http://<lifeline>:<port>"}]}}'
sudo clevis luks list -d /dev/disk/by-partlabel/disk-system-luks
```

A reinstalled Pi has new keys: renew with `clevis luks regen -d <device> -s
<slot>`, checking the thumbprint again, then `systemctl start
fleet-tang-binding`. Renumbering vault or a Pi means binding again.

**The header backup** follows any change to a keyslot or the binding, into
the password manager beside the passphrase. `cryptsetup luksHeaderBackup`
writes it read-only; `luksHeaderRestore` puts it back.

**Drills**, after binding, after an `nrs` whose brief shows the boot path
changing, and after a change to Tang:

| Before rebooting vault | Expected |
|---|---|
| Nothing | The prompt clears itself within seconds |
| `systemctl stop tangd.socket` on core5 | Unlocks through lifeline |
| The same on lifeline, core5 started | Unlocks through core5 |
| Both stopped | The prompt waits; starting either unlocks it |

A boot-path `nrs` goes behind `deploy-guard arm`, as on gate
([recovery.md](recovery.md#deploy-guard)).

## The array

Two drives, partitions `array-a` and `array-b`, LUKS2 under one btrfs
raid1, unlocked by `/var/lib/nas-keys/array.key` or, in a second slot, the
system disk's passphrase.

**Making it**, as root, before the first `nrs` with `array.nix`:

```zsh
install -d -m 0700 /var/lib/nas-keys
dd if=/dev/urandom of=/var/lib/nas-keys/array.key bs=4096 count=1 status=none
chmod 0400 /var/lib/nas-keys/array.key
```

For each drive, `<m>` its label (`luksAddKey` asks for the passphrase;
the header goes to the password manager):

```zsh
printf 'label: gpt\nname=<m>\n' | sfdisk /dev/<disk>
cryptsetup luksFormat --key-file /var/lib/nas-keys/array.key /dev/disk/by-partlabel/<m>
cryptsetup luksAddKey --key-file /var/lib/nas-keys/array.key /dev/disk/by-partlabel/<m>
cryptsetup open --key-file /var/lib/nas-keys/array.key /dev/disk/by-partlabel/<m> <m>
cryptsetup luksHeaderBackup /dev/disk/by-partlabel/<m> --header-backup-file /root/<m>.header
```

```zsh
mkfs.btrfs -L array -d raid1 -m raid1 /dev/mapper/array-a /dev/mapper/array-b
mount --mkdir /dev/mapper/array-a /mnt/array
btrfs subvolume create /mnt/array/{photos,drive,music,phones,backups,snapshots}
umount /mnt/array
```

**A drive fails**: the array stays unmounted. Order the new drive before
writing to one copy, and disconnect the failed one. Make the new one as
above under the failed one's label (`<new>`), opening it alone; `<ok>`, the
survivor, is open from boot:

```zsh
mount --mkdir -o degraded /dev/mapper/<ok> /mnt/array
btrfs filesystem show /mnt/array
btrfs replace start -B <missing id> /dev/mapper/<new> /mnt/array
btrfs balance start -dconvert=raid1,soft -mconvert=raid1,soft /mnt/array
btrfs scrub start -B /mnt/array
umount /mnt/array
```

Then reboot: every `/srv` mount comes back.

## Snapshots and scrub

| Timer | When | Does |
|---|---|---|
| `btrbk` | 02:30 | Read-only snapshots of `photos`, `drive`, `music` and `phones` as `/srv/snapshots/<subvolume>.<time>`, kept 14 daily and 8 weekly |
| `btrfs-scrub@srv-top` | 09:00, each month's first Monday | Reads both drives whole, repairing a bad copy from the other |

Both use `/srv/top`, the volume's top level, so neither runs with the array
unmounted. As root, `btrfs scrub status /srv/top` shows the last scrub, and
`cp -a --reflink=auto` restores from a snapshot.

## Offsite drives

Two USB drives, `offsite-a` and `offsite-b`, rotated, one always offsite.
Plugging one in runs `offsite-drive@<label>` (offsite.nix), and ntfy says
when it has finished: unplug it, and swap them over. Plug in once vault is
up: a drive there at boot can take a kernel name that smartctl's exporter
watches.

**The keys**, once, as root. The password goes to the password manager too
(keys.md):

```zsh
dd if=/dev/urandom of=/var/lib/nas-keys/offsite.key bs=4096 count=1 status=none
chmod 0400 /var/lib/nas-keys/offsite.key
(umask 077; head -c 32 /dev/urandom | base64 > /var/lib/nas-keys/restic-drive.password)
```

**Preparing a drive**, `<d>` its label, `<disk>` the one `lsblk -d -o
NAME,SIZE,TRAN,MODEL` shows as `usb`. Without a PASSED from `smartctl -H`
(or `-d sat`), every run refuses it. `luksFormat` asks for the drive's
passphrase, which goes to the password manager:

```zsh
smartctl -H /dev/<disk>
printf 'label: gpt\nname=<d>\n' | sfdisk /dev/<disk>
udevadm settle
cryptsetup luksFormat --label <d> /dev/disk/by-partlabel/<d>
cryptsetup luksAddKey /dev/disk/by-partlabel/<d> /var/lib/nas-keys/offsite.key
cryptsetup open --key-file /var/lib/nas-keys/offsite.key /dev/disk/by-partlabel/<d> <d>
mkfs.ext4 /dev/mapper/<d>
mount --mkdir /dev/mapper/<d> /mnt/<d>
restic init -r /mnt/<d>/restic --password-file /var/lib/nas-keys/restic-drive.password
umount /mnt/<d>
cryptsetup close <d>
```

Then unplug it and plug it back in. The first run copies everything.

**Restoring**, on any Linux machine, with the passphrase and the password.
Each subvolume is at `/run/offsite/source/<subvolume>` in the snapshots:

```zsh
cryptsetup open --readonly /dev/disk/by-label/<d> <d>
mount --mkdir -o ro /dev/mapper/<d> /mnt/<d>
restic -r /mnt/<d>/restic --no-lock snapshots
restic -r /mnt/<d>/restic --no-lock restore latest --include /run/offsite/source/<subvolume> --target <dir>
```

## Photos

Immich (immich.nix), at `https://photos.<domain>` from trusted
([network.md](network.md#web-services)), starts when the array mounts and runs
only with it. The first account made on its page is the admin.

| What | Where | Backed up |
|---|---|---|
| Originals | `/srv/photos/library/<user>/<YYYY>/<YYYY-MM-DD>/` | Yes |
| Database | Postgres on the SSD | As dumps, nightly at 02:00, in `/srv/photos/backups` |
| Thumbnails, transcodes | `/var/lib/immich-derived` | No: regenerated |

**Restoring**: `/srv/photos` back from a drive with Immich stopped, then a
dump, as root. Immich's "Restore database backup" fails here: only Postgres's
superuser may create the `vector` and `vchord` extensions. A failed load
changes nothing:

```zsh
systemctl stop immich-server
zcat /srv/photos/backups/<dump>.sql.gz | sed "s/SELECT pg_catalog.set_config('search_path', '', false);/SELECT pg_catalog.set_config('search_path', 'public, pg_catalog', true);/" | sudo -u postgres psql -d immich --single-transaction -v ON_ERROR_STOP=1 -q -o /dev/null
systemctl start immich-server
```

Then in Immich, Job Queues, "Generate Thumbnails".

## Music

Navidrome (navidrome.nix), at `https://music.<domain>` from trusted, speaks
the Subsonic API to phone clients, which stream and keep offline copies. It
starts when the array mounts and runs only with it, reading `/srv/music`
read-only through the `array` group. The first account made on its page is
the admin. Nothing leaves vault on its account.

| What | Where | Backed up |
|---|---|---|
| Music | `/srv/music`, written over SFTP | Yes |
| Database | `/var/lib/navidrome` on the SSD | As backups, nightly at 02:00, 14 kept, in `/srv/music/.navidrome` |
| Password key | `/var/lib/navidrome/password-key.env`, made at first start | No |

**Restoring**: `/srv/music` back from a drive, then, with Navidrome stopped,
`navidrome-cli backup restore -b <navidrome_backup_*.db>` (on a new SSD,
after one start, which makes the database it replaces). The key encrypts the
logins' passwords in the database: one restored without it refuses every
login until each is set again with `navidrome-cli user edit -u <user>
--set-password`.

## Drive

OpenCloud (opencloud.nix), at `https://drive.<domain>` from trusted and
forge's tunnel, runs only with the array mounted; after its first `nrs`,
`sudo systemctl start opencloud`. The `admin` login's first password is
`opencloud-admin-password` in sops.

| What | Where | Backed up |
|---|---|---|
| Files, metadata in extended attributes | `/srv/drive/files` | Yes |
| Accounts, shares, Spaces, config | `/srv/drive/state` | Yes |
| Thumbnails, search index | `/var/cache/opencloud` | No |

`state/config/opencloud.yaml` holds the JWT, machine-auth and transfer
secrets, so they go wherever the array's snapshots and offsite copies go. Any
account may make a public link; it opens only where the site does.

**Importing**, as OpenCloud's user, which alone sets its attributes, into a
user's folder, there from their first login. The folder is watched:

```zsh
sudo rsync -a --chown=opencloud:opencloud <from>/ /srv/drive/files/users/<user>/<folder>/
```

**Restoring**: both folders from one snapshot, then the search index
(`SEARCH_GRPC_ADDR` in `systemctl show -P Environment opencloud`):

```zsh
systemctl stop opencloud
rm -r /srv/drive/files /srv/drive/state
cp -a --reflink=auto /srv/snapshots/drive.<time>/{files,state} /srv/drive/
systemctl start opencloud
sudo -u opencloud OC_CONFIG_DIR=/srv/drive/state/config opencloud search index --all-spaces --insecure --endpoint <port>
```

**Logs**: Immich's, Navidrome's and OpenCloud's lines stay on vault, root's
alone: `sudo journalctl --namespace=library -u <unit>`.
