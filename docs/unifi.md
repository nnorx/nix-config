# UniFi controller

Runs on core5 as two pinned containers, the Network Application and its
MongoDB, under rootless Podman as `unifi`, a system user owning only their
data. Only the application reaches the database. The published ports are host
sockets, which core5's firewall admits. See
[`modules/unifi.nix`](../modules/unifi.nix).

It manages the Flex switch and the U7 Pro. Its database holds adoption state,
SSIDs, PSKs, VLAN assignments and port profiles, none of which are in this repo
under any approach, which makes [backups](#backups) the part that matters.

## The UI

`https://unifi.<domain>`, through core5's proxy
([network.md](network.md#web-services)), from the admin machines alone, never
a tunnel peer. Its own port, `ports.unifiUi`, is on core5's loopback, which an
SSH tunnel reaches when the proxy is down:

```bash
ssh -L <port>:127.0.0.1:<port> core5    # then https://localhost:<port>
```

## Containers rather than `services.unifi`

Decided on evidence rather than taste. Both `unifi` and `mongodb` are unfree
(Ubiquiti's EULA and the SSPL), so Hydra does not build them and
`cache.nixos.org` does not carry them. The module path would mean core5
compiling MongoDB from source, CI attempting the same inside its timeout,
and the result being pushed to a *public* Cachix, which is redistribution of
both.

It also decouples controller upgrades from `nix flake update`. UniFi's database
migrations are one-way, so a lock bump that moved the controller would leave a
generation rollback facing a newer schema with an older binary, which does not
start.

MongoDB 5+ requires ARMv8.2-A. The Pi 5's Cortex-A76 has it and the Pi 4's
Cortex-A72 does not, so this cannot move to core4 or lifeline without changing
database.

## First login

**Take the local admin option, not a Ubiquiti account.** Signing in with a UI
account ties the controller to their cloud, which is the thing moving off Google
was meant to avoid. If it happens by accident the association lives in the
database, so the fix is to stop both containers, empty `/var/lib/unifi/db` *and*
`/var/lib/unifi/config`, and start again. Emptying `db` matters as much as
`config`: the MongoDB init hook only runs against an empty data directory, and
that is what recreates the application user.

Then two settings, neither expressible in Nix because they live in the
controller's own database:

1. Settings > System: turn **off** Remote Management and Analytics. Otherwise
   Google's telemetry has been swapped for Ubiquiti's.
2. Settings > System > Backups: set a schedule. See
   [the automated copy](#the-automated-copy) for what its interval costs.

The inform host is not a third: `modules/unifi.nix` seeds `system_ip`, and
the database settings when missing, before every start.

## Backups

Adoption state, SSIDs, PSKs and VLAN assignments live in MongoDB. The controller
writes its own backups to `/var/lib/unifi/config/data/backup/`, owned by
`unifi`. By hand, on core5:

```bash
sudo tar -C /var/lib/unifi/config/data -c backup > ~/unifi-backup-$(date +%F).tar
```

**Treat those as sensitive.** They contain Wi-Fi PSKs and device credentials, so
they do not belong in this repo or any public location.

### The automated copy

[`modules/unifi-backup.nix`](../modules/unifi-backup.nix) takes the newest file
the controller wrote, encrypts it to the `nick` age recipient, and pushes it to
a private repo. A daily timer on core5, and a no-op when the newest backup is
one it has already pushed. The mechanics are in
[`modules/offbox-push.nix`](../modules/offbox-push.nix), shared with
[Home Assistant's copy](home-assistant.md#backups).

It does not make a backup of its own. The controller's `.unf` is the format its
restore flow expects, and a `mongodump` would be a second, unsupported path
into a database whose migrations are one-way. The module's only job is moving
a file that already exists off the host that holds the original.

**It depends on the controller's own schedule**, and the schedule's interval
bounds how stale the off-box copy can be: on a monthly schedule, a change made
on the 2nd is not off the box until the 1st of the following month. The
schedule is daily, and `maxAgeDays` in `modules/unifi-backup.nix` assumes so:
change the two together. Until the
first scheduled run, `config/data/backup/autobackup/` is empty and the unit
fails loudly saying so, rather than exiting cleanly on nothing.

Two things on that settings page are easy to misread:

- **The tooltip's path is wrong for this install.** It names
  `/var/lib/unifi/backup/autobackup`, the location on a Debian package install,
  which does not exist in this container. The real directory is
  `/config/data/backup/autobackup`, on the volume, so scheduled files survive
  the container being recreated.
- **Enabled is not the same as having run.** `logs/backup.log` records every
  run. On 2026-09-12 it held three, all manual exports, beside a schedule that
  had been switched on after its first possible run time and so had never
  fired.

**Backup Retention: Settings Only** is the right choice. It keeps a backup
around 30 KB, and settings are what a rebuild needs; statistics history is not.

age encryption needs only the public half of the key, so core5 holds nothing
that can read these back. That is what makes a private repo an acceptable
destination for a file carrying Wi-Fi PSKs: the destination is untrusted by
construction, and the private half is in the password manager and
`~/.config/sops/age/keys.txt`.

The deploy key has write access and core5 can read it, so a compromised core5
could push to the backup repo. It cannot erase what is already there: a ruleset
on `nnorx/homelab-state` blocks force-pushes and deletion of the default branch,
with no bypass actors, so the history this copy exists for survives the host it
exists to outlive. Verified on 2026-09-12 by a force-push from the owner's own
token, which was rejected.

The plaintext hash is what decides whether to commit, not the encrypted blob.
The timer runs daily while the controller writes a new file only on its own
schedule, and age uses a fresh ephemeral key per run, so the same file encrypts
differently every time. Comparing ciphertext would re-commit an already-pushed
backup every day.

**Alerts.** A failed run sends a push notification, and each successful run
pings healthchecks.io, which alerts if a day passes without one, so a push that
quietly stopped happening is caught too (`modules/alerts.nix`). A controller
that stopped writing backups is caught as well: a newest backup more than two
days old fails the run. `systemctl status unifi-backup` on core5 has the
details.

Whether the repo's commit history could also show a stopped pipeline is not
yet confirmed. If the
controller writes a byte-different file on every run, as it probably does since
the archive records when it was made, every scheduled run produces a commit,
and a repo quiet for longer than one interval means the pipeline is broken. If
identical settings produce identical files, commits happen only on real changes
and a quiet repo proves nothing. Two consecutive scheduled files with different
hashes and no config change between them settles it.

### Restoring

`nix run .#unifi-drill` on forge rehearses this in a VM: core5's controller,
from `modules/unifi.nix` on its pinned images, with a fresh database. Its only
network is the UI, on forge's loopback, since a restored controller knows the
real devices.

**`latest` is not always the one you want.** After a rebuild or a controller
reset, the new controller's first scheduled backup is of an empty config, and
the timer pushes it over the good one. Every earlier version is still in the
repo's history, and the ruleset above is what guarantees that:

```bash
git clone git@github.com:nnorx/homelab-state.git && cd homelab-state
git log --format='%h %ad %s' --date=short -- unifi/latest.unf.age
git show <commit>:unifi/latest.unf.age > pick.unf.age
age --decrypt --identity ~/.config/sops/age/keys.txt pick.unf.age > restore.unf
```

Pick the last commit from before the loss, not the newest. On a rebuilt core5,
`systemctl stop unifi-backup.timer` until the restore is done keeps an empty
controller's backup from landing on top in the meantime.

Restore `restore.unf` in the drill's setup wizard, or on a fresh core5 in
Settings > System > Backups > Restore, then log in as the backup's admin:

| Check | Expected |
| --- | --- |
| The site | there |
| Devices | the switch and the AP, offline in the drill |
| Settings > Networks | each network, with its VLAN |
| Settings > WiFi | each SSID, on its network |
| `curl -m 5 http://1.1.1.1` on the drill's console | fails |

Then delete `restore.unf`, which holds the PSKs in the clear. On core5, expect
to re-adopt: a restore brings back the saved device config, which is the thing
that stranded the switch on 2026-09-04, so read the re-adoption section below
before assuming it will come back clean.

## Upgrading

forge checks both pins against their registries weekly
([night-shift.md](night-shift.md#weekly-jobs)) and drafts an issue while either
is behind: a tag rebuilt since it was pinned, which is how base-image security
fixes arrive, or a newer controller release. A newer MongoDB line is listed there
but does not count, since it is a database change to make on purpose. It
never moves a pin.

Change the digest in `modules/unifi.nix`. Get the new one with:

```bash
nix run nixpkgs#skopeo -- inspect --format '{{.Digest}}' \
  docker://lscr.io/linuxserver/unifi-network-application:<version>
```

Read Ubiquiti's release notes first. Downgrading needs a restore from backup,
not a generation rollback, because the migrations are one-way.

## Device firmware

**Keep "Device auto-update" off** (UniFi Devices > Device updates & settings).
It is controller state, so check it after a restore. When a scheduled download
fails, the switch restarts and is told to update again, dropping every wired
link for the whole hour. `LinkFlapping` reports it;
`/var/lib/unifi/config/logs/server.log` on core5 names the device.

The Flex switch also powers all three Pis, so update it on its own evening,
with a client pointed at a public resolver first, and expect every Pi to
hard-reset.

**The devices cannot reach the internet.** gate drops everything out `wan`
from `servers` that is not one of the fleet's hosts, NTP aside
([privacy.md](privacy.md#core5), "UniFi"). The controller still sees new
firmware, from core5, and falls back to serving the device a copy of its own,
but the switch has stalled on that copy, so an upgrade needs the chain flushed
while it runs. On gate:

```bash
sudo nft flush chain inet nixos-fw servers-egress   # the switch and AP can reach the internet
# upgrade the device from the controller, and wait for it to come back
sudo systemctl reload nftables                      # back to fleet-only
```

Reload as soon as the device is back, since until then anything on `servers`
reaches the internet. A gate deploy that changes the ruleset reloads it too,
so the flush also ends there.

Time is not affected. The devices keep NTP to the internet, from the pool
their firmware defaults to or from the servers set under Settings > System >
Advanced, so either works. Their DNS is the Pis, on `servers` itself; a
public resolver set on a device here would be dropped.

## Re-adopting the Flex switch

The switch became unadoptable on 2026-09-02 and stayed that way. Three
independent blockers, each of whose obvious fix needs one of the others already
cleared, which is why this needs a deliberate order rather than an attempt.

1. Its stored inform URL pointed at a retired address that no longer exists
2. Device SSH is disabled on it, so `set-inform` cannot repair that in place,
   and enabling device SSH is itself a setting pushed over inform
3. Its management rides the untagged native VLAN

**A reset device needs a pool to come back on, and there is not one by
default.** `servers` deliberately carries no DHCP pool, for the reasons in
[network.md](network.md). So step 0 is merging one back, temporarily, in
`lib/net.nix`:

```nix
      pool = {
        first = "192.168.20.100";
        last = "192.168.20.100";
      };
```

Without it a factory-defaulted UniFi device gets no lease and falls back to its
built-in `192.168.1.20`, which gate does not address. With it, Kea also answers
the client VLANs' requests on `lan0`. So the pool is one address, which the
device holds, and gate starts with it only once the Wi-Fi is down.

Then:

1. **Remove the device in the controller first**, then factory reset it. A
   device the controller still knows is re-adopted within seconds with its
   saved config, which removing deletes.

   Hold reset until the LED changes, roughly ten seconds. **Watch the LED, not
   the clock: white means it worked, blue means it did not.** A short press only
   reboots, and the two are easy to confuse because both make the device drop
   and return.
2. Once the SSIDs are gone, deploy gate with the pool, wired to its `lan1`.
3. Adopt the switch in the controller. Discovery is L2 and everything shares a
   VLAN now, so it appears on its own.
4. **Change no native network on any port.** Add only the client VLANs,
   tagged, to gate's uplink port and the AP's port, which is what SSIDs need.
   Everything else stays on the factory default. Setting a port's native network
   to the `servers` network object splits its traffic onto VLAN 20, away from
   the switch's own management and every port still on the default.
5. Remove the pool and deploy gate, then set the statics: switch `.2`, AP `.3`.
   Set earlier, they free the pool's address for a Wi-Fi client. Kea still
   counts the old lease, a full pool to `DhcpPoolLow`. On gate:

   ```bash
   for s in 'subnet[20].assigned-addresses' 'subnet[20].pool[0].assigned-addresses'; do
     echo "{\"command\":\"statistic-remove\",\"arguments\":{\"name\":\"$s\"}}" | sudo nc -U -N /run/kea/kea-dhcp4.socket
   done
   sudo systemctl restart prometheus-kea-exporter
   ```

### While working

A factory-default UniFi device beacons for a controller on **UDP 10001** every
few seconds. A switch sending only STP and LLDP, with no DHCP and no beacon, is
not waiting for adoption however default it looks:

```bash
ssh gate 'tcpdump -i lan0 -nn -e ether host <switch-mac>'
```

That answers it in twenty seconds and is worth reaching for before trying
another reset.

**A config change made while the controller cannot reach a device is queued, not
lost.** It applies whenever contact resumes, which may be much later and during
something unrelated. On 2026-09-04 a port profile set while core5 was down
landed minutes afterwards, mid-way through an unrelated gate deploy, and flipped
that port from tagged to untagged between two packet captures. It looked exactly
like the deploy had broken the network. If a change appears not to have applied,
assume it is pending rather than lost, and do not stack another change on top
of it.

Do not reassure yourself that port profiles live in the controller and come back
on adoption. They do, and on 2026-09-04 that was the problem rather than the
consolation: the saved profiles were what kept stranding the switch, and
discarding them via Remove is what finally broke the loop.
