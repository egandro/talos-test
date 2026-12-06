# Talos ISO downloader

Downloads a Talos bare-metal amd64 ISO from the
[Image Factory](https://factory.talos.dev) into the `shared` Proxmox storage
using PVE's own `download-url` API.

## Setup

Copy `env.sample` to `.env` and adjust it.

## Usage

```bash
./scripts/install-talos-iso.sh --help
make iso
```

PVE places the ISO in the storage's normal ISO directory. The script prints the
volume ID and path when done.

## VMs

```bash
make vms
make destroy-vms
make info-vms
```

Attach the ISO with:

```bash
qm set <vmid> --ide2 shared:iso/<filename>,media=cdrom
```
