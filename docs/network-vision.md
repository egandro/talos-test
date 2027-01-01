# Network vision: management, fabric, world

Target three-plane network layout for Talos + CAPMOX, keeping the current lab
management network and NAT uplink:


> **Status: open for discussion.** Nothing in this document is implemented yet
> (the lab today only has `vmbr0` NAT and `vmbr1` management). Bridge numbering
> (`vmbr0` NAT, `vmbr1` management, `vmbr2` fabric, `vmbr3` world), bridge vs.
> VLAN layout, IP pools, and dedicated world/MetalLB nodes are all proposals
> and can still change.
>
> Planned DNS change for `proxmox-docker-testing`: replace the `dnsmasq`
> container with [Technitium DNS Server](https://github.com/TechnitiumSoftware/DnsServer)
> (DHCP/DNS, custom records, API, lease persistence). Scope and migration are
> still open.


| Plane | Bridge | PVE bridge IP | DHCP | Purpose |
| --- | --- | --- | --- | --- |
| 1. Management | `vmbr1` (+ `vmbr0` NAT uplink) | yes (`vmbr1` lab services, `vmbr0` NAT gateway) | yes on management for non-Talos; Talos static | Talos management, bootstrap, internet egress, `talosctl`/`kubectl`, lab DNS |
| 2. Overlay fabric | `vmbr2` | no | no | Talos node-to-node / Kubernetes CNI underlay |
| 3. World | `vmbr3` (new) | no | no | MetalLB + ingress on selected nodes only |

```
        +--------------------------------------------------------------+
        |  vmbr0 (NAT uplink, 172.30.0.0/24)  <->  vmbr1 (management,  |
        |  internet gateway, metric 100          172.16.173.0/24,       |
        |                                        DNS/dnsmasq, VIP,       |
        |                                        bootstrap, lab services)|
        +------------------------------+-------------------------------+
                                       |
                          node-to-node fabric (vmbr2,
                          IP-less bridge, no DHCP, no gateway)
                                       |
              +------------------------+------------------------+
              |                                                 |
  +-----------+------------+                     +--------------+-------------+
  | normal workers          |                     | dedicated external nodes   |
  | mgmt (vmbr1+vmbr0)      |                     | mgmt (vmbr1+vmbr0)         |
  | fabric (vmbr2)          |                     | fabric (vmbr2)             |
  |                         |                     | world (vmbr3)              |
  +-------------------------+                     +--------------+-------------+
                                                                 |
                                                    World (vmbr3, public IPs,
                                                    firewall/routing, no DHCP)
                                                                 |
                                                    MetalLB world pool ->
                                                    ingress-nginx
```

## 1. Management / standalone Talos (`vmbr1` + `vmbr0` NAT uplink)

Current lab layout is already the management plane:

- **`vmbr1`** (`172.16.173.0/24`) is the internal management/lab network:
  Talos/CAPI default network, API VIP `172.16.173.30`, dnsmasq/lab DNS,
  step-ca, lab DHCP range for other VMs, static CAPMOX IPAM `172.16.173.40-49`.
- **`vmbr0`** (`172.30.0.0/24`) is the NAT/internet uplink: gateway
  `172.30.0.1`, default route metric 100, CAPMOX NAT pool
  `172.30.0.50-59`.
- Talos management addresses are static via CAPMOX IPAM (CAPMOX has no DHCP
  option in `ProxmoxMachineTemplate`; DHCP on the bridge is for other guests).
- Management carries the Talos API/`talosctl` endpoint, the control-plane VIP
  and the Kubernetes API; the world network never carries the API.
- `vmbr0` NAT is the internet egress for image pulls and Proxmox API access;
  `vmbr1` has the CAPI default/Talos endpoints.
- Bootstrap (kind/CAPI controller) is attached to the management segment
  (`pve-cluster_vmbr1` Docker network) and reaches Talos management IPs/VIP
  there.
- DNS servers live on management / lab DNS.

## 2. Overlay fabric (`vmbr2`)

- Pure L2 bridge spanning the Proxmox nodes; the **PVE bridge has no IP and no
  DHCP**.
- Talos nodes still get an IP on this NIC (static from a dedicated private IPAM
  pool, no default route/gateway) — the Kubernetes overlay needs a node
  address as its VXLAN/tunnel endpoint.
- Flannel/Cilium runs over this NIC (`KubeFlannelCNIConfig.extraArgs:
  ["--iface=<fabric nic>"]`), so pod-to-pod traffic stays on the fabric.
- Node-to-node traffic only; no gateway, no internet, no DHCP.
- `ProxmoxMachineTemplate`: extra NIC (`net2`) on `vmbr2` with its own
  `GlobalInClusterIPPool`; every Talos node has mgmt + NAT + fabric.

If the fabric interface truly had no IP at all, no CNI overlay (Flannel VXLAN,
Cilium, etc.) could run on it; "IP-less" belongs to the Proxmox bridge, not to
the Talos interface.

## 3. World (`vmbr3`)

- **New** external L2/L3 segment for public/real internet IPs, behind firewall
  rules. It does not exist in the current lab yet.
- Attached **only to dedicated external nodes** as an extra NIC (`net3` on
  `vmbr3`); normal workers do not get it.
- External nodes have static node IPs and a MetalLB address pool on this
  segment; ingress-nginx/LB workloads are pinned to those nodes (labels/taints;
  see [`metallb.md`](metallb.md) for the pool/node-selector pattern, noting the
  bridge mapping here supersedes its `vmbr2` internal-network example).
- No default route here: outbound internet still goes through management/NAT;
  the connected world subnet handles replies for inbound VIP traffic. Use
  policy routing/upstream firewall rules if asymmetric routing needs it.
- L2/ARP (MetalLB) or BGP to the upstream firewall; inbound firewall rules allow
  only published ports.
- No DHCP; static IPs from a dedicated IPAM pool disjoint from the MetalLB
  pool.
- Internal-only load-balancer VIPs, if needed, belong on management (`vmbr1`),
  not on the fabric bridge.

## CAPMOX mapping

Proposed `networkDevices` order:

| NIC | Bridge | Plane | Applied to |
| --- | --- | --- | --- |
| `net0` | `vmbr0` | NAT/internet uplink | all nodes |
| `net1` | `vmbr1` | management | all nodes |
| `net2` | `vmbr2` | overlay fabric | all nodes |
| `net3` | `vmbr3` | world | dedicated external nodes |

- IPAM pools: `vmbr0` NAT (existing), `vmbr1` management (existing), new
  private pool for `vmbr2`, new external pool for `vmbr3`.
- `net0` has `defaultIPv4: false` + NAT pool (metric 100); `net1` has
  `defaultIPv4: true` (management/VIP, metric 200); `vmbr2`/`vmbr3` use
  `defaultIPv4: false` with their own `ipPoolRef`.
- `CAPMOX_BRIDGES="vmbr0 vmbr1 vmbr2 vmbr3"` so the CAPMOX token has SDN.Use on
  all bridges.
- External node groups can restrict placement with `allowedNodes` and/or pin
  single-replica `MachineDeployment`s per Proxmox host; see
  [`metallb.md`](metallb.md).
- CAPMOX uses full (non-linked) clones (`full: true`), onboot enabled.

## VLAN per cluster (multiple Kubernetes clusters)

Multiple Talos/CAPMOX clusters share the same three bridges, separated by
VLANs instead of creating a new bridge set per cluster:

- Make the Proxmox bridges **VLAN-aware** (`bridge-vlan-aware yes` with the
  allowed `bridge-vids` range) and trunk them to the upstream
  switch/firewall as needed.
- Give each cluster its own VLAN IDs per plane, e.g.
  `CLUSTER_VLAN_MGMT`, `CLUSTER_VLAN_FABRIC`, `CLUSTER_VLAN_WORLD`.
- CAPMOX `ProxmoxMachineTemplate` `networkDevices` sets `vlan: <id>` on each
  NIC (`net0` management VLAN, `net1` fabric VLAN, `net2` world VLAN on
  external nodes).
- Fabric VLAN (`vmbr2`) stays pure L2 per cluster: no host IP, no DHCP, no
  gateway; clusters cannot ARP/see each other's overlays, VIPs or pod traffic.
- Management VLAN carries that cluster's Talos API/VIP, dnsmasq/DHCP (if
  any), bootstrap and internet NAT path; the `kind` bootstrap Docker network
  attaches to the cluster's management VLAN.
- World VLAN is the access/trunk VLAN for that cluster's external MetalLB
  pool; firewall rules and public ranges are per cluster/VLAN.
- Even with VLAN isolation keep cluster resources disjoint: CAPMOX
  cluster name/namespace, VMID range, IPAM pools, VIPs, MetalLB address
  pools, and kubeconfig/talosconfig output dirs.
- A single cluster can span multiple Proxmox hosts; multi-cluster isolation
  comes from VLAN tags, not separate bridges.

## Routing and bootstrap rules

- Default route stays on the NAT/NAT-adjacent management path (currently
  `vmbr0` metric 100); fabric and world have no default routes.
- Talos API VIP and Kubernetes API VIP stay on management (`vmbr1`).
- `kind`/CAPI bootstrap needs a path to Talos management IPs (currently via
  `pve-cluster_vmbr1`/management segment).
- Pod/service CIDRs are internal to Kubernetes; Flannel uses the fabric NIC,
  MetalLB advertises world IPs only from the external nodes.
- No DHCP on fabric or world; management DHCP (if enabled) does not serve
  CAPMOX Talos nodes.
