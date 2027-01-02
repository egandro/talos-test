# Network: vmbr0–vmbr4

Implemented five-plane layout.

| Bridge | Plane | Subnet | DHCP | Attached | Purpose |
| --- | --- | --- | --- | --- | --- |
| `vmbr0` | NAT egress | `172.30.0.0/24` | no | PVE, all Talos nodes | outbound internet |
| `vmbr1` | management | `172.16.10.0/24` | no | PVE, all Talos nodes, bootstrap, operator host | operator/control only |
| `vmbr2` | fabric | `172.16.20.0/24` | no | PVE, all Talos nodes/VMs | Ceph, PBS replication, Garage RPC, CNI underlay |
| `vmbr3` | private/office | `172.16.30.0/24` | yes | PVE, private services/clients, office ingress nodes, operator host | internal services + office ingress |
| `vmbr4` | public/DMZ | `172.16.40.0/24` | no | PVE, public ingress nodes, public client, operator host | public ingress only |

No VLANs yet. Later VLAN tags can split management/private or multiple clusters on the same bridges.

## Addressing convention

- Third octet = plane: `10` management, `20` fabric, `30` office, `40` public.
- Last octet = role:

| Suffix | Role |
| --- | --- |
| `.1` | gateway |
| `.10` | DNS/DHCP (Technitium) |
| `.11-.13` | PVE hosts `pve1-pve3` |
| `.14-.17` | PBS, PDM, step-ca, ntfy |
| `.20-.21` | jumphost/HAProxy, Garage endpoint |
| `.30` | Talos API VIP |
| `.31-.39` | fabric Garage nodes |
| `.40-.99` | Talos node IPAM |
| `.100-.199` | DHCP (office only) |
| `.200` | primary ingress VIP per plane |
| `.201-.203` | DB RW/RO, Valkey HA VIPs |
| `.200-.249` | MetalLB VIP block |
| `.250` | local CAPMOX registry |

## Service placement

- **`vmbr1`**: PVE API/SSH, PBS UI, Talos API VIP `172.16.10.30`, bootstrap, CA/DNS admin, jumphost, Garage admin UI, operator host. No user-facing ingress.
- **`vmbr2`**: Ceph public+cluster traffic, PBS data/replication, Garage RPC, Talos/CNI east-west. No client access.
- **`vmbr3`**: Garage S3 API, Postgres, Technitium DNS/DHCP, office clients, office MetalLB VIPs/ingress `172.16.30.200-249`.
- **`vmbr4`**: public MetalLB VIPs/ingress `172.16.40.200-249` only. No raw Postgres, Garage admin, or cluster API.

## DHCP / DNS

Real deployments use the company DNS/DHCP. In the lab, Technitium forwards to Docker's internal DNS (`127.0.0.11`), so the host PC cannot use Technitium as its resolver — that would loop. The host keeps its normal DNS and gets lab names from `/etc/hosts`.

- Technitium is attached to `vmbr1` (admin) and `vmbr3` (DNS/DHCP for private clients).
- `vmbr3`: DHCP range `172.16.30.100-199`, DNS `172.16.30.10`, no gateway injected.
- `vmbr1`: optional reservation-only scope for throwaway admin VMs.
- No DHCP on `vmbr2` or `vmbr4`. Talos nodes use static CAPMOX IPAM.

## Host PC access

Docker host routes directly to bridge subnets; no port publishing.

- Host reaches `vmbr1`, `vmbr3`, `vmbr4`.
- Host has no route/firewall access to `vmbr2`.
- `/etc/hosts` blocks: management names → `vmbr1` IPs; private/office names → `vmbr3` VIPs; public names → `vmbr4` VIPs.
- One hostname maps to one IP. If the same app is private and public, use separate single-label FQDNs under `lab.home.arpa`, e.g. `app.lab.home.arpa` (`vmbr3`) and `app-public.lab.home.arpa` (`vmbr4`), so `*.lab.home.arpa` TLS still matches.

## Talos / CAPMOX mapping

All nodes:

- `net0` → `vmbr0` NAT pool `172.30.0.40-172.30.0.99`
- `net1` → `vmbr1` management `172.16.10.40-172.16.10.99`, Talos API VIP
- `net2` → `vmbr2` fabric pool `172.16.20.40-172.16.20.99`, `defaultIPv4: false`
- Flannel `--iface=eth2`

Dedicated ingress workers:

| Role | Extra NIC | Node pool | MetalLB pool | Notes |
| --- | --- | --- | --- | --- |
| normal worker | none | mgmt pool | none | `net0`–`net2` only |
| office ingress | `net3` → `vmbr3` | `172.16.30.40-172.16.30.99` | office `172.16.30.200-249` on `eth3` | dedicated MachineDeployment; `office-ingress` |
| public ingress | `net4` → `vmbr4` | `172.16.40.40-172.16.40.99` | public `172.16.40.200-249` on `eth3` | dedicated MachineDeployment; `public-ingress` |

- Office workers never get `vmbr4`; public workers never get `vmbr3`.
- Two ingress workers per plane, pinned to separate Proxmox hosts (`make talos-ingress-nodes`).
- CAPMOX names Talos NICs by list order, so the extra NIC is `eth3` on both ingress node types.
- Management ingress runs on regular workers on `vmbr1` at `172.16.10.200`.
- `CAPMOX_BRIDGES="vmbr0 vmbr1 vmbr2 vmbr3 vmbr4"`.

## Docker mapping

- Compose networks `vmbr1`–`vmbr4` with the subnets above; `vmbr2`–`vmbr4` are `internal: true`.
- Attach `pve1`–`pve3` to all networks and map matching `vmbrN` bridges inside the PVE containers.
- Backend/public services and ingress nodes get extra NICs only on their plane.
