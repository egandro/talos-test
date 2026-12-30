# `/dev/kvm` on Talos nodes (nested virtualization)

All Talos nodes in this lab expose `/dev/kvm`, so pods can run hardware-accelerated
nested VMs (QEMU/KVM, libvirt, GitLab Runner jobs, ...).

Verified on every node:

- Talos kernel has KVM built in: `CONFIG_KVM=y`, `CONFIG_KVM_INTEL=y`,
  `CONFIG_KVM_AMD=y`
- `/dev/kvm` exists with mode `crw-rw-rw-`
- Proxmox hosts have nested virtualization enabled (`nested=Y`)
- CAPMOX VM templates use `cpu: host`, which passes the host `vmx`/`svm` flag
  into the Talos VM

Check a node:

```bash
export TALOSCONFIG="$PWD/cluster/talosconfig"
talosctl -n 172.16.173.40 ls -l /dev/kvm
```

## Mounting `/dev/kvm` into a pod

Kubernetes does not pass host devices into containers by default. A pod needs a
`hostPath` volume for `/dev/kvm` and `privileged: true` (unless a device plugin
for KVM is installed and the node uses the device cgroup accordingly):

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: kvm-test
  namespace: kvm-test
spec:
  containers:
    - name: qemu
      image: ...
      securityContext:
        privileged: true
      volumeMounts:
        - name: kvm
          mountPath: /dev/kvm
  volumes:
    - name: kvm
      hostPath:
        path: /dev/kvm
        type: CharDevice
```

The namespace must allow privileged pods (the cluster's default Pod Security
enforcement blocks privileged pods in unlabelled namespaces):

```bash
kubectl --kubeconfig cluster/kubeconfig create namespace kvm-test
kubectl --kubeconfig cluster/kubeconfig label namespace kvm-test \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=privileged \
  pod-security.kubernetes.io/warn=privileged --overwrite
```

Quick check inside the pod:

```bash
test -c /dev/kvm && echo "/dev/kvm available"
```

## GitLab Runner

The runner manager does not need `/dev/kvm`; the **job pods** it spawns do.
Configure the Kubernetes executor in the runner's `config.toml`:

```toml
[[runners]]
  # ...
  [runners.kubernetes]
    privileged = true
    # ...
  [[runners.kubernetes.volumes.host_path]]
    name = "kvm"
    host_path = "/dev/kvm"
    mount_path = "/dev/kvm"
```

When installing the runner with the Helm chart, the same settings must end up in
the runner configuration (`privileged = true` and the `host_path` volume). The
runner namespace also needs the `pod-security.kubernetes.io/enforce=privileged`
label above so job pods are admitted.

Then a job tagged for that runner can use QEMU with `-enable-kvm`:

```bash
qemu-system-x86_64 -enable-kvm ...
```

Verify KVM inside the job image, for example:

```bash
test -c /dev/kvm && echo KVM available
```

## Caveats

- There is one `/dev/kvm` per node, shared by all privileged pods on that node.
- Privileged pods can access host devices and should be restricted to trusted
  namespaces/runners (pin jobs with tags/node selectors if needed).
- The nested VM consumes the Talos node's CPU and memory; size runner job pods
  and Proxmox VMs accordingly.
