#!/usr/bin/env python3
"""Render the CAPMOX cluster manifest from the environment and lab CA roots."""
import os
from pathlib import Path

BOOTSTRAP_DIR = Path(__file__).resolve().parent.parent
ROOT_DIR = BOOTSTRAP_DIR.parent
TEMPLATE = BOOTSTRAP_DIR / "manifests" / "cluster.yaml.tmpl"
OUT = Path(os.environ["RENDERED_MANIFEST"])
STEPCA_ROOTS = Path(os.environ["STEPCA_ROOTS_FILE"])

env = os.environ


def e(key: str, default: str = "") -> str:
    return env.get(key, default)


def patch_block(patches: list[str]) -> str:
    lines: list[str] = []
    for patch in patches:
        lines.append("        - |")
        for line in patch.rstrip("\n").splitlines():
            lines.append(("          " + line) if line else "")
    return "\n".join(lines)


allowed_nodes = [n for n in e("CAPMOX_ALLOWED_NODES").replace(",", " ").split() if n]
if not allowed_nodes:
    raise SystemExit("CAPMOX_ALLOWED_NODES is empty")
allowed_nodes_yaml = "\n".join("    - " + node for node in allowed_nodes)

try:
    memory_adjustment = int(e("CAPMOX_MEMORY_ADJUSTMENT", "0"))
except ValueError as exc:
    raise SystemExit(f"invalid CAPMOX_MEMORY_ADJUSTMENT: {exc}") from exc
if memory_adjustment < 0:
    raise SystemExit(f"CAPMOX_MEMORY_ADJUSTMENT must be >= 0, got {memory_adjustment}")

try:
    vmid_start = int(e("CAPMOX_VMID_START", "30000"))
    vmid_end = int(e("CAPMOX_VMID_END", "30099"))
except ValueError as exc:
    raise SystemExit(f"invalid VMID setting: {exc}") from exc
if vmid_start < 100 or vmid_end < vmid_start:
    raise SystemExit(f"invalid CAPMOX VMID range: {vmid_start}-{vmid_end}")
template_vmids = [p.split("=", 1)[1] for p in e("TALOS_TEMPLATE_VMIDS", "pve1=9001 pve2=9002 pve3=9003").split() if "=" in p]
for raw in template_vmids:
    try:
        template_vmid = int(raw)
    except ValueError as exc:
        raise SystemExit(f"invalid template VMID {raw!r}: {exc}") from exc
    if vmid_start <= template_vmid <= vmid_end:
        raise SystemExit(
            f"template VMID {template_vmid} must be outside CAPMOX VMID range {vmid_start}-{vmid_end}"
        )

template_tags = [t.strip().lower() for t in e("CAPMOX_TEMPLATE_TAGS", "capi,talos,template,qemu").split(",") if t.strip()]
if not template_tags:
    raise SystemExit("CAPMOX_TEMPLATE_TAGS is empty")
template_match_tags = "\n".join("          - " + tag for tag in template_tags)

ca_pem = STEPCA_ROOTS.read_text().strip()
if not ca_pem:
    raise SystemExit(f"empty CA roots file: {STEPCA_ROOTS}")

install_patch = f"""apiVersion: v1alpha1
kind: UnattendedInstallConfig
installer:
  image: factory.talos.dev/metal-installer/{e('CAPMOX_TALOS_SCHEMATIC')}:{e('CAPMOX_TALOS_VERSION')}
provisioning:
  diskSelector:
    match: disk.dev_path == "/dev/sda"
  wipe: false"""

trusted_roots_patch = "apiVersion: v1alpha1\nkind: TrustedRootsConfig\nname: step-ca\ncertificates: |\n" + "\n".join(
    "  " + line for line in ca_pem.splitlines()
)

kubelet_patch = """apiVersion: v1alpha1
kind: KubeletConfig
extraArgs:
  cloud-provider: external"""

network_policies = e('TALOS_NETWORK_POLICIES', 'true').lower() in ('1', 'true', 'yes', 'y', 'on')
flannel_patch = f"""apiVersion: v1alpha1
kind: KubeFlannelCNIConfig
extraArgs:
  - --iface={e('CAPMOX_FLANNEL_INTERFACE', 'eth2')}{chr(10) + 'kubeNetworkPoliciesEnabled: true' if network_policies else ''}"""

talos_api_access_patch = """machine:
  features:
    kubernetesTalosAPIAccess:
      enabled: true
      allowedRoles:
        - os:reader
        - os:admin
      allowedKubernetesNamespaces:
        - kube-system
        - system-upgrade"""

capmox_image = e('CAPMOX_IMAGE')
registry_host = capmox_image.split('/', 1)[0] if '/' in capmox_image else ''
local_registry = registry_host if registry_host and (
    registry_host.startswith(('172.16.', '10.', '127.', 'localhost')) or
    (':' in registry_host and registry_host.split(':', 1)[0].count('.') == 3 and
     registry_host.split(':', 1)[0].split('.')[0] in ('172', '10', '192'))
) else ''
registry_patch = ''
if local_registry:
    registry_patch = f"""machine:
  registries:
    config:
      {local_registry}:
        tls:
          insecureSkipVerify: true"""

control_plane_patch = f"""machine:
  network:
    interfaces:
      - interface: {e('CAPMOX_VIP_INTERFACE')}
        dhcp: false
        vip:
          ip: {e('CAPMOX_VIP')}
cluster:
  externalCloudProvider:
    enabled: true
    manifests:
      - {e('TALOS_CCM_MANIFEST_URL')}"""

control_patches = [
    install_patch,
    talos_api_access_patch,
    control_plane_patch,
    flannel_patch,
    kubelet_patch,
    trusted_roots_patch,
]
worker_patches = [
    install_patch,
    kubelet_patch,
    trusted_roots_patch,
    flannel_patch,
]
if registry_patch:
    control_patches.append(registry_patch)
    worker_patches.append(registry_patch)

replacements = {
    "@@CAPMOX_NAT_POOL_NAME@@": e("CAPMOX_NAT_POOL_NAME"),
    "@@CAPMOX_FABRIC_POOL_NAME@@": e("CAPMOX_FABRIC_POOL_NAME"),
    "@@CAPMOX_OFFICE_POOL_NAME@@": e("CAPMOX_OFFICE_POOL_NAME"),
    "@@CAPMOX_PUBLIC_POOL_NAME@@": e("CAPMOX_PUBLIC_POOL_NAME"),
    "@@NAT_IP_RANGES@@": e("CAPMOX_NAT_IP_RANGES"),
    "@@NAT_PREFIX@@": e("CAPMOX_NAT_PREFIX"),
    "@@NAT_GATEWAY@@": e("CAPMOX_NAT_GATEWAY"),
    "@@NAT_METRIC@@": e("CAPMOX_NAT_METRIC"),
    "@@NAT_DNS@@": e("CAPMOX_NAT_DNS"),
    "@@LAB_IP_RANGES@@": e("CAPMOX_LAB_IP_RANGES"),
    "@@LAB_PREFIX@@": e("CAPMOX_LAB_PREFIX"),
    "@@LAB_GATEWAY@@": e("CAPMOX_LAB_GATEWAY"),
    "@@LAB_METRIC@@": e("CAPMOX_LAB_METRIC"),
    "@@FABRIC_IP_RANGES@@": e("CAPMOX_FABRIC_IP_RANGES"),
    "@@FABRIC_PREFIX@@": e("CAPMOX_FABRIC_PREFIX"),
    "@@OFFICE_IP_RANGES@@": e("CAPMOX_OFFICE_IP_RANGES"),
    "@@OFFICE_PREFIX@@": e("CAPMOX_OFFICE_PREFIX"),
    "@@PUBLIC_IP_RANGES@@": e("CAPMOX_PUBLIC_IP_RANGES"),
    "@@PUBLIC_PREFIX@@": e("CAPMOX_PUBLIC_PREFIX"),
    "@@CLUSTER_NAME@@": e("CAPMOX_CLUSTER_NAME"),
    "@@NAMESPACE@@": e("CAPMOX_NAMESPACE"),
    "@@VIP@@": e("CAPMOX_VIP"),
    "@@ALLOWED_NODES@@": allowed_nodes_yaml,
    "@@MEMORY_ADJUSTMENT@@": str(memory_adjustment),
    "@@KUBERNETES_VERSION@@": e("CAPMOX_KUBERNETES_VERSION"),
    "@@TALOS_VERSION@@": e("CAPMOX_TALOS_VERSION"),
    "@@CONTROL_COUNT@@": e("CAPMOX_CONTROL_COUNT"),
    "@@CONTROL_CORES@@": e("CAPMOX_CONTROL_CORES"),
    "@@CONTROL_MEMORY_MB@@": e("CAPMOX_CONTROL_MEMORY_MB"),
    "@@CONTROL_DISK_GB@@": e("CAPMOX_CONTROL_DISK_GB"),
    "@@WORKER_COUNT@@": e("CAPMOX_WORKER_COUNT"),
    "@@WORKER_CORES@@": e("CAPMOX_WORKER_CORES"),
    "@@WORKER_MEMORY_MB@@": e("CAPMOX_WORKER_MEMORY_MB"),
    "@@WORKER_DISK_GB@@": e("CAPMOX_WORKER_DISK_GB"),
    "@@TEMPLATE_MATCH_TAGS@@": template_match_tags,
    "@@MACHINE_STORAGE@@": e("CAPMOX_MACHINE_STORAGE", "local-zfs"),
    "@@VMID_START@@": str(vmid_start),
    "@@VMID_END@@": str(vmid_end),
    "@@CAPI_POOL@@": e("CAPMOX_CAPI_POOL", "capi"),
    "@@BRIDGE_NAT@@": e("CAPMOX_BRIDGE_NAT"),
    "@@BRIDGE_LAB@@": e("CAPMOX_BRIDGE_LAB"),
    "@@BRIDGE_FABRIC@@": e("CAPMOX_BRIDGE_FABRIC", "vmbr2"),
    "@@CONTROL_PLANE_STRATEGIC_PATCHES@@": patch_block(control_patches),
    "@@WORKER_STRATEGIC_PATCHES@@": patch_block(worker_patches),
}

text = TEMPLATE.read_text()
for key, value in sorted(replacements.items()):
    if key not in text:
        raise SystemExit(f"manifest template is missing placeholder {key}")
    text = text.replace(key, str(value))
if "@@" in text:
    raise SystemExit("unresolved placeholder remains in rendered manifest")

OUT.parent.mkdir(parents=True, exist_ok=True)
OUT.write_text(text)
os.chmod(OUT, 0o600)
print(OUT)
