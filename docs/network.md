# The network

What the house runs on, in the present tense. `gate` routes, two Pis resolve,
and a third runs the UniFi controller and Home Assistant. gate itself is
[router.md](router.md).

```
                              internet
                                  │
                            ┌─────┴─────┐
                            │   modem   │
                            └─────┬─────┘
                                  │  wan   DHCP from the ISP
                    ┌─────────────┴──────────────┐
                    │            gate            │
                    │    CWWK N100, 4x i226      │
                    │  nftables · NAT · Kea      │
                    │  Unbound on 127.0.0.1:53   │
                    │  WireGuard, UDP 443 on wan │
                    │  holds .1 in every segment │
                    └───┬────────────────────┬───┘
                 lan1   │                    │   lan0
              untagged  │                    │   802.1Q trunk
               trusted  │                    │   untagged: servers
                        │                    │   tagged:   10 30 40 50 70
              ┌─────────┴────────┐   ┌───────┴──────────────┐
              │  wired machine   │   │  Flex switch, PoE    │
              │  2.5G, bridged   │   │  192.168.20.2        │
              │  into br-trusted │   └─┬─────┬─────┬──────┬─┘
              └──────────────────┘     │     │     │      │
                                    core4  life  core5   U7 Pro
                                      .32   .11    .49    .20.3
                                       │     │      │       │
                                  AdGuard AdGuard UniFi   tagged
                                  Unbound Unbound HA       SSIDs
                                                  metrics
```

## Segments

Seven, defined once in [`lib/net.nix`](../lib/net.nix) and consumed everywhere
else by attribute name. The third octet carries the VLAN id, so an address
names its own segment; `vpn` is not a VLAN but keeps the convention. `gate`
holds `.1` in each. Below `.100` is reserved for statics and reservations,
`.100-.240` is the dynamic pool, `.241+` is left alone.

| VLAN | Segment | Subnet | Holds | Policy |
|---|---|---|---|---|
| 10 | trusted | 192.168.10.0/24 | Laptops, phones, the wired workstation | Full access. Servers' admin ports from admin machines alone. Port 53 redirected |
| 20 | servers | 192.168.20.0/24 | core4, core5, lifeline, vault, switch, AP | Reachable from trusted, SSH and admin ports from admin machines alone. **No DHCP pool**: static. Not redirected |
| 30 | iot | 192.168.30.0/24 | Cameras, plugs, TVs, the Govee lamps | Internet, plus port 53 to the Pis. Govee's LAN API with Home Assistant, per [`hosts/gate/govee.nix`](../hosts/gate/govee.nix). Port 53 redirected |
| 40 | guest | 192.168.40.0/24 | Visitors | Internet only, public resolvers. Not redirected |
| 50 | work | 192.168.50.0/24 | One managed laptop | Internet, plus port 53 to the Pis. Port 53 redirected, and not logged |
| 70 | household | 192.168.70.0/24 | Unmanaged devices | As work, with [its costs](privacy.md#the-household-segment) |
| none | vpn | 192.168.60.0/24 | WireGuard peers on `wg0`, one fixed address each: forge `.10`, `.20` reserved for a phone | Per peer, from `segments.vpn.grants` in [`lib/net.nix`](../lib/net.nix), which [`hosts/gate/wireguard.nix`](../hosts/gate/wireguard.nix) renders. Every peer gets port 53 to the Pis; forge adds SSH to the fleet and internet. No web UI. Port 53 redirected |

"Port 53 redirected" means plaintext DNS aimed anywhere else is rewritten to
the fleet's resolvers ([DNS](#dns)). Everything not in the policy column is
refused by the default-drop forward chain, which alone isolates `guest`.

"Internet" is the nat module's accept out `wan`. iot's passes the trial set
in [privacy.md](privacy.md#internet-for-iot) first.

**192.168 rather than 10.x**, because a managed VPN client on one laptop
routes a wide slice of 10/8 into its tunnel, which would make the house
unreachable from it whenever the tunnel is up.

**`servers` carries no DHCP pool**, so the devices the rest of the network is
reached through are statically addressed, and Kea stays off the trunk parent: `servers` is the untagged VLAN on `lan0`, and a raw socket there
also receives tagged frames, so an iot device's request would arrive on both
`lan0.30` and `lan0` and the `lan0` copy would be answered from the wrong pool.
Serving DHCP only where a segment declares a pool means nothing binds `lan0`.

**`work` is segmented in both directions.** Its software is administered by
someone else, so it does not share a segment with the house, and the house's
devices do not reach it.

## Ports on gate

| Port | Socket | Role |
|---|---|---|
| `wan` | ETH0 | The modem. The only address here that is not ours to choose |
| `lan0` | ETH1 | 802.1Q trunk to the Flex switch. Untagged is `servers` |
| `lan1` | ETH2 | Untagged, bridged into `br-trusted`: a dedicated 2.5G run |
| `lan2` | ETH3 | Spare, left down |

Rules name `wan` and `lan0`, never `enp2s0`: the NICs are renamed by PCI path
([router.md](router.md#hardware)), so a change in systemd's predictable naming
cannot swap WAN and LAN under the ruleset.

`lan1` is bridged with the tagged trusted VLAN into `br-trusted` rather than
given a subnet, so a machine cabled to gate shares mDNS with the phones and
laptops, and printer and cast discovery work.

## Switch topology

| Port | Contents |
|---|---|
| 4, 5, 6, 7 | vault, core4, lifeline, core5. Factory default, untagged |
| 8 | U7 Pro. Default native, **tagged** every client VLAN |
| 9 | gate `lan0`. Default native, **tagged** every client VLAN |

Switch management is static at `192.168.20.2`, the AP at `192.168.20.3`.

**The invariant that keeps this working: the untagged VLAN carries `servers`,
and nothing that has to be reachable in its default state lives on a tag.**
gate maps untagged traffic on `lan0` to `192.168.20.0/24`, so any
factory-defaulted device on any port is addressable.
Segments that exist for clients rather than infrastructure are tagged and reach
gate as `lan0.<VLAN id>`.

This is the bootstrap path. A UniFi switch's management rides the untagged
native VLAN, and a factory reset returns it there, so with no untagged address
on gate a reset switch has no path to the controller. Tagging every segment
has stranded the switch, needing hands on it to recover.

The corollary is that **port profiles must leave the native network alone**;
[unifi.md](unifi.md#re-adopting-the-flex-switch), step 4, says why.

## DNS

core4 and lifeline share no state, so either can serve the house alone.
AdGuard Home filters on `:53` and forwards to that same
host's Unbound on `127.0.0.1:5335`, which recurses from the root servers with
DNSSEC validation. AdGuard's UI is `adguard-<host>` (Web services, below).

Kea hands clients **both Pi addresses directly** rather than gate proxying to
them, so each query reaches AdGuard from its client's own address, which
per-client stats and rules need. `networking.nat` masquerades only outbound on
`wan`, so the source survives the forward chain. `guest` gets public
resolvers instead.

**gate resolves through its own Unbound on loopback**, recursing, so it can
be rebuilt with both Pis down. core5 asks Quad9 over TLS, not the fleet, since
it monitors the resolvers ([observability.md](observability.md)). AdGuard's
fallback and guest name Cloudflare and Quad9, never Google.

**Clients with hardcoded resolvers are redirected.** gate's `dns-redirect`
chain rewrites plaintext port 53 from the segments the table marks, whatever
address it was aimed at, to core4 or lifeline, spread across the two.

This is the rule the `servers` segment exists to make possible: a DNAT to a
resolver on a different subnet keeps the client's source address, because the
reply returns through gate and conntrack undoes the translation. On the same
subnet it would not, which is why `servers` is excluded, and why the exclusion
is derived from where the resolvers sit rather than written out. `servers` also
carries the Pis' own recursion, which must reach authoritative servers on port
53 untouched. `guest` is excluded because it is not on the fleet's resolvers at
all.

**Local names.** Kea does not register hostnames with AdGuard. Unbound
answers NXDOMAIN for the suffixes devices invent for local names (`lan`,
`local`, `home.arpa` and others, in `modules/unbound.nix`), so those lookups
stop at the resolver.

**DoT and DoQ are refused, so devices that fall back are redirected.** From
the same segments the redirect covers, gate rejects TCP and UDP 853 out `wan`,
with a reset or port-unreachable so the client falls back at once rather than
timing out. A device that tries encrypted DNS first and then plaintext ends up
on the fleet. One that never falls back, like an Android phone with Private
DNS in strict mode, loses DNS instead. A segment whose devices need DoT goes
in `dotExempt` in `hosts/gate/routing.nix`, which gives it 853 back and keeps
its port 53 redirected. [router.md](router.md#checking-the-dns-rules) has the
check.

**DoH is set by browser policy**, not the firewall: it rides 443, and endpoint
lists change ([privacy.md](privacy.md#forge)).

## Web services

Each `services` entry (`lib/net.nix`) is `https://<name>.<domain>`, the domain
being `services-domain` in sops. `modules/proxy.nix` serves them:

- **Caddy** on the host's LAN address and 443, passing a site's `segments`,
  tunnel peers granted it, the host itself, and the collector's GET of its
  `probe`, to the service; else 403. No access log; errors omit the request.
  `upstream = "https"` speaks TLS to it, the certificate unchecked.
- **One certificate**, `*.<domain>`, from Let's Encrypt over DNS-01, renewed
  by `services-certificate` (lego), checked through `net.publicResolvers`,
  since the house's resolvers answer it empty.
- **A failed renewal or reload** pushes; the certificate serves until it
  expires. Without one, Caddy does not start; an SSH tunnel still works.

## What stays out of this repo

This repo is public. Three kinds of thing do not belong in it.

**Secrets, which sops handles.** WireGuard private keys, DDNS API tokens, the
AdGuard admin hashes, the UniFi MongoDB password, any PSK. `sops-nix` renders
these at activation, so the Nix store holds ciphertext or a sentinel rather than
the value. See the secrets section in the [README](../README.md).

**Identifying data, which is not secret but is a map to one specific house.**
The WAN address, the DDNS hostname, SSIDs (wigle.net maps SSIDs to places),
NIC MAC addresses, and above all a reservation table, which pairs every device
with a vendor OUI. None of it is secret; all of it maps one house.

RFC1918 addresses alone are fine in public. A per-device MAC table is not, so
reservations split along that line ("Naming a device", below).

**Anything the UniFi controller exports.** Backups carry Wi-Fi PSKs and device
credentials. They stay off the repo entirely, encrypted or not. See
[unifi.md](unifi.md).

### Naming a device

A rule naming one device needs a stable address: a Kea reservation, keyed on a
MAC. So a device has two halves:

| Half | What | Where |
|---|---|---|
| What a rule reads | A role name, a segment, an address | `devices` in `lib/net.nix` |
| What binds the address to hardware | The MAC | `mac-<name>` in gate's sops file, read on gate alone |

A role name says what a rule needs and no more: no model, no room. `govee-1` is
fine, since `hosts/gate/govee.nix` already says the house has Govee lights. A
device whose existence should stay private gets no reservation.

A rule reads a role through a named list, such as `goveeLights`.
`modules/net-assertions.nix` checks that each device's segment has a pool, that
its address is outside the pool and not the gateway, and that no address is
shared.

Kea's config is the sops template `kea-dhcp4.conf`, rendered on gate at
activation, so no build sees a MAC or needs a credential. A malformed MAC
stops DHCP everywhere: check its shape first, then run
`sudo kea-dhcp4 -t /etc/kea/dhcp4-server.conf` on gate, output silenced,
since errors quote it.

### Already disclosed

Encrypting a value later does not unpublish it. A credential that has been in
this repo's history (two AdGuard admin hashes, and the old `initialPassword`)
is rotated, not re-encrypted: the value has to be new. Putting the hash of a
published password into sops would only wrap it.

## Renumbering

A one-file change: consumers reference attribute names in `lib/net.nix`.

[`modules/net-assertions.nix`](../modules/net-assertions.nix) checks the file
agrees with itself, and is imported by `hosts/common` so every host validates
the whole topology rather than only its own entry: a host's address inside the
segment it names, `subnet` and `prefixLength` stating the same prefix, gateways
and pools inside their own subnets, and every `metricsTargets` entry being a
host the collector can scrape on its own segment.

What it cannot check is whether the file agrees with the *switch*. Port
profiles live in the UniFi controller's database, so a new tagged segment needs
adding there by hand or devices on it silently get no lease.
