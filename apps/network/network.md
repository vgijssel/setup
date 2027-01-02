# Home Network (Omada) — Configuration Reference

Reference for the physical home LAN managed by TP-Link Omada (gateway + switch + APs).
This is the **target configuration** the Omada controller should hold. The controller
software itself runs in the `network` vind cluster (`apps/network/src/omada`) and is
reached over the NetBird mesh; the PiKVM (`apps/pikvm`) is the site-to-VPN ingress that
lets LAN devices and the Omada hardware reach that controller.

> Status (2026-09-17): **gateway installed.** It serves a default LAN on `192.168.0.0/24`.
> **VLAN 20 (Servers) is created** and the Harvester nodes are being installed into it.
> VLANs 10/30/40/50/60/70/80/90 are still pending. The PiKVM's port is a **trunk**: untagged
> DHCP plus a tagged VLAN 10 interface pinned to `192.168.10.2`, which is the static route's
> next hop — so the route does not depend on where the untagged lease lands. See
> "Migration / cutover" below.

## Topology

```
Internet ── ISP modem (bridge mode) ── Omada Gateway (router, DHCP, firewall)
                                             │
                                        Omada Switch ── APs
                                             │
                    ┌────────────────────────┼────────────────────────┐
                  VLANs 10/20/30/40/50/60/70/80/90 (see table)
                                             │
                              PiKVM (NetBird routing peer, wt0)
                                             │
                                      NetBird mesh
                                             │
                 Omada Controller @ omada.vpn.blueora.ng (network cluster)
```

- **One hostname, every consumer.** LAN clients use the **Omada gateway as their default
  gateway**. To reach the controller they resolve `omada.vpn.blueora.ng` from **public** DNS
  to its current NetBird overlay address — published as an A record by the controller's own
  mesh peer (`apps/network/src/mesh-omada/`) — send to that `100.65.x.y` address, the
  gateway's `100.65.0.0/16` static route forwards to the PiKVM, and the PiKVM routes it into
  the NetBird mesh (SNAT/masquerade on `wt0`).
- The Omada **hardware** (gateway/switch/APs) uses that exact same name and path. It runs
  stock firmware and cannot be a mesh peer, which is why the record is published publicly;
  the devices hold `omada.vpn.blueora.ng` as their inform target in flash.
- Mesh peers (the MacBook, on-mesh tooling, other clusters) resolve the same name through
  NetBird's own resolver and take the direct WireGuard path, bypassing the PiKVM entirely.
- **Nothing addresses the controller by IP.** The parallel device path — a hand-pinned
  `10.96.0.20` ClusterIP, a `/32` NetBird resource, a CoreDNS split horizon and a second
  public hostname — was deleted on 2026-10-07. See openspec
  `netbird-peer-mesh-envoy-gateway` group 12.

## Design rules

**1. A VLAN is a policy class, not a device category.** Membership is the only per-device
decision; the rules are attached to the class. A device changing its IP can therefore never
change what it is allowed to do. DHCP reservations exist for stable names, **not** as a
security control.

Every class is defined by three properties:

| Property | Question |
|----------|----------|
| Internet | may members reach the internet? |
| Intra-VLAN peers | may members talk to each other (else client/port isolation)? |
| Inbound discovery | may members be discovered/initiated-to from elsewhere? |

**2. A controller never shares a VLAN with the things it controls.** Applied three times
here:

- PiKVM ∉ Servers — it is the break-glass path *for* the servers, so it must survive their
  failure domain. Out-of-band management has no L2 dependency on its target (HDMI + USB).
- HAOS ∉ IoT — it commands the IoT devices. Sharing an L2 segment would put no firewall at
  all between controller and device (Omada ACLs are gateway ACLs; intra-VLAN traffic never
  reaches them) and would force client isolation off for the whole IoT class.
- Harvester management ∉ VM networks — it hosts them.

## Addressing rules

- Scheme: **`192.168.<vlan>.0/24`** — chosen to be visually distinct from Kubernetes ranges.
- The gateway interface (SVI) for each VLAN is **`.1`**.
- Per-subnet convention:

| Range | Use |
|-------|-----|
| `.1` | gateway SVI |
| `.2`–`.99` | static infrastructure (Harvester nodes, cluster VIP) |
| `.100`–`.199` | DHCP pool |
| `.200`–`.250` | service / LoadBalancer IPs (MetalLB, kube-vip) |

- **Never** use a LAN subnet inside the cluster CIDRs, or in-cluster routing silently breaks:
  - Service CIDR `10.96.0.0/16`
  - Pod CIDR `10.244.0.0/16`
- **Nor inside the NetBird overlay range `100.65.0.0/16`**, which the gateway static-routes to
  the PiKVM (see "Static routes"). A LAN subnet overlapping it would shadow the mesh — and the
  controller with it, since that is the only path to it.

## VLANs

| VLAN | Class | Subnet | Internet | Peers | Inbound discovery | Members |
|-----:|-------|--------|:--------:|:-----:|-------------------|---------|
| 10 | Infra | `192.168.10.0/24` | restricted | yes | Trusted only | Omada gateway/switch/APs, **PiKVM** |
| 20 | Servers | `192.168.20.0/24` | egress only | yes | Trusted only | Harvester nodes + cluster VIP + Rancher VIP |
| 21 | Trust | `192.168.21.0/24` | egress only | yes | **none** | `trust` guest cluster (OpenBao, Authentik) |
| 22 | Access | `192.168.22.0/24` | yes | yes | **internet (DNAT)** | `access` guest cluster (Octelium, Cordium) |
| 30 | Automation | `192.168.30.0/24` | yes | n/a | Trusted only | **Home Assistant (HAOS)** `.30` |
| 40 | Trusted | `192.168.40.0/24` | yes | yes | — | MacBook, iPhone |
| 50 | IoT-Local | `192.168.50.0/24` | **no** | **isolated** | no | esphome (incl. **toilet-dimmer** `.2`, **monkey-dimmer** `.3`, **slimmelezer** `.4`, **dining-table-shelly** `.5`, **growatt** `.6`, **garage-shelly** `.7`, **toilet-screen** `.8`, **garden-plug** `.9`), **`supply-closet-shelly`** `.10`, **`office-3d-printer-pm`** `.11` (stock Shelly firmware), WiCAN Pro |
| 60 | IoT-Cloud | `192.168.60.0/24` | yes | **isolated** | no | dishwasher, washing machine, car charger |
| 70 | Media | `192.168.70.0/24` | yes | **yes** | Trusted + Automation | TV, Sonos |
| 80 | Shared Services (DMZ) | `192.168.80.0/24` | yes | yes | Trusted + Media + mesh ingress | Plex / Jellyfin media cluster |
| 90 | Guest | `192.168.90.0/24` | yes | **isolated** | no | visitors |

Notes on the less obvious placements:

- **Media (70) keeps intra-VLAN peering** because Sonos speakers group by talking directly
  to each other. That is the property that justifies it as a separate class from the IoT
  tiers, which are isolated — you cannot express both in one VLAN.
- **IoT-Local (50) vs IoT-Cloud (60)** is purely the internet axis. esphome runs on the
  local API and WiCAN Pro publishes to the local MQTT broker, so neither needs egress.
  Cloud appliances integrate only via vendor clouds, so they must have it.
- **Shared Services (80)** is the DMZ: anything reachable by identities outside the
  household (family/friends streaming). Its blast radius differs from both Servers and
  Media, so it is isolated from both.
- **Trust (21) and Access (22) are two VLANs, not one, and not VLAN 20.** Both hold guest
  Kubernetes clusters on the Harvester hypervisor, so "put them on Servers" and "put them
  together" are the obvious shortcuts. Both are wrong for the same mechanical reason:
  **Omada ACLs are gateway ACLs and never see traffic inside a VLAN**, and two VMs sharing a
  VLAN on one Harvester node are bridged inside `mgmt-br` without ever crossing the uplink,
  so neither the gateway nor the switch is in that path. A shared VLAN therefore has no
  enforcement point at all, rather than a weak one. Separate VLANs force the traffic to be
  *routed*, and the only router is the Omada gateway, so every packet between the two crosses
  one place that can filter and count it.
  - What that boundary protects is **not** OpenBao's API. It is the trust cluster's
    `:6443`, `:9345`, `:10250`, `:2379-2380` and `:22`, which are host ports on the guest
    nodes and therefore outside any Kubernetes NetworkPolicy. Access reaching only
    `:8200` is meaningful precisely because the other ports are denied.
  - Access (22) is the one guest network with **inbound internet exposure** (Octelium needs
    WireGuard on UDP 53820 and an ingress on TCP 443, both by DNAT from the public address).
    Putting an internet-facing cluster on VLAN 20 would share an L2 segment with the
    hypervisor management plane and the Harvester API, which hosts every VM including trust.
    That is design rule 2 again: a controller never shares a VLAN with the things it controls.
  - Trust (21) takes **no inbound from the LAN at all.** Break-glass is Rancher, whose agent
    dials *out*, so no inbound path is needed for it. The optional SSH allow from Trusted in
    the ACL table is a deliberate fallback for a Rancher outage, not a requirement.
  - This is a property of the gear, not a law of networking. Private VLANs (RFC 5517), VLAN
    ACLs, or a hypervisor distributed firewall would all let one segment be segmented
    internally; Omada offers gateway ACLs and all-or-nothing client isolation, and client
    isolation cannot be used on a VLAN whose members must talk to each other.

## DHCP

Per VLAN, on the Omada gateway (single DHCP authority — the modem's DHCP is **off** once
bridged; never run two DHCP servers on one L2):

| VLAN | DHCP pool | Reservations | Lease |
|-----:|-----------|--------------|-------|
| 10 | `.100`–`.199` | **PiKVM → reserved (by MAC)** for stable console access; its route next-hop is the *static* `.2` | 24h |
| 20 | `.100`–`.199` | Harvester nodes are **static** (`.10`/`.11`/`.12`), VIP `.9` | 24h |
| 21 | `.100` to `.199` | guest-cluster nodes take leases; `.200` to `.250` is the LoadBalancer range and must stay **out of the pool** | `24h` |
| 22 | `.100` to `.199` | guest-cluster nodes take leases; `.200` to `.250` is the LoadBalancer range and must stay **out of the pool** | `24h` |
| 30 | `.100`–`.199` | HAOS is **static** `192.168.30.30` | 24h |
| 40 | `.100`–`.199` | — | 24h |
| 50 | `.100`–`.199` | **static**: toilet-dimmer `.2`, monkey-dimmer `.3`, slimmelezer `.4`, dining-table-shelly `.5`, growatt `.6`, garage-shelly `.7`, toilet-screen `.8`, garden-plug `.9`, `supply-closet-shelly` `.10`, `office-3d-printer-pm` `.11`; all other devices reserved by MAC | 24h |
| 60 | `.100`–`.199` | all devices reserved by MAC | 24h |
| 70 | `.100`–`.199` | Sonos reserved by MAC | 24h |
| 80 | `.100`–`.199` | service IPs from `.200`–`.250` | 24h |
| 90 | `.100`–`.199` | — | 4h |

- **The PiKVM's route next-hop is its STATIC VLAN 10 address `192.168.10.2`, not a DHCP
  lease.** Its switch port is a trunk: untagged DHCP (which owns the default route) plus
  tagged 802.1Q VLAN 10 pinned statically by `apps/pikvm/deploy.py`. That static address is
  what the `100.65.0.0/16` static route points at, so the mesh ingress — and therefore the
  whole device path — does not move when the untagged lease does. The DHCP **reservation** is
  still worth having, but only for stable console/local access on the untagged VLAN; it is
  not what holds the device path up.
- Reservations on VLANs 50/60/70 are for stable names in Home Assistant, not for policy —
  policy comes from the class. See "Design rules".
- **VLAN 50 static allocations**, from the bottom of the static range (`.2`–`.99`):

  | Address | Device |
  |---------|--------|
  | `192.168.50.2` | `toilet-dimmer` |
  | `192.168.50.3` | `monkey-dimmer` |
  | `192.168.50.4` | `slimmelezer` (P1 meter reader, `apps/haos/esphome/slimmelezer.yaml`) |
  | `192.168.50.5` | `dining-table-shelly` (**not managed from this repo**, see below) |
  | `192.168.50.6` | `growatt` (solar inverter dongle, `apps/haos/esphome/growatt.yaml`) |
  | `192.168.50.7` | `garage-shelly` (Shelly gen 2, `apps/haos/esphome/garage-shelly.yaml`) |
  | `192.168.50.8` | `toilet-screen` (ESP32-P4 touchscreen panel, `apps/haos/esphome/toilet_screen.yaml`) |
  | `192.168.50.9` | `garden-plug` (smart plug in the garden) |
  | `192.168.50.10` | `supply-closet-shelly` (stock Shelly firmware, **not managed from this repo**) |
  | `192.168.50.11` | `office-3d-printer-pm` (Shelly for the office 3D printer, stock Shelly firmware, **not managed from this repo**) |

  **This table has drifted from reality once already, so read it as a record and not as an
  authority.** `dining-table-shelly` held `.5` while the table still advertised `.5` as the
  next free address, and `growatt` was allocated it before the clash was spotted. The cause
  is that the table only ever gained a row when a device was added *in this repo*: that
  Shelly has no config under `apps/haos/esphome/`, so nothing here ever recorded it. Other
  such devices may exist. **Confirm an address is dead before assigning it** — a ping from
  HAOS is enough, since VLAN 50 is client-isolated and does not answer from Trusted.

  Next free static is `.12`. `.11` went to `office-3d-printer-pm` on 2027-01-02 after a probe
  from HAOS found no ping reply and neither port 80 nor the ESPHome API port open there.
  `.10` went to `supply-closet-shelly` on 2027-01-01 after a probe
  from HAOS found no ping reply and neither the Shelly web port (80) nor the ESPHome API port
  open there. It runs stock Shelly firmware, so like `dining-table-shelly` it has no config
  under `apps/haos/esphome/` and this row is its only record. `.9` went to `garden-plug` on
  2026-12-30 after a probe from HAOS found neither a ping reply nor an open ESPHome API port there. **The toilet screen was moved
  off `.7`, which is this table's warning coming true a second time.** `.7` was reserved for the panel before being confirmed
  dead, exactly as the preceding paragraph forbids, and `garage-shelly` was then allocated it. The
  clash was caught by scanning VLAN 50 for the ESPHome API port rather than by a ping, which is
  the better check here: `.7` answers a TCP handshake naming itself `garage-shelly`, whereas a
  ping only proves something is there. `.8` and `.9` answered neither. This was caught before
  the panel was ever flashed with `.7`, so nothing had to be reflashed.
  Like every other reservation here these buy a stable name in Home
  Assistant and nothing else; the devices are still subject to the full IoT-Local policy (no
  egress, client isolation on, inbound only from Automation).
- DNS advertised via DHCP: the Omada gateway (`.1`), which forwards upstream.

## Static routes (Omada gateway)

| Destination | Next hop | Purpose |
|-------------|----------|---------|
| `100.65.0.0/16` | PiKVM `192.168.10.2` (static, VLAN 10) | **required** — reach the Omada controller at `omada.vpn.blueora.ng`, and any other mesh peer, from the LAN |

**A `/16`, deliberately.** The controller's overlay address changes whenever its mesh pod is
replaced, and a prefix covering the entire overlay never has to be re-pointed for it. That is
precisely what the retired `/32` below could not do.

The PiKVM masquerades LAN→mesh traffic (`setup-netbird-routing.sh`, `LAN_CIDR=192.168.0.0/16`),
so return traffic comes back through it. `100.65.0.0/16 dev wt0` is an ordinary kernel route the
NetBird client installs in the main table, so **no `NBResource` and no NetBird-side route
declaration is involved** — on the account side all that is needed is a policy admitting the
LAN source group to the service's group (`apps/secret/src/netbird-account/`).

> **Retired: `10.96.0.20/32` → PiKVM.** This carried the old device path to a hand-pinned Omada
> ClusterIP. That Service, its `NBResource` and its CoreDNS override were all deleted on
> 2026-10-07, so the address is now allocated to nothing and the route is dead. It is
> nevertheless **still present and enabled** in the controller (`staticrouting` entry
> `omada_gateway`, verified 2026-10-07), because both routes were kept live through the device
> migration to keep it reversible one device at a time. Delete it now that the fleet is home.

## PiKVM web UI: the certificate warning is accepted, not a defect

`https://pikvm.vpn.blueora.ng/` serves the box's **self-signed** certificate, so every browser
shows a warning that has to be clicked through. This is a deliberate, recorded trade — not an
oversight and not something to "fix" by reintroducing a proxy.

**The reverse proxy that used to front it existed for this reason and no other.** PiKVM was
published through a NetBird BYOP reverse-proxy service at `pikvm.network.vgijssel.nl`, which
terminated TLS with a real Let's Encrypt wildcard and spoke to the box over the tunnel with
verification disabled (`skip_tls_verify`, because the box's certificate is for its LAN IP, not
its overlay address). So the proxy was not adding security — the tunnel was already encrypted —
it was converting a self-signed certificate into a green padlock. Buying that cosmetic with a
proxy fleet, a minted proxy token, a registered reverse-proxy domain, a wildcard certificate,
a watchdog and two `moon` tasks is what the mesh migration deleted. Access itself is unchanged
and still mesh-only: the name resolves solely inside the overlay, and reaching it needs the
`homelab-devices` policy (`apps/secret/src/netbird-account/`).

Two upgrade paths exist, both **open follow-ups**, neither blocking:

1. **Put a real certificate on the box.** Issue `pikvm.vpn.blueora.ng` by DNS-01 — the same
   mechanism the mesh wildcard already uses, so no inbound path is needed — and install it into
   PiKVM's nginx (`/etc/kvmd/nginx/ssl/`) via `apps/pikvm`'s pyinfra deploy, with renewal driven
   from the cluster. Cleanest outcome: the box serves a name it legitimately owns. Cost is a
   certificate-distribution path onto a read-only-rootfs appliance that is not a Kubernetes
   consumer, which is why it was not done inline.
2. **Expose it as a mesh service like everything else** — a `mesh-service` exposure whose Envoy
   terminates the shared `*.vpn.blueora.ng` wildcard and re-encrypts to the box with a
   `BackendTLSPolicy`. The chart already supports exactly this (`listeners[].backend.tls`, added
   for Omada's `:8043`). The blocker is that `BackendTLSPolicy` requires `validation.hostname`
   and offers no skip-verify, and the box's self-signed certificate matches no name we could
   validate — so it needs path 1 first, or a custom CA.

Until then: click through the warning, or use `kvmd` over NetBird-SSH, which is unaffected.

## Firewall / ACL policy

Default **deny** between VLANs. Rules belong to the class, not the device:

| Source | Destination | Allow |
|--------|-------------|-------|
| 40 Trusted | all VLANs | yes — admin plane + client apps |
| 30 Automation | 50 IoT-Local | esphome native API (TCP 6053) + device HTTP |
| 30 Automation | 60 IoT-Cloud | local device APIs where they exist |
| 30 Automation | 70 Media | Sonos (UPnP/1400) + TV control |
| 50 IoT-Local | 30 Automation | **TCP 1883 only** (MQTT) |
| 50 IoT-Local | internet | **deny** |
| 60 IoT-Cloud | internet | yes |
| 60 IoT-Cloud | any VLAN | deny |
| 70 Media | 80 Shared Services | Jellyfin/Plex (TCP 8096 / 32400) |
| 70 Media | internet | yes |
| 70 Media | other VLANs | deny |
| 22 Access | 21 Trust | **`openbao.lan.blueora.ng` TCP 8200 and the Authentik VIP TCP 443, and nothing else** |
| 21 Trust | 22 Access | UDP 53820 (Octelium tunnel), TCP 6443 (secret push), TCP 443 |
| 21 / 22 | 20 Servers | **TCP 443 to the Rancher VIP `.8` only** (the cattle-cluster-agent). Deny `.9`, which is the Harvester API |
| 21 Trust | internet | egress only |
| 22 Access | internet | yes, plus inbound by DNAT (see below) |
| 21 / 22 | any other VLAN | deny |
| 40 Trusted | 21 / 22 | TCP 22 only, an optional Rancher-independent break-glass |
| 80 Shared Services | 20 Servers | **storage host:port only** |
| 80 Shared Services | internet | yes — metadata + updates |
| 80 Shared Services | 10 / 30 / 50 / 60 / 70 | deny |
| 90 Guest | internet only | fully isolated |
| any VLAN | `100.65.0.0/16` | as needed — Omada management, i.e. `omada.vpn.blueora.ng` |

### Inbound from the internet (destination NAT)

Two forwards, both to the access cluster, from the homelab's public address. They do **not** share a
destination, because Octelium's two public entry points are different kinds of object:

| WAN port | Destination | Purpose |
|----------|-------------|---------|
| TCP 443 | `192.168.22.200`, the Octelium ingress LoadBalancer address | the portal, clientless access, and the anonymous Authentik login Service |
| UDP 53820 | one data-plane node's **own** address on VLAN 22 | WireGuard |

TCP 443 reaches a Kubernetes `LoadBalancer` Service, so it has an address of its own out of
`apps/access/src/cluster-network/ippool-access-lan.yaml`. Harvester allocates that address and
`harvester-cloud-provider` hands it to kube-vip *inside* the guest cluster, which claims it by ARP
on one node's VLAN 22 interface. It is therefore an ordinary address on this subnet and needs no
route beyond the one the gateway already has.

That address is a constant rather than something to read off the cluster, because the pool it comes
from holds exactly one address. Nothing on the Kubernetes side can request a particular address:
`harvester-cloud-provider` ignores `spec.loadBalancerIP`, and the Harvester object it creates
reports an address instead of accepting one, so a one-address pool is the only way to pin it in
git. The same file explains why that does not generalise to the trust cluster.

UDP 53820 has no Service and so no address of its own. The Gateway Agent is a DaemonSet with
`hostNetwork: true`, which binds WireGuard on the data-plane node itself, so the forward has to name
that node. Two consequences follow, and both are load-bearing:

- **The target node needs a reserved address.** Nodes take DHCP leases from the VLAN 22 scope, and a
  forward that names a lease is a forward that breaks on renewal. Reserve the data-plane node by MAC
  in Omada before writing the forward.
- **One public address and one port reach exactly one Gateway.** Octelium creates one Gateway per
  data-plane node, each with its own WireGuard key pair and its own slice of the Service CIDRs,
  while the WireGuard port is a single cluster-wide value rather than a per-Gateway one. A client
  installs every Gateway as a separate peer and dials each at that Gateway's advertised address, so
  behind one public address every Gateway advertises the same `address:port` and only the one the
  forward names can complete a handshake. A second data-plane node serves clients already inside the
  network, not clients arriving from the internet.

Because the data-plane nodes sit behind this NAT rather than holding the public address themselves,
the Gateway Agent has to *discover* that address. It resolves in order: the
`octelium.com/override-gw-ip` annotation, then the explicit `octelium.com/public-ipv4` and
`octelium.com/public-ip` annotations, then the node's `ExternalIP`, then the default route's
interface, and finally public HTTP echo services. Every source except the first rejects private
addresses, so here the echo services are what answer, and they return the WAN address, which is the
wanted one. The override is a fallback for when that is wrong rather than a prerequisite, and
because it is an annotation rather than a label, no Rancher machine pool can set it: it is applied
after a node joins. The pools themselves are declared in
`apps/access/src/cluster/cluster-access.yaml`, where `octelium-dp` is the only pool these forwards
reach.

This is the only inbound forward in the network, and VLAN 22 is the only VLAN that terminates
it. A dynamic WAN address needs DDNS, since the Octelium cluster domain must resolve to it.

- **`50 IoT-Local → 30:1883` is a deliberate exception** to "IoT never initiates". ESPHome's
  native API is HA-initiated so it needs nothing, but WiCAN Pro *publishes* over MQTT.
- **Client isolation** is the mechanism for the "no peers" property: **on** for 50, 60, 90;
  **off** for 70 (Sonos grouping). Use Omada's **Client Isolation**, *not* "Guest Network"
  mode — Guest Network blocks all private subnets and would break HA→device. Wired
  equivalent is Port Isolation on the switch.
- The Hetzner NetBird proxy peer (see below) is scoped by **NetBird policy** to the Jellyfin
  host:port only. Treat it as an external member of the VLAN 80 DMZ.

## Wireless SSIDs

SSID is the only practical VLAN selector without 802.1X, so each wireless class needs its
own SSID:

| SSID | VLAN | Notes |
|------|-----:|-------|
| Home | 40 Trusted | WPA3, MacBook + iPhone |
| Home-IoT | 50 IoT-Local | **WPA2-PSK, 2.4 GHz enabled** — ESP32 gear (esphome, WiCAN Pro) is 2.4 GHz-only and often fails to associate with WPA3 or band-steered SSIDs. Client isolation on. |
| Home-Appliance | 60 IoT-Cloud | WPA2, client isolation on |
| Home-Media | 70 Media | TV, Sonos. Client isolation **off**. |
| Guest | 90 Guest | client isolation on |

Five SSIDs is the honest cost of the class model — each one adds beacon overhead on the air.
If that becomes a problem, the candidate to fold away is Home-Media into Home-IoT-Cloud (same
internet policy) at the price of losing Sonos peering.

## DNS / discovery

- **mDNS repeater** enabled on VLANs **30, 40, 50, 70** so Home Assistant and phones can
  discover esphome devices, Sonos and casting targets across the segmentation boundary.
  Omada's repeater is **all-to-all among the selected networks** — you cannot express
  pairwise relationships, so selecting these four also lets Trusted see IoT-Local.
- VLANs 21, 22, 60, 80 and 90 are deliberately **excluded**: cloud appliances integrate via
  vendor clouds, media-server clients use explicit URLs rather than discovery, and the two
  guest-cluster VLANs have nothing to discover and nothing that should discover them.
- **`*.lan.blueora.ng` is the LAN horizon**, the counterpart to `*.vpn.blueora.ng` for the mesh.
  Names in it are **unproxied Cloudflare A records pointing at private addresses**, the same
  pattern `omada` uses, rather than Omada's own LAN DNS: Omada DNS is silently bypassed by DoH
  clients, so a public record is the one answer every client agrees on. First member is
  `openbao.lan.blueora.ng` at `192.168.21.200`, the trust cluster's only LoadBalancer address.
  Authentik's name resolves to that same address: the pool there holds a single address, held by
  one ingress controller that routes both names on `:443` by hostname. So every name in this zone
  is a constant that comes out of git, not a value read off a cluster after the fact.
  - **A public name does not imply a public certificate.** OpenBao serves a private CA here on
    purpose: issuing a public certificate for the name needs ACME DNS-01, which needs the
    Cloudflare token that is stored in OpenBao. The record resolving publicly costs nothing,
    because if public DNS is down then nothing else resolves either.
  - Records in this zone are managed by `apps/network`'s Crossplane `provider-opentofu`
    (`cloudflare_dns_record`). The record outlives its management path, so it is not in the
    cold-start chain even though creating it is.
- Public DNS resolution via the gateway. **Everything now reaches the Omada controller at one
  name, `omada.vpn.blueora.ng`** — humans, on-mesh tooling AND the physical gateway/switches/APs.
  It is served by the controller's own mesh peer (`apps/network/src/mesh-omada/`), which
  publishes its current overlay address as a public A record so non-peer devices can resolve it;
  they reach that address over the LAN gateway's `100.65.0.0/16 -> PiKVM` static route. See
  openspec `netbird-peer-mesh-envoy-gateway` group 12.
  **Both legacy names are retired** (2026-10-07) and `dig @1.1.1.1` returns nothing for either:
  - `omada.network.vgijssel.nl` was the inform hostname the devices held from their original
    adoption. Dropping it during the 2026-10-06 rename, *before* they had been re-homed, is what
    took all 7 offline for 22 hours with `Inform timeout` — they were powered and on the LAN,
    simply unable to resolve their controller. It was republished until the fleet had genuinely
    migrated off it, soaked past the ~8-minute inform timeout, and only then withdrawn.
  - `omada.blueora.ng` was the short-lived device name that replaced it, pointing at the pinned
    `10.96.0.20` ClusterIP. It went when the devices did. Retiring it needed one extra step:
    the name was on the controller's own `:8043` certificate, which the mesh listener validates
    when it re-encrypts to that port. Pointing the controller at the shared `*.vpn.blueora.ng`
    wildcard instead made one certificate cover both hops, so the dedicated certificate, its
    Secret and the DNS record all became deletable together.

### Shared services (VLAN 80) — planned

The media cluster runs as VMs on Harvester with its service IP in `192.168.80.200`–`.250`.
Because `*.vgijssel.nl` is a Cloudflare wildcard that answers at **arbitrary depth**, a name
like `jellyfin.media.vgijssel.nl` resolves publicly by default, which is the wrong answer
for anything on-site. It needs **three horizons**:

| Client location | Resolves to | Path |
|-----------------|-------------|------|
| Home LAN | `192.168.80.x` | switched locally, never leaves the house |
| On the NetBird mesh, off-LAN | Jellyfin's NetBird peer IP | direct P2P WireGuard |
| Neither | Hetzner reverse-proxy public IP | proxy → mesh → home |

Without the local override, a TV on VLAN 70 would send its stream to Germany and back.

Design decisions for that path:

- **Direct peer is the primary route** for any client that can run NetBird (incl. Apple TV
  tvOS 17+ and Android TV). Plain HTTP is fine over the mesh — WireGuard already encrypts it.
- The **public reverse proxy is a fallback** for client-incapable devices (Roku, Tizen,
  webOS). It must be *public with no NetBird auth* — an auth interstitial breaks app-based
  clients. Jellyfin's own login is the gate.
- **NetBird-only proxy mode is pointless here:** anyone who could reach it could have
  connected directly to the peer instead, without the proxy hop.
- Remote streaming is capped by **home upstream**, not by the proxy. Transcoding with
  per-user bitrate limits is the lever that decides how many viewers fit.

## Switch port profiles

| Port role | Native (untagged) | Tagged | Used by |
|-----------|-------------------|--------|---------|
| Trunk (uplinks, APs) | Infra (10) | 20/21/22/30/40/50/60/70/80/90 | gateway↔switch, switch↔APs |
| Harvester LAG | Servers (20) | 21/22/30/70/80 (VM networks) | one LACP LAG per node — see harvester.md |
| PiKVM | (its untagged VLAN) | 10 | **trunk** — untagged DHCP + tagged VLAN 10 — see note |
| Access | one VLAN | — | single-VLAN endpoints |

> **PiKVM is a trunk port.** `apps/pikvm/deploy.py` configures both halves: DHCP on the
> untagged/native VLAN (which owns the default route, so the box keeps working wherever its
> port sits) **plus** a tagged 802.1Q VLAN 10 interface pinned statically to
> `192.168.10.2/24`. The static tagged address is the one that matters — it is the
> `100.65.0.0/16` static route's next hop, so the device path ingresses on `vlan10` and is
> immune to the untagged lease changing. (`rp_filter` on `vlan10` must stay **loose**: a
> device packet arrives there with an untagged-VLAN source address, and strict reverse-path
> filtering would drop it silently.)

Harvester nodes are **LACP LAGs** with VLAN 20 untagged (PVID 20) and the VM networks
tagged. Full detail, including why the installer's VLAN ID is left unset, in
`apps/network/harvester.md`.

## Migration / cutover (modem → Omada)

1. Bridge the ISP modem; bring up the Omada gateway with its **default LAN =
   `192.168.0.0/24`, gateway `.1`** so every existing device (incl. the PiKVM on DHCP) keeps
   working. Modem DHCP off. *(Done.)*
2. Add static route `100.65.0.0/16 → PiKVM`; confirm the PiKVM NetBird routing peer + the
   account policy admitting the LAN source group are up. Adopt gateway/switch/APs with
   Inform URL `omada.vpn.blueora.ng`. **The inform target is fixed at adoption** — no later
   controller setting, config push or reboot can move it, so getting this right here is what
   avoids a device migration afterwards (openspec group 12).
3. Create VLANs 10/20/30/40/50/60/70/80/90 with the DHCP pools, reservations, isolation
   settings and SSIDs above. *(VLAN 20 done.)*
4. Migrate clients onto their VLANs incrementally. Move the PiKVM's access port to VLAN 10;
   it re-leases into `192.168.10.x` (use its reservation). Confirm PiKVM reachable on VLAN 10.
5. **Repoint before removing anything:** static route → `100.65.0.0/16 → 192.168.10.2`
   (the PiKVM's static VLAN 10 address). (`PIKVM_LAN_CIDR` is already `192.168.0.0/16`, so
   the masquerade needs no change.)
6. With nothing left on it, delete the default `192.168.0.0/24` LAN.

The default LAN must survive until step 5 is verified — adoption (step 2) is **not** the
finish line.

### Symptom → cause

- **A node configured statically on a VLAN can't ping its gateway, but DHCP hands out a
  `192.168.0.x` address.** The port is still on the default LAN: either the VLAN does not
  exist yet or the port/LAG profile's PVID is wrong. Not a LACP problem — a working DHCP
  lease proves the link forwards.
