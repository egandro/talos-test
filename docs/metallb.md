# MetalLB: internal-network and external-network load balancers

MetalLB advertises via L2 (ARP) by default, with BGP as an alternative per pool
(see section 6). Two separate load-balancer IP classes are exposed through
dedicated CAPMOX nodes, each attached to its own Proxmox bridge:

| Class | Bridge | Extra NIC | Purpose |
| --- | --- | --- | --- |
| `internal-network` | `vmbr3` | `net2` (`ens20`) | internal traffic, e.g. company VPN |
| `external-network` | `vmbr4` | `net2` (`ens20`) | external traffic, real internet IPs through firewall rules |

If a node carries both extra bridges, the second extra NIC (`net3`) typically
becomes `ens21`; verify interface names on the node.

Two dedicated worker nodes per class provide L2 redundancy:

- 2 x `internal-network` nodes with an extra NIC on `vmbr3`
- 2 x `external-network` nodes with an extra NIC on `vmbr4`

(If one set of dedicated nodes should carry both bridges instead, give those
nodes both extra NICs and keep the `L2Advertisement` interface/node selectors
below.)

The Talos API VIP and the existing lab MetalLB pool stay on `vmbr1` (`eth1`,
`172.16.173.222-224`) and are unrelated to the two new classes.

## 1. Proxmox bridges and CAPMOX permissions

`vmbr3` and `vmbr4` must exist on every Proxmox node (or SDN equivalent) and be
reachable L2 segments from the hosts that need to reach the load-balancer IPs:

- `vmbr3`: internal network (company VPN / private clients)
- `vmbr4`: external network (public IP subnet behind the firewall rules)

Add both bridges to the CAPMOX token's SDN permissions (`CAPMOX_BRIDGES`) and
re-run `make pve-token` when creating/updating the token:

```dotenv
CAPMOX_BRIDGES="vmbr0 vmbr1 vmbr3 vmbr4"
```

## 2. Node addresses on `vmbr3`/`vmbr4`

Each dedicated node needs an IPv4 address in the same subnet as the load-balancer
IPs it advertises (MetalLB L2 answers ARP on that interface). Define separate
`GlobalInClusterIPPool` resources for the node addresses, e.g.:

```yaml
apiVersion: ipam.cluster.x-k8s.io/v1alpha2
kind: GlobalInClusterIPPool
metadata:
  name: internal-network-nodes
  namespace: capi
spec:
  addresses:
    - "10.30.0.11-10.30.0.12/24"
  gateway: 10.30.0.1
  prefix: 24
---
apiVersion: ipam.cluster.x-k8s.io/v1alpha2
kind: GlobalInClusterIPPool
metadata:
  name: external-network-nodes
  namespace: capi
spec:
  addresses:
    - "203.0.113.11-203.0.113.12/24"
  gateway: 203.0.113.1
  prefix: 24
```

Keep the node range and the MetalLB load-balancer IP range disjoint in each subnet.

## 3. Dedicated CAPMOX node groups

Each class is a `MachineDeployment` with `replicas: 2` and a
`ProxmoxMachineTemplate` that adds the class bridge as an extra NIC
(`network.networkDevices`). Copy the existing worker template and change:

- CPU/memory/disk as needed (the local template is selected per target node)
- add the extra NIC (`net2` on `vmbr3` for `internal-network`, or `net2` on
  `vmbr4` for `external-network`), with `ipPoolRef` pointing at that class's
  node pool
- `allowedNodes` if the bridges only exist on specific Proxmox nodes

Example extra device for an `internal-network` node (`net0`/`net1` from the
normal worker template stay unchanged):

```yaml
      network:
        networkDevices:
          - name: net0
            bridge: vmbr0
            model: virtio
            defaultIPv4: false
            ipPoolRef:
              - apiGroup: ipam.cluster.x-k8s.io
                kind: GlobalInClusterIPPool
                name: talos-test-nat
          - name: net1
            bridge: vmbr1
            model: virtio
            defaultIPv4: true
          - name: net2                     # net2 on vmbr4 for external-network nodes
            bridge: vmbr3                  # external-network: vmbr4
            model: virtio
            defaultIPv4: false
            ipPoolRef:
              - apiGroup: ipam.cluster.x-k8s.io
                kind: GlobalInClusterIPPool
                name: internal-network-nodes   # external-network: external-network-nodes
```

Use `MachineDeployment`s in the CAPMOX namespace (`capi`), e.g.
`talos-test-internal-network` and `talos-test-external-network`, each with its
own `ProxmoxMachineTemplate`.

### Placement across Proxmox hosts (CAPI limits)

CAPI/CAPMOX has **no hard anti-affinity** across Proxmox hosts:

- CAPI has no "spread these Machines onto different Proxmox hosts" field.
- CAPMOX's scheduler only does best-effort balancing by VM count and memory
  within `allowedNodes`; it does not guarantee two replicas land on two
  different hosts.

To guarantee the two nodes of a class are on two different Proxmox hosts, use
**two single-replica `MachineDeployment`s per class**, each pinned to one host
via `allowedNodes` (4 `MachineDeployment`s total):

- `internal-network`: one with `allowedNodes: [pve1]`, one with
  `allowedNodes: [pve2]`
- `external-network`: one with `allowedNodes: [pve2]`, one with
  `allowedNodes: [pve3]`

Pinning guarantees the creation placement. It also means a pinned Machine is
not automatically rescheduled elsewhere if its host fails; a replacement on
another host requires changing `allowedNodes`/recreating the Machine.

The 4 pinned deployments use separate `ProxmoxMachineTemplate`s with
`allowedNodes: [<host>]`:

| MachineDeployment | `replicas` | `allowedNodes` | Extra NIC |
| --- | --- | --- | --- |
| `talos-test-internal-network-pve1` | 1 | `[pve1]` | `net2` on `vmbr3` |
| `talos-test-internal-network-pve2` | 1 | `[pve2]` | `net2` on `vmbr3` |
| `talos-test-external-network-pve2` | 1 | `[pve2]` | `net2` on `vmbr4` |
| `talos-test-external-network-pve3` | 1 | `[pve3]` | `net2` on `vmbr4` |

Pattern for one pinned deployment (repeat for the other 3):

```yaml
apiVersion: infrastructure.cluster.x-k8s.io/v1alpha2
kind: ProxmoxMachineTemplate
metadata:
  name: talos-test-internal-network-pve1
  namespace: capi
spec:
  template:
    spec:
      allowedNodes:
        - pve1
      templateSelector:
        matchTags:
          - capi
          - talos
          - template
          - qemu
        matchPolicy: exact
      storage: local-zfs
      # ... same clone/CPU/memory/disk/network config as the class template,
      # with the class's extra NIC (net2 on vmbr3 or vmbr4)
---
apiVersion: cluster.x-k8s.io/v1beta2
kind: MachineDeployment
metadata:
  name: talos-test-internal-network-pve1
  namespace: capi
  labels:
    cluster.x-k8s.io/cluster-name: talos-test
spec:
  clusterName: talos-test
  replicas: 1
  selector:
    matchLabels: {}
  template:
    metadata:
      labels:
        cluster.x-k8s.io/cluster-name: talos-test
        network: internal-network
    spec:
      clusterName: talos-test
      version: v1.37.1
      bootstrap:
        configRef:
          apiGroup: bootstrap.cluster.x-k8s.io
          kind: TalosConfigTemplate
          name: talos-test-worker
      infrastructureRef:
        apiGroup: infrastructure.cluster.x-k8s.io
        kind: ProxmoxMachineTemplate
        name: talos-test-internal-network-pve1
```

**Hosts needed:** at least **2 Proxmox hosts** per class (so both nodes of a
class can sit on distinct hosts). For both classes with the lab's 3 hosts, use
e.g. internal = `pve1` + `pve2`, external = `pve2` + `pve3`: each class has two
speakers on different hosts, and losing any single host leaves at least one
speaker per class.

Interface names inside Talos depend on device order; verify with:

```bash
talosctl --talosconfig cluster/talosconfig -n <node-ip> get links
```

`net0`/`net1` are typically `eth0`/`eth1`, the extra NICs `eth2`/`eth3`.

### Node labels

Label the two nodes of each class so MetalLB only advertises there:

```bash
kubectl --kubeconfig cluster/kubeconfig label node <node-1> <node-2> \
  network=internal-network --overwrite
kubectl --kubeconfig cluster/kubeconfig label node <node-3> <node-4> \
  network=external-network --overwrite
```

If the nodes should not run regular workloads, taint them as well, e.g.
`network=internal-network:NoSchedule`; make sure the MetalLB speaker DaemonSet
tolerates that taint (add a toleration if using the native manifests/Helm
values).

## 4. MetalLB address pools and L2 advertisements

One `IPAddressPool` + one `L2Advertisement` per class. The L2 advertisements use
`nodeSelectors` to restrict which speakers answer ARP, and `interfaces` to pick
the bridge NIC (MetalLB interface name, not the Proxmox `netN` name).

```yaml
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: internal-network
  namespace: metallb-system
spec:
  addresses:
    - 10.30.0.200-10.30.0.210
  autoAssign: false
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: internal-network
  namespace: metallb-system
spec:
  ipAddressPools:
    - internal-network
  nodeSelectors:
    - matchLabels:
        network: internal-network
  interfaces:
    - ens20
---
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: external-network
  namespace: metallb-system
spec:
  addresses:
    - 203.0.113.200-203.0.113.210
  autoAssign: false
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: external-network
  namespace: metallb-system
spec:
  ipAddressPools:
    - external-network
  nodeSelectors:
    - matchLabels:
        network: external-network
  interfaces:
    - ens20   # ens21 if the external NIC is net3 on a node with both bridges
```

`autoAssign: false` keeps services without an explicit pool/IP on the existing
lab pool; assign the class explicitly:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: example
  annotations:
    metallb.io/address-pool: internal-network
    # optional fixed load-balancer IP:
    # metallb.io/loadBalancerIPs: 10.30.0.200
spec:
  type: LoadBalancer
  # ...
```

Or pin a specific load-balancer IP with `metallb.io/loadBalancerIPs` (or
`spec.loadBalancerIP`).

## 5. VIPs, Services, and DNS pattern

- **Node IPs on `vmbr3`/`vmbr4`** are underlay addresses for the speaker nodes;
  do not publish them in DNS.
- **MetalLB load-balancer IPs (VIPs)** are the service entry points: one VIP
  per `Service` (or fixed via `metallb.io/loadBalancerIPs`).
- **DNS** points one A/AAAA record at the VIP, not at node IPs. No DNS
  round-robin across nodes: MetalLB handles failover of the VIP, while DNS
  round-robin would keep handing out a dead node.
- For an app exposed on both classes, create two `Service`s with the same
  selector — one annotated with the `internal-network` pool, one with
  `external-network` — and use split-horizon DNS (VPN/internal DNS resolves the
  internal VIP; public DNS resolves the external VIP), or separate hostnames.
- `external-dns` can publish the VIP automatically from the
  `Service`/`Ingress` `.status.loadBalancer.ingress` if desired.

## 6. Advertising mode: L2 (ARP) or BGP

MetalLB supports both modes. Choose per pool: use an `L2Advertisement` **or** a
`BGPAdvertisement` for a pool, not both at once. Different pools can use
different modes (e.g. internal L2, external BGP).

### L2 (ARP/NDP)

- Speaker answers ARP (IPv4) / NDP (IPv6) for the VIP on the selected interface.
- Works when the VIP subnet's gateway/router is on the same L2 segment as
  `vmbr3` (internal) or `vmbr4` (external).
- One active node per VIP, the second node takes over on failure (ARP
  takeover); no router/BGP configuration needed.
- Configured with `L2Advertisement` + `interfaces`/`nodeSelectors` (examples
  above). This is what the repo currently uses on `vmbr1`.

### BGP

- Speakers peer with the firewall/router and advertise VIPs as `/32` routes.
- No ARP for the VIP; the upstream router forwards traffic to the advertising
  speaker node.
- Both nodes can advertise the same VIP at once → ECMP/active-active.
- Needed when VIPs are not on the router's L2 segment (routed/L3 network) or
  when ECMP across multiple routers/firewalls is wanted.
- Requires a BGP-capable firewall/router plus `BGPPeer` and `BGPAdvertisement`
  resources; `nodeSelectors` still restrict which speakers advertise.

Example external pool via BGP (replace ASNs/peer address):

```yaml
apiVersion: metallb.io/v1beta1
kind: BGPPeer
metadata:
  name: external-firewall
  namespace: metallb-system
spec:
  myASN: 64512
  peerASN: 64513
  peerAddress: 203.0.113.1
---
apiVersion: metallb.io/v1beta1
kind: BGPAdvertisement
metadata:
  name: external-network
  namespace: metallb-system
spec:
  ipAddressPools:
    - external-network
  nodeSelectors:
    - matchLabels:
        network: external-network
```

### Firewall behavior

- **Internal (`vmbr3`)**: clients reach the load-balancer IPs over the company
  VPN/private routing; firewall rules only need to allow the intended clients
  to the advertised ports.
- **External (`vmbr4`)**: real internet traffic reaches the public
  load-balancer IPs through the upstream/Proxmox firewall rules; allow only the
  published ports/services from the internet, and keep the rest blocked.
- Regular lab services currently using the `vmbr1` pool are
  unaffected.

## Current automation

`make metallb` installs MetalLB and the lab pool (`talos-pool` +
`talos-l2`) on `vmbr1` (`eth1`); `make metallb-remove` removes it. The
internal/external pools above are additional resources in `metallb-system`;
the dedicated CAPMOX node groups and bridge permissions are not automated
yet.
