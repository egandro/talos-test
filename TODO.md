Backups

Artifact Keeper as Repo/Artifactory (make artifact-keeper; cluster registry + CLI login still to do)

- Proxmox monitoring update: monitor CephFS storage and ZFS (`local-zfs`) storage — no more, no less. Enable Ceph mgr prometheus module, scrape `:9283` on pve1/2/3, and extend the Grafana "Proxmox via Prometheus" dashboard with CephFS (health, pools, OSD/PG, capacity) and `local-zfs` storage panels.
