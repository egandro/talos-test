# MetalLB: management, office and public load balancers

MetalLB runs in L2 (ARP) mode by default. Each ingress plane has its own
MetalLB address pool, L2 advertisement, ingress-nginx controller and ingress
class:

| Plane | Bridge / NIC | MetalLB pool | Pool name | Speaker nodes | Ingress controller / class |
| --- | --- | --- | --- | --- | --- |
| management | `vmbr1` / `eth1` | `172.16.10.200-249` | `management` | all nodes | `management-ingress` / `management-ingress` |
| office | `vmbr3` / `eth3` | `172.16.30.200-249` | `office` | `ingress-plane=office` | `office-ingress` / `office-ingress` |
| public | `vmbr4` / `eth3` | `172.16.40.200-249` | `public` | `ingress-plane=public` | `public-ingress` / `public-ingress` |

The API VIP `172.16.10.30` stays on `vmbr1`/`eth1` and is not managed by
MetalLB.

## Node network mapping

All Talos nodes have:

- `net0` on `vmbr0` (NAT egress)
- `net1` on `vmbr1` (management, API VIP)
- `net2` on `vmbr2` (fabric, Flannel `--iface=eth2`)

Dedicated ingress workers add one extra NIC:

- office ingress workers: `net3` on `vmbr3`, node pool
  `172.16.30.40-99` (`<cluster>-office`)
- public ingress workers: `net4` on `vmbr4`, node pool
  `172.16.40.40-99` (`<cluster>-public`)

CAPMOX numbers the Talos interfaces by their order in `networkDevices`
(`eth0`, `eth1`, ...), so both ingress worker types have four NICs and name
the extra one `eth3` even though the public Proxmox device is `net4`.

Office workers never get `vmbr4`; public workers never get `vmbr3`. The node
address pools are separate from the MetalLB VIP ranges.

## Dedicated ingress nodes

`make talos-ingress-nodes` creates two single-replica `MachineDeployment`s per
plane, each pinned to a different Proxmox host via `allowedNodes` (4 nodes
total by default):

| Plane | MachineDeployments | Default PVE hosts |
| --- | --- | --- |
| office | `<cluster>-office-ingress-<pve>` | `pve1`, `pve2` |
| public | `<cluster>-public-ingress-<pve>` | `pve2`, `pve3` |

Override the placement with `TALOS_OFFICE_INGRESS_PVES` and
`TALOS_PUBLIC_INGRESS_PVES`. The script waits for the nodes, then labels them
`ingress-plane=office` / `ingress-plane=public` and `ingress-pve=<pve>`.
MetalLB and ingress-nginx use those labels for node selection.

One node per plane can fail while the other keeps advertising the VIPs.
Pinned Machines are not automatically rescheduled to a third host; change the
env/placement and recreate the MachineDeployment to move one.

## MetalLB resources

`make metallb` installs MetalLB and applies the three pools:

- `management`: `172.16.10.200-249`, L2 on `eth1` (no node selector)
- `office`: `172.16.30.200-249`, L2 only on `ingress-plane=office` nodes,
  interface `eth3`
- `public`: `172.16.40.200-249`, L2 only on `ingress-plane=public` nodes,
  interface `eth3`

`office` and `public` use `autoAssign: false`; their services pin a VIP with
`metallb.io/loadBalancerIPs`. Services sharing the office ingress address
(e.g. office ingress-nginx and GitLab Shell) use
`metallb.io/allow-shared-ip: nginx` plus the same fixed IP.

Example of a service on the office pool:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: example
  annotations:
    metallb.io/loadBalancerIPs: 172.16.30.201
spec:
  type: LoadBalancer
  # ...
```

## Ingress controllers and applications

`make ingress` always installs `management-ingress` and installs
`office-ingress` / `public-ingress` only when nodes carrying the matching
`ingress-plane` label exist. Each controller runs in its own namespace with
the same release name, class and a fixed LoadBalancer IP:

| Namespace / release | Class | LB IP | Scheduling |
| --- | --- | --- | --- |
| `management-ingress` | `management-ingress` | `172.16.10.200` | nodes without `ingress-plane` (regular workers) |
| `office-ingress` | `office-ingress` | `172.16.30.200` | `ingress-plane=office` |
| `public-ingress` | `public-ingress` | `172.16.40.200` | `ingress-plane=public` |

Internal lab apps (GitLab, registry, monitoring, Artifact Keeper, Garage S3)
use `ingressClassName: office-ingress` and the office VIPs
`172.16.30.200-249`. The public nginx demo uses `public-ingress` and
`172.16.40.200`. Public apps should use a separate hostname from the private
app (e.g. `app.lab.home.arpa` and `app-public.lab.home.arpa`).

Each plane has its own cert-manager ClusterIssuer so the HTTP-01 solver
creates the challenge Ingress on the matching controller:

- `step-ca-acme` -> `office-ingress`
- `step-ca-acme-public` -> `public-ingress`
- `step-ca-acme-management` -> `management-ingress`

## DNS

- Management/admin names stay on `vmbr1`.
- Internal app names -> office VIPs `172.16.30.200-249`.
- Public names (including `nginx.lab.home.arpa`) -> public VIP
  `172.16.40.200`.
- Do not publish node addresses in DNS; publish the MetalLB VIP.

## Advertising mode

L2 (ARP/NDP) is implemented as described above. Per-pool BGP can be used
instead of L2Advertisement when VIPs are routed rather than on the same L2
segment; configure a `BGPPeer` and `BGPAdvertisement` for the pool and keep
the same `nodeSelectors` to restrict which ingress nodes advertise it. Do not
use both L2Advertisement and BGPAdvertisement for the same pool.

## Remove

`make metallb-remove` removes MetalLB and its namespace/resources.

## Manual inspection

```bash
kubectl --kubeconfig cluster/kubeconfig -n metallb-system get ipaddresspools,l2advertisements
kubectl --kubeconfig cluster/kubeconfig get nodes -L ingress-plane,ingress-pve
kubectl --kubeconfig cluster/kubeconfig get ingressclasses
```
