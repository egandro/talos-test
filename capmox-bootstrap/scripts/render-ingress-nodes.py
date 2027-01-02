#!/usr/bin/env python3
"""Render the dedicated office/public ingress worker MachineDeployments."""
import os
from pathlib import Path

BOOTSTRAP_DIR = Path(__file__).resolve().parent.parent
TEMPLATE = BOOTSTRAP_DIR / "manifests" / "ingress-node.yaml.tmpl"
OUT = Path(os.environ["RENDERED_INGRESS_MANIFEST"])
env = os.environ


def e(key: str, default: str = "") -> str:
    value = env.get(key, default)
    if value == "":
        raise SystemExit(f"{key} is empty")
    return value


def pves(key: str) -> list[str]:
    nodes = [n for n in e(key).replace(",", " ").split() if n]
    if not nodes:
        raise SystemExit(f"{key} is empty")
    if len(set(nodes)) != len(nodes):
        raise SystemExit(f"{key} contains duplicate Proxmox nodes: {' '.join(nodes)}")
    return nodes


template_tags = [t.strip().lower() for t in e("CAPMOX_TEMPLATE_TAGS").split(",") if t.strip()]
if not template_tags:
    raise SystemExit("CAPMOX_TEMPLATE_TAGS is empty")
match_tags = "\n".join("          - " + tag for tag in template_tags)

common = {
    "@@CLUSTER_NAME@@": e("CAPMOX_CLUSTER_NAME"),
    "@@NAMESPACE@@": e("CAPMOX_NAMESPACE"),
    "@@KUBERNETES_VERSION@@": e("INGRESS_KUBERNETES_VERSION"),
    "@@TEMPLATE_MATCH_TAGS@@": match_tags,
    "@@VMID_START@@": e("CAPMOX_VMID_START"),
    "@@VMID_END@@": e("CAPMOX_VMID_END"),
    "@@INGRESS_CORES@@": e("CAPMOX_INGRESS_CORES"),
    "@@INGRESS_MEMORY_MB@@": e("CAPMOX_INGRESS_MEMORY_MB"),
    "@@INGRESS_DISK_GB@@": e("CAPMOX_INGRESS_DISK_GB"),
    "@@CAPI_POOL@@": e("CAPMOX_CAPI_POOL"),
    "@@MACHINE_STORAGE@@": e("CAPMOX_MACHINE_STORAGE", "local-zfs"),
    "@@BRIDGE_NAT@@": e("CAPMOX_BRIDGE_NAT"),
    "@@BRIDGE_LAB@@": e("CAPMOX_BRIDGE_LAB"),
    "@@BRIDGE_FABRIC@@": e("CAPMOX_BRIDGE_FABRIC"),
    "@@CAPMOX_NAT_POOL_NAME@@": e("CAPMOX_NAT_POOL_NAME"),
    "@@CAPMOX_FABRIC_POOL_NAME@@": e("CAPMOX_FABRIC_POOL_NAME"),
}

planes = [
    (
        "office",
        pves("CAPMOX_OFFICE_INGRESS_PVES"),
        {
            "@@EXTRA_NIC_NAME@@": "net3",
            "@@EXTRA_BRIDGE@@": e("CAPMOX_BRIDGE_OFFICE"),
            "@@EXTRA_POOL_NAME@@": e("CAPMOX_OFFICE_POOL_NAME"),
        },
    ),
    (
        "public",
        pves("CAPMOX_PUBLIC_INGRESS_PVES"),
        {
            "@@EXTRA_NIC_NAME@@": "net4",
            "@@EXTRA_BRIDGE@@": e("CAPMOX_BRIDGE_PUBLIC"),
            "@@EXTRA_POOL_NAME@@": e("CAPMOX_PUBLIC_POOL_NAME"),
        },
    ),
]

text = TEMPLATE.read_text()
documents: list[str] = []
for plane, hosts, extra in planes:
    for host in hosts:
        values = dict(common)
        values.update(extra)
        values["@@PLANE@@"] = plane
        values["@@PVE@@"] = host
        doc = text
        for key, value in sorted(values.items()):
            doc = doc.replace(key, value)
        if "@@" in doc:
            raise SystemExit(f"unresolved placeholder in {plane}/{host} ingress manifest")
        documents.append(doc.rstrip("\n"))

OUT.parent.mkdir(parents=True, exist_ok=True)
OUT.write_text("\n---\n".join(documents) + "\n")
os.chmod(OUT, 0o600)
print(OUT)
