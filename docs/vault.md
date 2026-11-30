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
<slot>`, checking the thumbprint again. Renumbering vault or a Pi means
binding again.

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
