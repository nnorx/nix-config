# forge: the laptop

A Framework Laptop 16: Ryzen AI 9 HX 370, the RTX 5070 graphics module, 32 GB of
RAM, and a 2 TB NVMe in the 2280 slot. NixOS owns that whole drive. The 2230 slot
is kept for a Windows drive later, for the few games whose anti-cheat will not
run under Proton.

Unlike every other host here, forge is not a server. It does not import
`hosts/common`, runs no sshd, and rebuilds itself rather than being deployed to.
See `hosts/forge/default.nix` for why.

| | |
|---|---|
| Disk | 1G ESP, then LUKS2, then btrfs with subvolumes for `/`, `/home`, `/nix`, `/var/log`, `/swap` |
| Swap | zram day to day, plus a 36G swapfile for hibernation |
| Lid | suspend, then hibernate after 2h |
| Graphics | Radeon iGPU by default, RTX module through PRIME offload |
| Boot | systemd-boot at install, then Lanzaboote for Secure Boot |
| Desktop | Plasma 6 on Wayland, Steam with Proton |

## Install

nixos-anywhere, run from WSL against the recovery ISO. It formats the disk with
`hosts/forge/disko.nix`, builds the system in WSL, copies it across, and writes
the machine's hardware config back into this repo.

### Before touching the laptop

1. **Generate the host key.** sops derives forge's age key from its SSH host
   key, and the recipient has to be in `.sops.yaml` before first activation or
   the account comes up locked ([recovery.md](recovery.md) explains why). forge
   has no sshd to create a key, so we create it here and install it with the
   system:

   ```bash
   dir=/dev/shm/forge-install                # tmpfs, so gone on WSL shutdown
   (umask 077; mkdir -p "$dir")
   mkdir -p "$dir/etc/ssh"     # 755, not 700: see below
   ssh-keygen -t ed25519 -N '' -C root@forge -f "$dir/etc/ssh/ssh_host_ed25519_key"
   nix shell nixpkgs#ssh-to-age -c ssh-to-age < "$dir/etc/ssh/ssh_host_ed25519_key.pub"
   ```

   Only `$dir` itself is private. nixos-anywhere copies this tree with its
   modes onto the new root, including over directories that already exist, so
   a 700 `etc` here would become a 700 `/etc` there, which only root can read.
   The key file carries its own 600.

   Add the printed recipient to `.sops.yaml` as `&forge` with its own rule, like
   the other hosts.

2. **Set the login password.** It is also the sudo password and the one the
   login screen asks for. The disk passphrase is separate.

   ```bash
   nix shell nixpkgs#mkpasswd -c mkpasswd -m yescrypt
   sops secrets/forge.yaml      # user-password-hash: <the hash>
   ```

   Then prove the new host key can decrypt it, before anything depends on that:

   ```bash
   SOPS_AGE_KEY=$(nix shell nixpkgs#ssh-to-age -c ssh-to-age -private-key \
     -i "$dir/etc/ssh/ssh_host_ed25519_key") sops -d secrets/forge.yaml
   git add .sops.yaml secrets/forge.yaml   # flakes see only tracked files
   ```

3. **Build and write the recovery ISO** as in
   [recovery.md](recovery.md#recovery-usb-x86). It already has sshd and the
   fleet key for root.

### On the laptop

4. In the firmware (F2): update the BIOS first if Framework has a newer
   release, while the factory Secure Boot keys are still in place. Then, under
   "Administer Secure Boot", set "Enforce Secure Boot" to Disabled so the ISO
   boots. Touch nothing else in that menu: the keys stay until the Secure Boot
   stage. Save with F10, and boot the stick from the F12 menu.

5. Get it online. An Ethernet expansion card is simplest. Otherwise `nmtui` on
   the console joins Wi-Fi. Use the trusted network, then read the address with
   `ip -br a`.

### From WSL again

6. Check the agent (`ssh-add -l`, and `ssh-add ~/.ssh/id_ed25519_pis` if it is
   empty), then check the disk and read the GPU bus IDs:

   ```bash
   ssh root@<ip> lsblk -d -o NAME,SIZE,MODEL        # exactly one NVMe, ~1.9T, nvme0n1
   ssh root@<ip> "nix-shell -p pciutils --run 'lspci | grep -E \"VGA|3D|Display\"'"
   ```

   Convert both bus numbers from hex to decimal (`c2:00.0` is `PCI:194:0:0`) and
   put them in `hosts/forge/graphics.nix`.

7. Install. The LUKS passphrase goes into a file that must **not end in a
   newline**: a newline would become part of the passphrase, and what you type
   at boot would never match it. That is what `printf '%s'` is for.

   ```bash
   key=/dev/shm/forge-luks.key               # NOT under $dir; see below
   (umask 077
    printf 'LUKS passphrase: '; IFS= read -rs p; echo
    printf 'Again: '; IFS= read -rs q; echo
    [ -n "$p" ] && [ "$p" = "$q" ] && printf '%s' "$p" > "$key" && echo saved || echo 'not saved')
   git add -A
   nix run github:nix-community/nixos-anywhere -- \
     --flake .#forge \
     --target-host root@<ip> \
     --generate-hardware-config nixos-generate-config hosts/forge/hardware-configuration.nix \
     --disk-encryption-keys /tmp/secret.key "$key" \
     --extra-files "$dir" \
     --option extra-platforms i686-linux \
     --phases kexec,disko,install
   shred -u "$key" "$dir/etc/ssh/ssh_host_ed25519_key"
   ```

   `--extra-files` copies everything under `$dir` into the new root, which is
   how the host key lands at `/etc/ssh/`. That is why the passphrase file lives
   outside `$dir`: inside it, the passphrase would be copied onto the laptop in
   plain text.

   `--phases` leaves out the final reboot, so the result can be checked under
   `/mnt` over the same SSH session before the stick comes out.

   The system is built in WSL, and Steam's 32-bit graphics stack needs a few
   i686 packages that are not in the binary cache. Nix builds i686 on any
   x86_64 host by default, but WSL's `/etc/nix/nix.custom.conf` sets
   `extra-platforms = aarch64-linux` for the Pis, which replaces that default.
   The last flag puts it back for this one command.

8. First boot: pull the stick, unlock the disk, and **log in at once**. A
   rejected password means sops did not decrypt; see recovery.md.

9. Commit the generated `hardware-configuration.nix` and the bus IDs.

Afterwards, by hand: generate forge's own fleet key, as the README's "SSH
access" describes, rather than copying WSL's; sign in to GitHub with
`gh auth login`; copy `~/.config/sops/age/keys.txt` if you will edit secrets
from here; and generate forge's WireGuard key, as "Remote access" below
describes. On new hardware, `secret-set gate mac-forge` with the radio's MAC,
then deploy gate. Set Konsole's font to Cascadia Code NF, and clone this repo
to `~/projects/nix-config`.

Then install Claude Code, which comes from Anthropic's installer into
`~/.local/bin`, not from Nix:

```bash
curl -fsSL https://claude.ai/install.sh | bash
```

Open a new shell afterwards: `home/shell-common.nix` puts `~/.local/bin` on
PATH only if it exists when the shell starts. Skip the installer's advice to
add it to `~/.zshrc`, which Home Manager owns. Then run `claude` once in each
repository the night shift works in, sign in, and accept the trust prompt.
Until then, every issue it starts lands in `Needs you` with claude's reason.

The time zone is deliberately not declared, so it can change when the laptop
travels. It starts as UTC; set it once with
`timedatectl set-timezone America/New_York` or in System Settings, and again
wherever you are.

## Rebuilding

| | |
|---|---|
| `nrs` / `nrb` | Build `main` from GitHub, as on the fleet |
| `hms` | Build the local checkout. On other machines this runs standalone Home Manager; here Home Manager is part of the system, so it rebuilds that |

forge is not in `cache.yml`. Its closure includes NVIDIA's unfree driver, and
that cache is public.

## Remote access

Two WireGuard profiles to gate, from [`hosts/forge/vpn.nix`](../hosts/forge/vpn.nix).
Neither connects on its own. Switch one on from the network applet, or:

```bash
nmcli connection up "home (split)"   # fleet and filtered DNS only
nmcli connection up "home (full)"    # everything, for untrusted networks
nmcli connection down "home (split)"
```

Only one can be up at a time: they share an interface, so bringing one up
takes the other down. Split is the default. Through it `ssh core4`, `ssh core5` and `ssh lifeline`
work as at home, gate is `ssh gate-vpn`, and the AdGuard UI is on core4 and
lifeline. The UniFi UI is not reachable, by design. Use full on networks you
do not trust; it is bounded by the home upload.

**Not at home.** gate answers WireGuard on its WAN port only, so from inside the
house the tunnel never comes up, and a profile left on sends DNS into it. If
lookups stop working at home, check for one with `nmcli connection show
--active`.

Behind a captive portal, log in first, then bring the tunnel up: the portal's
page will not load through a tunnel it has not yet let out. Logging in needs
`portal-dns` first ([below](#dns-away-from-home)).

If a working tunnel goes quiet, the home address may have changed. The
profile looked gate's name up when it came up, and cannot again while all DNS
goes through it, so take it down and back up.

When testing from a phone's hotspot, turn the phone's Wi-Fi off. A phone
sharing its connection while on home Wi-Fi sends the laptop out through the
house, which is the one place the tunnel cannot work.

The private key is forge's own, generated here and kept at
`/var/lib/wireguard/forge.env` (root-only, `WG_PRIVATE_KEY=...`). It is in
neither the repo nor sops, so a reinstall needs a new one:

```bash
sudo install -d -m 700 /var/lib/wireguard
sudo sh -c 'umask 077; printf "WG_PRIVATE_KEY=%s\n" "$(wg genkey)" > /var/lib/wireguard/forge.env'
sudo sh -c '. /var/lib/wireguard/forge.env; printf "%s\n" "$WG_PRIVATE_KEY" | wg pubkey'
sudo systemctl restart NetworkManager-ensure-profiles
```

The restart is what creates the profiles; nothing watches the key file, so
without it they wait for the next boot. Then put the printed public key in
`lib/wireguard-keys.nix` and deploy gate.

## VS Code telemetry

VS Code is Microsoft's build (`unstable.vscode` in `hosts/forge/dev.nix`), and
its settings and extensions come from Settings Sync, so its telemetry setting
is not in this repo. Unset, `telemetry.telemetryLevel` is `all`: usage data,
errors and crash reports. Home Manager's `programs.vscode` could declare it,
but only by making `settings.json` a read-only link into the store, which
neither the editor nor Settings Sync can write. So it is set by hand, once, and
Settings Sync carries it.

As of VS Code 1.139, `off`:

- stops VS Code's own usage, error and crash telemetry. The crash reporter is
  started from `~/.vscode/argv.json`, which VS Code rewrites to
  `"enable-crash-reporter": false` to match, so that part takes a restart.
- stops experiments, which VS Code only runs at `all`.
- covers Microsoft's extensions, which read the same setting, and third-party
  ones that choose to. The setting's own description warns that some do not.
  An extension with its own switch, such as GitLens's
  `gitlens.telemetry.enabled`, needs that turned off too.

It does not stop what the editor needs to work: Settings Sync's traffic to the
account, the marketplace for extensions and their updates, and whatever service
an extension exists to reach. `telemetry.feedback.enabled` is a separate
switch, for the issue reporter and surveys.

**Setting it.** Open Settings (Ctrl+,), search for `telemetry.telemetryLevel`,
and choose `off`; or, from **Preferences: Open User Settings (JSON)**, add
`"telemetry.telemetryLevel": "off"`. Then restart VS Code.

**How Settings Sync carries it.** Settings Sync keeps one copy of the user
`settings.json` in the account, and every machine signed in to that account
with settings sync on applies it. It leaves out machine-scoped settings, those
marked not to sync, and anything in `settingsSync.ignoredSettings`.
`telemetry.telemetryLevel` is application-scoped and not marked, so setting it
on any machine sets it on all of them, as long as it stays out of
`settingsSync.ignoredSettings`. Two gaps remain. A new install sends at the
default until it has signed in and pulled the settings, so sign in to Settings
Sync before doing anything else in it. And a machine on another account, or
with settings sync off, keeps its own value.

**Checking.**

```bash
grep -E 'telemetryLevel|enable-crash-reporter' \
  ~/.config/Code/User/settings.json ~/.vscode/argv.json
```

should print `"off"` and `false`. **Settings Sync: Show Synced Data** shows the
account's copy, which is what the other machines receive; its `settings.json`
should have the same line. On 2026-10-11 forge had both, and feedback off too.

Not done yet: pinning it on forge regardless of Sync. On Linux, VS Code reads
policies from `/etc/vscode/policy.json`, a flat JSON object whose values
override user settings, and `TelemetryLevel` is one of them, so
`environment.etc."vscode/policy.json"` could set it from `hosts/forge/dev.nix`
without touching `settings.json`. That would also cover a reinstall's first
launch.

## DNS away from home

Away from home, with neither tunnel up, every lookup goes to Quad9 over
DNS-over-TLS and never in plaintext; at home they all go to AdGuard, as before.
forge tells the two apart by the resolvers DHCP hands it, each time a
connection comes up. [`hosts/forge/dns.nix`](../hosts/forge/dns.nix) has the
mechanism, and [privacy.md](privacy.md#forge), "DNS away from home", the
reasons.

**Captive portals** refuse TLS until you log in, so nothing resolves and the
login page cannot be found. Hand that network its own resolver back, in
plaintext, log in, then reconnect to go back to TLS:

```bash
portal-dns                                   # the interface with the default route
nmcli connection up "<the network's name>"   # after logging in
```

A network that blocks port 853 for good fails the same way. `portal-dns` works
there too, with what that costs.

**Checking it**, at home and on another network (a phone's hotspot, with the
phone off home Wi-Fi). None of this prints an address, or any name but Quad9's:

```bash
iface=$(ip -4 route show default | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')

# What forge decided for this connection: "home" or "away".
journalctl -b -u NetworkManager-dispatcher -o cat | grep -F "$iface:" | tail -n 1

# Who answers. Home: "Current Scopes: DNS" and "DNS Domain: ~.", so the
# network's resolvers, the fleet's, answer alone. Away: "Current Scopes: none",
# so the network's resolvers are not asked, and the global server is.
resolvectl status "$iface" | grep -E 'Current Scopes|Protocols|DNS Domain'

# The global server: Quad9's certificate name, and +DNSOverTLS.
resolvectl status | sed -n '/^Global/,/^$/p' | grep -oE '\+DNSOverTLS|#[^ ]+' | sort -u

# How it leaves: a count of packets by destination port while you look a few
# names up in another terminal (resolvectl query --cache=no example.org).
# Home: only .53, to AdGuard. Away: only .853.
tcpdump=$(nix build --no-link --print-out-paths nixpkgs#tcpdump)/bin/tcpdump
sudo timeout 20 "$tcpdump" -nqi any -l '(port 53 or port 853) and not net 127.0.0.0/8' 2>/dev/null |
  grep -oE '\.(53|853): ' | sort | uniq -c
```

## Network identity

Wi-Fi gets a MAC per network. Gate's lease and new-device alert go by the radio's own, so before deploying give the home profile that one:

```bash
nmcli connection modify "<home network>" 802-11-wireless.cloned-mac-address permanent
```

## Secure Boot

Enable it after the install, in this order.

1. On forge: `sudo sbctl create-keys`. The keys go to `/var/lib/sbctl`, inside
   the encrypted volume.
2. Set `secureBoot = true` in `hosts/forge/boot.nix` and rebuild. Lanzaboote
   replaces systemd-boot and signs what it installs. Check with
   `sudo sbctl verify`. Unsigned `*-bzImage.efi` files left in `/boot/EFI/nixos`
   by the systemd-boot generations are harmless and can be deleted.
   **`kernel-*.efi` in the same directory is not one of them**, though verify
   lists it unsigned too. It is Lanzaboote's: each signed generation stub loads
   it and checks it against a hash the stub carries, so it needs no signature
   of its own, and deleting it leaves nothing to boot.
3. Put the firmware into Setup Mode. **On Framework, do this by hand**: under
   "Administer Secure Boot", open each of PK, KEK and DB Options and delete every
   entry, one at a time. **Do not use "Erase all Secure Boot Settings"**, which
   Framework firmware gets wrong. Leave dbx alone.
4. Back in NixOS, enroll:

   ```bash
   sudo sbctl enroll-keys --microsoft --firmware-builtin
   ```

   `--microsoft` adds Microsoft's certificates, both the 2011 set and the 2023
   set that current Windows boot media is signed with. Option ROMs, such as a
   graphics card's, are usually signed by Microsoft as well, and firmware that
   cannot verify one may refuse to boot. `--firmware-builtin` keeps
   Framework's own keys, which sign its BIOS updater.

5. Check that dbx still has entries (`ls -l /sys/firmware/efi/efivars/dbx-*`
   should not be tiny). Then in the firmware, turn on "Enforce Secure Boot".
   `bootctl status` should report `Secure Boot: enabled (user)`.

6. **Set a firmware admin password.** Without one, anyone at the keyboard can
   switch Secure Boot off. It is in a different Security submenu from the
   Secure Boot ones, so it is easy to save and exit without it; a second
   `systemctl reboot --firmware-setup` is fine. Keep it in the password
   manager, in plain letters and digits, since the firmware assumes a US
   layout.

Afterwards forge boots only signed media, which the rescue USB is not: to use
it here, switch Enforce Secure Boot off in the firmware, with the admin
password, and back on after. If enrollment ever goes wrong, the firmware's
"Restore Secure Boot to Factory Settings" returns Framework's own keys, kept as
built-in defaults that deleting the entries in step 3 does not touch.

fwupd's UEFI capsule updates may fail under our own keys. If one does, the fix
is to sign fwupd's EFI binary with sbctl.

Not done yet: unlocking the disk from the TPM. Windows dbx updates change the
PCR 7 measurement it would be sealed to, so it is better left until dual boot
has settled.

## Windows, later

Windows goes on its own drive in the 2230 slot, installed with the 2 TB drive
removed, so each OS has its own ESP and the F12 menu chooses between them. On
the NixOS side:

- **Re-check the GPU bus IDs** once the second drive is in. They can move, and
  a stale value makes offload silently do nothing.
- Drive renaming is harmless: NixOS finds its partitions by label, not by
  `nvme0n1`.
- If the firmware forgets the NixOS boot entry while the drive is out, boot it
  from F12, and `nrb` re-registers it. Put NixOS back first in the boot order;
  the Windows installer puts itself there.
- Microsoft can no longer update the KEK itself, because the platform key is
  ours. sbctl already enrolled the 2023 KEK, and dbx updates, which only need
  Microsoft's KEK, still apply.
- Unverified: whether kernel anti-cheat accepts Secure Boot with our own
  platform key. Reports say it only checks that Secure Boot is on. Test before
  relying on it.
