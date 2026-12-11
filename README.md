# nix-config

Reproducible configuration for a small homelab: a NixOS fleet of three
Raspberry Pis and an x86 router, plus Home Manager for the machines I develop
on. One flake, shared modules, and a single source of truth for network
addressing.

## The fleet

| Host | Hardware | Address | Role |
|---|---|---|---|
| **gate** | CWWK N100, 4x Intel i226 | `.1` in every segment | The router. nftables, NAT, Kea DHCP on every client VLAN, its own recursive Unbound, and WireGuard for remote access |
| **core4** | Raspberry Pi 4 (8GB) | 192.168.20.32 | AdGuard Home + Unbound, node_exporter, DNS metrics |
| **lifeline** | Raspberry Pi 4 | 192.168.20.11 | AdGuard Home + Unbound, node_exporter, DNS metrics. An independent second DNS path |
| **core5** | Raspberry Pi 5, NVMe | 192.168.20.49 | Home Assistant, UniFi controller, the metrics store, alerting and Grafana, Docker |
| **vault** | Ryzen desktop, SATA SSD | 192.168.20.40 | The NAS. Its disk unlocks through Tang on core5 or lifeline; deployed by hand |

```
   internet ── modem ── gate ─┬─ lan1 ── wired machine        (untagged trusted)
                              │
                              └─ lan0 ── Flex switch ─┬─ core4, lifeline, core5, vault
                                  802.1Q trunk        └─ U7 Pro ── tagged SSIDs
                                  untagged = servers
```

Alongside the fleet, **forge** is a Framework 16 laptop running NixOS as a
desktop: Plasma, Steam, LUKS and Secure Boot. It is not a server and does not
share `hosts/common`; see [docs/laptop.md](docs/laptop.md).

[docs/network.md](docs/network.md) describes the network: seven segments, the
trunk, DNS, and what stays out of this public repo. Addressing lives in
[`lib/net.nix`](lib/net.nix) alone, reaching every host through `specialArgs`,
and [`modules/net-assertions.nix`](modules/net-assertions.nix) fails the build
if it stops agreeing with itself.

## Layout

```
flake.nix              Inputs and the host table
lib/mk.nix             Host and home builders
lib/images.nix         Boot images
lib/net.nix            Network topology: segments, addresses, NICs, ports
lib/ssh-keys.nix       Admin machines' SSH public keys, one per machine
lib/deploy-keys.nix    Their keys for the Pis' deploy login, one per machine
lib/wireguard-keys.nix WireGuard public keys: gate and each remote peer
lib/claude-sandbox.nix Claude Code's sandbox policy, in user and managed settings
.sops.yaml             Which age keys can decrypt which secrets
secrets/               Per-host encrypted secrets

hosts/
  common/              Fleet-wide: locale, users, addressing, deploy aliases
    pi.nix             Pi-only boot and SD-card layout
    resolver.nix       AdGuard + Unbound, on each host in net.resolvers
  core4/ lifeline/     The resolvers
  core5/               Home Assistant, UniFi, metrics and alerting, NVMe root
  gate/                The router
    routing.nix        VLANs, NAT, firewall policy, Kea
    wireguard.nix      Remote peers and what each may reach
    govee.nix          Home Assistant's Govee scan routed into iot
    ddns.nix           Keeps the WAN address in DNS on Cloudflare
  forge/               The laptop: disko layout, Secure Boot, NVIDIA, Plasma,
                       the night shift

modules/
  adguardhome.nix      AGH in front of Unbound: privacy settings, blocklists,
                       its counts for the metrics store
  unbound.nix          Recursive resolver, DNSSEC, cache persistence, exporter
  unifi.nix            Controller as two pinned containers
  unifi-backup.nix     Its state, pushed off-box (core5 only)
  home-assistant.nix   Home Assistant, native, from unstable (core5 only)
  home-assistant-backup.nix  Its state, pushed off-box (core5 only)
  offbox-push.nix      Both pushes: newest backup, age-encrypted, to a private repo
  alerts.nix           Push notifications and heartbeats for the jobs above and upgrades
  metrics.nix          VictoriaMetrics and Grafana, scraping the fleet (core5 only)
  blackbox.nix         Its probes: resolvers, pings out, and the services over HTTPS and in public DNS
  dashboards.nix       Its Grafana dashboards, Fleet, DNS, DHCP and Alerting, in reading order
  node-exporter.nix    Host metrics and host-status facts, on each scraped host
  firewall.nix         Default-deny. SSH scoped per interface, never globally
  ssh.nix              Key-only auth, modern crypto
  fail2ban.nix         Brute-force protection
  deploy-guard.nix     Automatic rollback for reboots that go wrong (gate, vault)
  net-assertions.nix   Consistency checks for lib/net.nix
  sops-assertions.nix  Every declared secret is in its host's sops file
  baseline.nix         Nix settings, caches, sysctl hardening, gc, journald
  docker.nix           Docker daemon (core5 only)

home/                  Home Manager. common.nix everywhere, default.nix on dev
                       hosts (adds dev-tools, ssh agent, Claude Code)
pkgs/                  night-shift, preflight, cve-scan, dns-top-domains
tests/                 VM tests (tests/default.nix) and fixtures
docs/                  Runbooks, see below
scripts/               What the apps run
.github/workflows/     Evaluation gate, binary cache builds, weekly lock bumps
```

## Runbooks

| | |
|---|---|
| [network.md](docs/network.md) | The network as it is: segments, trunk, DNS, policy |
| [router.md](docs/router.md) | gate's hardware, WAN, DNS checks and remote access |
| [pi-install.md](docs/pi-install.md) | Flashing a Pi, NVMe migration, EEPROM boot order |
| [recovery.md](docs/recovery.md) | deploy-guard, generation rollback, the rescue USB |
| [unifi.md](docs/unifi.md) | Controller, backups, adopting and re-adopting devices |
| [home-assistant.md](docs/home-assistant.md) | First run, phones, adding integrations, upgrades |
| [laptop.md](docs/laptop.md) | Installing forge, enabling Secure Boot, preparing for Windows |
| [vault.md](docs/vault.md) | The NAS: firmware, install, Tang binding and drills |
| [observability.md](docs/observability.md) | The metrics and alerting stack: what runs, access, and what to do when an alert fires |
| [night-shift.md](docs/night-shift.md) | Agents on forge, and in a sandbox on the work Mac, working issues queued in Linear |
| [privacy.md](docs/privacy.md) | What leaves the house, per host and service, and what keeps it narrow |
| [keys.md](docs/keys.md) | Every key, token and password hash: what each unlocks, rotating it, rebuilding forge |

Plans for what is not built yet are design docs in Linear, one per project.
A Claude session reads them from `~/.local/state/night-shift/projects/`, in
the form a doc draft takes (docs/night-shift.md).

## Deploying

Every host has two aliases, from `hosts/common`:

```bash
nrs    # nixos-rebuild switch --flake github:nnorx/nix-config --accept-flake-config --refresh
nrb    # nixos-rebuild boot, same flags
```

The flake attribute comes from the hostname. `--refresh` matters: `github:`
refs are cached for an hour, so without it you can deploy a stale `main`.

**Use `nrb` plus a reboot, not `nrs`, for anything that reconfigures the
interface you are connected over.** A static address moving, an interface
rename, or gate's routing. `switch` would pull the network out from under the
session mid-activation.

On gate, put risky reboots behind the guard, because there is no fallback
router:

```bash
sudo deploy-guard arm 15
nrb && sudo reboot
sudo deploy-guard confirm    # or it rolls itself back
```

To deploy from a workstation, or to target a host explicitly:

```bash
sudo nixos-rebuild switch --flake github:nnorx/nix-config#core4 --accept-flake-config --refresh
```

To deploy main to the Pis by day rather than waiting for the night, run
`fleet-deploy` from a checkout on an admin machine
([`pkgs/fleet-deploy/`](pkgs/fleet-deploy/)). It goes through each Pi's
deploy login. It shows a table of every host, with preflight's brief
against what each runs, and asks once: `y`, each host's name where the brief
says `be there`, and `reboot` for a new kernel outside the reboot window. Then
it needs nobody: lifeline, then the rest at once, each waiting for
`cache.yml` to push main and starting the nightly upgrade. A host not ending
on main starts nothing more.

```bash
fleet-deploy                  # every Pi; or name them: fleet-deploy core5
fleet-deploy status           # each Pi's deploy login: revision, staged kernel, hold
```

If a Pi resolves through itself and cannot reach GitHub, override DNS first:

```bash
sudo bash -c 'echo "nameserver 1.1.1.1" > /etc/resolv.conf'
```

**Merging to `main` deploys the Pis that night.** They upgrade automatically
from `github:nnorx/nix-config`, an hour apart and lifeline first, at the times
in `hosts/common/pi.nix`. A change to the kernel, its modules or the initrd
reboots the host, only inside the window in `modules/baseline.nix`; anything
else is switched in place. Upgrades substitute from the cache or fail, and
never compile on the host. gate has no upgrade timer and is always deployed by
hand.

Two consequences follow:

- **A change to addressing or interfaces reaches the Pis unattended**, as a
  `switch`, and possibly before gate has been deployed to match. That is the
  case the `nrb` rule above exists for. Merge it when you will deploy gate the
  same evening, or first hold each Pi's upgrades through its deploy login, and
  release them once gate is deployed:

  ```bash
  fleet-deploy hold             # every Pi, or name them; and `release`
  ```

  A hold lasts until it is released, across deploys and reboots. A held night
  skips the upgrade, so healthchecks.io reports it the next day.
- **A broken `main` is re-applied every night**, including on top of a host
  just recovered by hand. See [recovery.md](docs/recovery.md).

```bash
ssh lifeline 'systemctl list-timers nixos-upgrade; journalctl -u nixos-upgrade -n 30'
```

## SSH access

Each admin machine has its own key, generated on it, and
[`lib/ssh-keys.nix`](lib/ssh-keys.nix) lists the public halves. Every host, the
Pi installers and the recovery ISO trust exactly that list. Today it is WSL and
forge. The work Mac is deliberately not one.

To add a machine, generate its key, with a passphrase, under the name every
machine uses:

```bash
ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519_pis -C nick@<machine>
```

Add the `.pub` line to `lib/ssh-keys.nix` and merge. The Pis pick it up that
night, and gate needs `nrs`. Revoking a machine is deleting its line the same
way. sshd reads keys from the lists in `lib/` alone, never from a login's own
`~/.ssh/authorized_keys` (`modules/ssh.nix`), so deleting a line is the whole
of revoking that key, for every login.

A machine that deploys the Pis by day also gets a key for their deploy login
(`modules/deploy-agent.nix`), which can start the nightly upgrade, reboot, or
hold the nightly upgrade, and nothing more. Give it the same passphrase, and
name both keys when loading them after a boot, which then asks once:

```bash
ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519_deploy -C nick@<machine>-deploy
ssh-add ~/.ssh/id_ed25519_pis ~/.ssh/id_ed25519_deploy
```

Its `.pub` line goes in `lib/deploy-keys.nix`, and is revoked the same way.

Every admin machine also gets a key for the `diag` login
(`modules/diag-login.nix`), which fleet-ssh uses for the read-only diagnostics
Claude sessions run: a user outside wheel, with no sudo. It has no passphrase,
since fleet-ssh reads the file rather than an agent, and
`lib/claude-sandbox.nix` hides `~/.ssh` from commands:

```bash
ssh-keygen -t ed25519 -N '' -f ~/.ssh/id_ed25519_diag -C nick@<machine>-diag
```

Its `.pub` line goes in `lib/diag-keys.nix`, and is revoked the same way.

**Images keep the list they were built with.** A rescue USB or SD image made
before a change still trusts the old keys: after revoking one, rebuild and
rewrite it, or the revoked key still opens it.

On the Linux dev hosts, Home Manager generates `~/.ssh/config` with an entry per
fleet host, so `ssh core4` or `ssh gate` uses the right address, user and key.
Other hosts go in `~/.ssh/config.local`, which it includes. Home Manager will
not replace a hand-written `~/.ssh/config`, so on a machine that has one, rename
it to `config.local` before the first switch and delete its fleet entries,
which would otherwise win.

gate has two entries, `gate` at home and `gate-vpn` over WireGuard. The second
checks gate's host key under the home address, so a machine that trusts gate
at home trusts it through the tunnel too. `fleet-status` asks `gate-vpn` on
its own while forge's tunnel is up.

## Remote access

WireGuard terminates on gate. Each peer reaches the fleet's DNS and what
`segments.vpn.grants` in [`lib/net.nix`](lib/net.nix) gives it, rendered by
[`hosts/gate/wireguard.nix`](hosts/gate/wireguard.nix). The design is
"Inbound remote access" in [docs/router.md](docs/router.md#inbound-remote-access).

To add a peer:

1. Give it an address in `net.segments.vpn.peers` and an entry in
   `net.segments.vpn.grants`, `[ ]` for DNS only.
2. Generate a pre-shared key into sops, so it is never written out in the
   clear:
   ```bash
   wg genpsk | sed 's/.*/"&"/' | sops set --value-stdin secrets/gate.yaml '["wireguard-psk-<peer>"]'
   ```
   The peer needs the same key. A peer built from this repo reads its own copy
   from its secrets file, as forge does from `wireguard-psk` in
   `secrets/forge.yaml`, so set both from one `wg genpsk` and keep them equal
   when rotating. Any other peer receives it inside its config, as a QR
   code, and needs its MTU set to `vpnMtu` from `lib/net.nix` (1280) by hand;
   see the comment there for why. A phone also needs
   `PersistentKeepalive = 25`, for carrier NAT.
3. Generate the peer's key pair on the peer, and add its public key to
   `lib/wireguard-keys.nix`. gate refuses to evaluate with a key that has no
   address or no grants.
4. Merge and deploy gate behind `deploy-guard`, since it changes the firewall.

Revoking a peer is deleting its key line and deploying gate.

forge connects with two NetworkManager profiles, split and full tunnel; using
them, and why neither works from inside the house, is "Remote access" in
[docs/laptop.md](docs/laptop.md).

## Secrets

`sops-nix`, with age keys derived from each machine's SSH host key, so there is
no key material to distribute. Secrets are decrypted at activation and never
reach the Nix store in plaintext: `modules/adguardhome.nix`, for instance, puts
a well-formed sentinel hash in the store and splices the real one in at start.

Each host is a recipient only on its own file, so compromising one box does not
expose another's. Every rule also includes the `nick` key, so secrets stay
editable from a dev machine; the private half lives at
`~/.config/sops/age/keys.txt` and is backed up offline.

```bash
sops secrets/core4.yaml      # edit
```

**Re-imaging a host regenerates its host key**, which changes its age recipient
and makes its secrets undecryptable by it. Re-derive, update `.sops.yaml`, and
rekey:

```bash
ssh-keyscan -t ed25519 <host> | cut -d' ' -f2,3 | ssh-to-age
sops updatekeys secrets/<host>.yaml
```

Skipping it shows up later as an unrelated-looking deploy error.

## Alerts

[`modules/alerts.nix`](modules/alerts.nix) covers the jobs that otherwise fail
only into the journal: each Pi's automatic upgrade and core5's off-box
backups. A failure sends a push notification through ntfy.sh, and each success
pings healthchecks.io, which alerts when a job goes a day without one. That
catches a timer that never fired or a host that is off. Both services are
hosted, so they still work when the house is down. Only the host's and unit's
names leave the host.

Each covered host needs two secrets, and evaluation fails without them, so CI
catches a missing one before the Pis do. From the repo, in your own terminal,
inside `nix shell nixpkgs#sops nixpkgs#openssl` if either is missing. The
first half makes one random topic for the whole fleet, so the phone needs one
subscription, and prints it: note it before the end clears it. At `read`,
paste the healthchecks.io project's ping key, from its settings page; it does
not echo. The block has no comments, since interactive zsh runs a pasted `#`
line as a command.

```bash
topic=$(openssl rand -hex 16)
for h in core4 lifeline core5; do
  printf '"https://ntfy.sh/%s"' "$topic" | sops set --value-stdin secrets/$h.yaml '["ntfy-url"]'
done
echo "subscribe the ntfy app to: $topic"

read -rs key
for h in core4 lifeline core5; do
  printf '"%s"' "$key" | sops set --value-stdin secrets/$h.yaml '["healthchecks-ping-key"]'
done
unset topic key
```

Checks appear in healthchecks.io on their first ping, named `<host>-<unit>`,
with its default one-day period. Raise each one's grace to 6 hours when it
appears, since a ping cannot set it: healthy gaps run past 25 hours (the
night the clocks go back, the backups' random delay, a slow upgrade). A missed
night still alerts, about 30 hours after the last success. Point the
project's notifications at the same ntfy topic, so both kinds of alert arrive
in one place. To cover another unit, add it to `fleetAlerts.failure` or
`fleetAlerts.heartbeat` in its host, and to `fleetAlerts.success` for a push
when a job run by hand finishes.

The metrics have alerts of their own, on core5: [docs/observability.md](docs/observability.md)
has them, and what to do when one fires.

## CI and the binary cache

| Workflow | Trigger | What it does |
|---|---|---|
| `check.yml` | PR, and push to `main` | `nix run .#preflight`, and its brief on what the change touches in the run's summary. Its flake check runs beside the rest as `flake-check`, on a runner of its own |
| `check.yml`, `build-etc` | PR | Builds every fleet host's `/etc`, on a runner of its own architecture, so a script that fails shellcheck or a ruleset that fails its check turns the PR red instead of `cache.yml` after merge. `/etc` has every service script and unit |
| `check.yml`, `vm-tests` | PR | Builds, and so runs, every NixOS VM test in the flake's `checks.x86_64-linux`, each on a runner of its own with KVM and reported as its own check, `vm-tests (<name>)`. They cover gate's firewall and DNS rules and its exporters, the resolvers' DNS metrics, and forge's DNS away from home, and `check` only evaluates them, so without this a change that breaks one merges green. A test whose inputs the PR leaves alone is copied from Cachix rather than run |
| `cache.yml` | push to `main` | Builds every Pi's system closure on native aarch64 runners, pushes to Cachix |
| `cache-vm-tests.yml` | push to `main` | Builds every VM test and pushes the results to Cachix, for `vm-tests` to copy. Separate from `cache.yml`, so a flaky test cannot turn the Pis' cache run red |
| `update-flake.yml` | Mondays 12:00 UTC | Opens a PR bumping `flake.lock` |
| `image-updates.yml` | Tuesdays 12:00 UTC | Keeps an `images` issue open while a pinned container image is behind its registry |
| `ratchets.yml` | Wednesdays 12:00 UTC | Opens a PR lowering `scripts/ratchets.json`'s caps to main's measure |

**Run `nix run .#preflight` before pushing.** It is what `check.yml` runs, and
ends on a verdict per change: `routine`, `review`, or `be there`, for a change
to merge only when someone can be home while the Pis upgrade. The verdict is
advice and never fails the check. The rules are in
[`scripts/preflight-brief.jq`](scripts/preflight-brief.jq).

`cache.yml` exists because the Pis substitute or fail (`modules/baseline.nix`),
and the fleet's own derivations are in no public cache. Its jobs also read
nixos-raspberrypi's cache, and each push carries the closure less what
cache.nixos.org holds, so the hosts trust only the fleet's cache and
cache.nixos.org. That list is written once, in `flake.nix`'s
`nixConfig`, and `modules/baseline.nix` puts it in each host's `nix.conf`.

GitHub Actions are pinned to commit SHAs, since `cache.yml` pushes to a cache
every host trusts, and Dependabot keeps the pins current.

## Dev environment

Three Home Manager profiles:

| Profile | Used by | Contents |
|---|---|---|
| `home/common.nix` | every host; on the Pis and gate the only one, embedded in NixOS | zsh/bash + starship, git, nano, CLI tools, vulnix |
| `home/default.nix` | WSL (`nick`), macOS (`nicknorcross`), and forge through NixOS | common, plus Node, Rust, Docker CLI, direnv, keychain ssh-agent, Claude Code |
| `home/darwin.nix` | macOS only | GNU coreutils, and the night shift's work mode with its sandbox (`home/night-shift.nix`) |
| `home/wsl.nix` | WSL only | What Claude Code's sandbox hides on WSL: interop, Docker Desktop and WSLg sockets |

First run on a new WSL or macOS machine:

```bash
git clone https://github.com/nnorx/nix-config.git ~/projects/nix-config
cd ~/projects/nix-config
nix run home-manager -- switch --flake .   # picks the config matching your username
exec $SHELL -l
```

After that, `hms` applies changes and `nfu && hms` updates everything first.
The NixOS hosts have no standalone config: their Home Manager comes with the
system, so a rebuild applies it.

Package lists live in `home/common-tools.nix` and `home/dev-tools.nix`.

Per-project toolchains are not here. Each project carries its own `flake.nix`
and an `.envrc` with `use flake`, and direnv with nix-direnv loads it on `cd`,
so a project pins its own versions without touching every machine's profile.
Run `direnv allow` once in a fresh clone.

## Commands

| Command | Description |
|---|---|
| `nrs` / `nrb` | Rebuild a NixOS host, switch or boot (on the host) |
| `hms` | Apply Home Manager config (WSL, macOS); on forge, rebuild the system from the local checkout |
| `nfu` | `nix flake update` |
| `ngc` | Garbage collect, 30+ days |
| `nix run .#preflight` | What CI runs: format, check, evaluate everything, report what changed |
| `nix fmt` | Format alone |
| `pr-handoff` / `pr-handoff merge <N>` | Publish or squash-merge a PR that Claude prepared, after showing what it will send. At its prompt, `d` pages the diff and `g` opens GitLens. A merge removes the branch and, when safe, its worktree |
| `ph` / `phm <N>` | The same, ending in the main checkout if the worktree went |
| `phd` / `phds` | What the current branch changes since it left the default branch, in full or as a file list: what its PR will show |
| `phg [<base>]` | The same change opened in GitLens, in the VS Code window already open, so you can move between files; against `<base>` for a stacked branch |
| `wt [query]` | Pick a branch with fzf and go where it lives: cd to its worktree if it has one, else switch the main checkout to it; repos under `WT_ROOTS` (default `~/projects`) and the current one; a query that matches one jumps straight there (dev hosts) |
| `ns`, `nsr`, `nss`, `nsf` | `night-shift`, and its `run`, `status` and `file` (`nsf` on forge only) |
| `nsres <ID> "<answer>"` | Resume a night-shift agent that stopped, with your answer (Mac) |
| `cld-safe` | Claude Code in the night shift's sandbox, for an interactive session on the Mac |
| `claude --bg -w <name> "<task>"` | Start a background agent in its own worktree. `claude agents` lists them (Enter opens one, ← goes back), `claude attach <name>` opens one from the shell, `claude rm <id>` removes one once its PR has merged |
| `agents-status [--offline]` | Each agent branch's handoff, PR and checks, conflicts with main and with each other, and what to merge next |
| `fleet-status [host...]` | Every fleet host's running revision against main, root device, last upgrade and failed units (Linux dev hosts) |
| `vulnix-scan` / `vulnix-scan-system` | CVE scan the HM closure or the running system |
| `nix run .#cve-scan` | CVE scan every host and home config at a commit, with nothing built, and list dead whitelist rules |
| `nix run .#dns-top-domains` | Top domains per segment from the resolvers' query logs, without client addresses ([privacy.md](docs/privacy.md)) |
| `nix build .#packages.aarch64-linux.<host>-installer` | Pi SD image |
| `nix build .#packages.x86_64-linux.recovery-iso` | Headless x86 rescue ISO |

## Troubleshooting

**WSL: "cannot connect to socket" after installing Nix.** The daemon is not
running. Enable systemd in `/etc/wsl.conf` with `[boot]` / `systemd=true` and
`wsl --shutdown`, or start it by hand:

```bash
sudo /nix/var/nix/profiles/default/bin/nix-daemon &
```

**Command not found after a switch.** `exec $SHELL -l`.

**A host compiles instead of substituting.** It is missing the caches. On a
freshly flashed host `modules/baseline.nix` has not landed yet, so pass
`--accept-flake-config`, which is already in the `nrs`/`nrb` aliases.

---

Inspired by [clvx/nix-files](https://github.com/clvx/nix-files).
