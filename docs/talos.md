# Talos node access

Talos Linux has **no SSH server**. Use the Talos API (`talosctl` over mTLS on
port 50000) or Kubernetes tooling instead.

## Install talosctl

```bash
# Debian / Ubuntu
curl -sL https://talos.dev/install | sh
# macOS
brew install talosctl
# Arch Linux
sudo pacman -Syu talosctl

# Verify
talosctl version --client
```

List node names and IPs:

```bash
kubectl --kubeconfig cluster/kubeconfig get nodes -o wide
```

## `talosctl` targeted at one node

`talosctl` uses `cluster/talosconfig`. Select a node with `-n <node-ip>` (use
the node's own IP, not the VIP):

```bash
export TALOSCONFIG="$PWD/cluster/talosconfig"

talosctl -n 172.16.173.42 logs machined
talosctl -n 172.16.173.42 logs kubelet
talosctl -n 172.16.173.42 read /etc/os-release
talosctl -n 172.16.173.42 get links
talosctl -n 172.16.173.42 dashboard
talosctl -n 172.16.173.42 copy /var/log/messages ./messages
```

`talosctl` has no `ssh` or interactive `shell` command; it exposes read/log/
copy/apply actions against the Talos API.

## Shell-like debugging on a node

The closest equivalent to SSH is a privileged debug pod on a specific node.
It needs a namespace that allows privileged pods (the cluster's default Pod
Security enforcement rejects it in `default`):

```bash
kubectl --kubeconfig cluster/kubeconfig create namespace node-debug
kubectl --kubeconfig cluster/kubeconfig label namespace node-debug \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=privileged \
  pod-security.kubernetes.io/warn=privileged --overwrite

kubectl --kubeconfig cluster/kubeconfig -n node-debug debug \
  node/talos-test-workers-hjnfq-bxmmh -it --image=busybox:1.36 -- sh

# cleanup
kubectl --kubeconfig cluster/kubeconfig delete namespace node-debug
```

The pod runs in the node's host PID/network namespaces and mounts the node
root filesystem at `/host`. Talos is immutable, so the root filesystem is
read-only; use it for inspection, not changes. Node config changes belong in
`talosctl patch`/`apply-config` or machine config patches (e.g. CAPI
`TalosConfigTemplate` strategic patches).

## `/dev/kvm` (nested virtualization)

Every Talos node exposes `/dev/kvm` (KVM is built into the Talos kernel and the
Proxmox hosts have nested virtualization enabled). Pods can mount it with a
privileged `hostPath` volume; see [`kvm.md`](kvm.md) for pod/GitLab Runner
examples and caveats.

```bash
talosctl -n 172.16.173.42 ls -l /dev/kvm
```

## Console / out-of-band

If the node or Talos API is unreachable, open the VM console in Proxmox
(noVNC in the UI, or `qm terminal <vmid>` on the Proxmox node). The Talos
dashboard is also available on the serial console; `talosctl -n <node-ip>
dashboard` gives the same view over the API.
