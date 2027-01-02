.DEFAULT_GOAL := all

.PHONY: bootstrap bootstrap-status bootstrap-delete talos-cluster-status talos-ingress-nodes talos-pivot download download-url create-templates stop destroy destroy-templates templates-status token pve-token cephfs-token lab-hosts gitlab-runner-airgap all cluster cert-manager ingress nginx-demo monitoring monitoring-notifications proxmox-monitoring garage-cluster-monitoring garage-cluster-monitoring-remove download-dashboard metrics-server postgresql cloudnative-pg cloudnative-pg-remove cloudnative-pg-credentials valkey valkey-operator valkey-operator-remove valkey-op-credentials garage garage-token gitlab gitlab-monitoring gitlab-runner gitlab-runner-monitoring gitlab-registry-auth cluster-use-gitlab-registry gitlab-admin gitlab-admin-remove glab-login glab-logout glab-logout-manual artifact-keeper artifact-keeper-remove ak-login ak-logout ak-logout-manual cluster-use-ak-registry cluster-use-ak-registry-remove labadmin labadmin-remove gitlab-runner-queue-monitoring gitlab-runner-queue-monitoring-remove artifact-keeper-dashboard artifact-keeper-dashboard-remove metallb metallb-remove cephfs-csi cephfs-csi-remove proxmox-csi proxmox-csi-remove proxmox-csi-test proxmox-csi-test-remove pve2-local-test pve2-local-test-remove tuppr tuppr-remove tuppr-status tuppr-k8s tuppr-talos set-capi-k8s-version

# Full lab stack, in dependency order.
all:
	$(MAKE) cluster
	$(MAKE) cephfs-token
	$(MAKE) cephfs-csi
	$(MAKE) proxmox-csi
	$(MAKE) metallb
	$(MAKE) cert-manager
	$(MAKE) ingress
	$(MAKE) monitoring
	$(MAKE) proxmox-monitoring
	$(MAKE) metrics-server
	$(MAKE) postgresql
	$(MAKE) valkey
	$(MAKE) garage
	$(MAKE) gitlab
	$(MAKE) gitlab-admin
	$(MAKE) gitlab-monitoring
	$(MAKE) gitlab-runner
	$(MAKE) gitlab-runner-monitoring
	$(MAKE) gitlab-runner-queue-monitoring
	$(MAKE)
	$(MAKE) gitlab-runner-airgap

# CAPMOX bootstrap cluster (temporary kind cluster + clusterctl pivot).
bootstrap:
	./capmox-bootstrap/scripts/bootstrap.sh

bootstrap-status:
	./capmox-bootstrap/scripts/status.sh

bootstrap-delete:
	./capmox-bootstrap/scripts/kind.sh delete

talos-cluster-status:
	./capmox-bootstrap/scripts/talos-cluster-status.sh

talos-pivot:
	./capmox-bootstrap/scripts/talos-pivot.sh

download:
	./scripts/download.sh

download-url:
	./scripts/download.sh --url-only

create-templates:
	./scripts/create-templates.sh $(if $(TALOS_VERSION),--version "$(TALOS_VERSION)") $(if $(FORCE),--force)

stop:
	./scripts/stop.sh

destroy:
	./scripts/destroy.sh

destroy-templates:
	./scripts/destroy-templates.sh

templates-status:
	./scripts/templates-status.sh

token: pve-token

pve-token:
	./scripts/token.sh

cephfs-token:
	./scripts/cephfs-token.sh $(if $(ROTATE),--rotate) $(if $(DELETE),--delete)

talos-cluster:
	./scripts/talos-cluster.sh

talos-ingress-nodes:
	./scripts/talos-ingress-nodes.sh

cephfs-csi:
	./scripts/install-cephfs-csi.sh

cephfs-csi-remove:
	./scripts/install-cephfs-csi.sh --uninstall

metallb:
	./scripts/install-metallb.sh

metallb-remove:
	./scripts/install-metallb.sh --uninstall

proxmox-csi:
	./scripts/install-proxmox-csi.sh

proxmox-csi-remove:
	./scripts/install-proxmox-csi.sh --uninstall

proxmox-csi-test:
	./scripts/install-proxmox-csi-test.sh

proxmox-csi-test-remove:
	./scripts/install-proxmox-csi-test.sh --uninstall

pve2-local-test:
	./scripts/install-pve2-local-test.sh

pve2-local-test-remove:
	./scripts/install-pve2-local-test.sh --uninstall

tuppr:
	./scripts/install-tuppr.sh

tuppr-remove:
	./scripts/install-tuppr.sh --uninstall

tuppr-status:
	./scripts/tuppr-status.sh

tuppr-k8s:
	./scripts/update-cluster.sh --k8s

set-capi-k8s-version:
	./scripts/update-cluster.sh --capi-k8s-version "$(CAPI_KUBERNETES_VERSION)"

pve-talos-drain:
	./scripts/pve-talos-drain.sh "$(NODE)"

pve-talos-undrain:
	./scripts/pve-talos-undrain.sh "$(NODE)"

pve-talos-status:
	./scripts/pve-talos-status.sh "$(NODE)"

tuppr-talos:
	./scripts/update-cluster.sh --talos

cert-manager:
	./scripts/install-cert-manager.sh

ingress:
	./scripts/install-ingress.sh

nginx-demo:
	./scripts/install-nginx-demo.sh

monitoring:
	./scripts/install-monitoring.sh

proxmox-monitoring:
	./scripts/install-proxmox-monitoring.sh

garage-cluster-monitoring:
	./scripts/install-garage-monitoring.sh

garage-cluster-monitoring-remove:
	./scripts/install-garage-monitoring.sh --uninstall

# Send Alertmanager and Grafana alerts to the lab's ntfy server (rerun after `make monitoring`).
monitoring-notifications:
	./scripts/install-monitoring-notifications.sh

# Download a dashboard JSON: make download-dashboard ID=10347 OUT=/tmp/proxmox-monitoring.json
download-dashboard:
	./scripts/download-grafana-dashboard.sh "$(ID)" "$(OUT)" \
		$(if $(REVISION),--revision "$(REVISION)") \
		$(if $(DATASOURCE_UID),--datasource-uid "$(DATASOURCE_UID)")

metrics-server:
	./scripts/install-metrics-server.sh

postgresql:
	./scripts/install-postgresql.sh

cloudnative-pg:
	./scripts/install-cloudnative-pg.sh

cloudnative-pg-remove:
	./scripts/install-cloudnative-pg.sh --uninstall

cloudnative-pg-credentials:
	@set -a; [ ! -f .env ] || . ./.env; set +a; \
	ns="$${CNPG_NAMESPACE:-cnpg}"; \
	secret="$${ns}/cnpg-superuser"; \
	user=$$(kubectl -n "$$ns" get secret cnpg-superuser -o jsonpath='{.data.username}' | base64 -d); \
	pass=$$(kubectl -n "$$ns" get secret cnpg-superuser -o jsonpath='{.data.password}' | base64 -d); \
	printf 'Secret: %s\nUser: %s\nPassword: %s\n' "$$secret" "$$user" "$$pass"

valkey:
	./scripts/install-valkey.sh

valkey-operator:
	./scripts/install-valkey-operator.sh

valkey-operator-remove:
	./scripts/install-valkey-operator.sh --uninstall

valkey-op-credentials:
	@set -a; [ ! -f .env ] || . ./.env; set +a; \
	ns="$${VALKEY_OPERATOR_NAMESPACE:-valkey-operator-system}"; \
	secret="$${ns}/valkey-op-auth"; \
	user=default; \
	pass=$$(kubectl -n "$$ns" get secret valkey-op-auth -o jsonpath='{.data.password}' | base64 -d); \
	printf 'Secret: %s\nUser: %s\nPassword: %s\nHost: %s:6379\n' "$$secret" "$$user" "$$pass" "$${VALKEY_OP_HOSTNAME:-valkey-ha.lab.home.arpa}"

garage:
	./scripts/install-garage.sh

garage-token:
	@set -a; [ ! -f .env ] || . ./.env; set +a; \
	kubectl -n "$${GARAGE_NAMESPACE:-garage}" get secret garage-admin-token \
	  -o jsonpath='{.data.admin-token}' | base64 -d; echo

gitlab:
	./scripts/install-gitlab.sh

gitlab-monitoring:
	./scripts/install-gitlab-monitoring.sh

gitlab-runner:
	./scripts/install-gitlab-runner.sh

gitlab-runner-monitoring:
	./scripts/install-gitlab-runner-monitoring.sh

# Custom dashboard + exporter + alert for pending CI jobs per runner tag (dashboards/gitlab-runner-queue-monitoring).
gitlab-runner-queue-monitoring:
	$(MAKE) -C dashboards/gitlab-runner-queue-monitoring install

gitlab-runner-queue-monitoring-remove:
	$(MAKE) -C dashboards/gitlab-runner-queue-monitoring uninstall

gitlab-registry-auth:
	./scripts/install-gitlab-registry-auth.sh

# Dedicated GitLab admin user (labadmin) - password defaults to the root password.
# Part of "all" (right after gitlab); glab-login also creates it if missing.
gitlab-admin:
	./scripts/install-gitlab-admin.sh

gitlab-admin-remove:
	./scripts/install-gitlab-admin.sh --uninstall

# Short names for the same thing.
labadmin: gitlab-admin

labadmin-remove: gitlab-admin-remove

# glab (GitLab CLI): log in to the lab GitLab as labadmin (not root) / remove it again. Only the
# lab host's entry in glab's config is touched. Not part of "all".
glab-login:
	./scripts/install-glab-login.sh

glab-logout:
	./scripts/install-glab-login.sh --uninstall

glab-logout-manual:
	./scripts/install-glab-login.sh --manual

# Artifact Keeper (artifact-keeper Helm chart, database in the lab PostgreSQL).
# NOT part of "all". See docs/artifact-keeper.md.
artifact-keeper:
	./scripts/install-artifact-keeper.sh

# Grafana dashboard for Artifact Keeper (dashboards/artifact-keeper).
artifact-keeper-dashboard:
	$(MAKE) -C dashboards/artifact-keeper install

artifact-keeper-dashboard-remove:
	$(MAKE) -C dashboards/artifact-keeper uninstall

artifact-keeper-remove:
	./scripts/install-artifact-keeper.sh --uninstall

# ak (Artifact Keeper CLI): log in to the lab Artifact Keeper as admin / remove it again. Only the
# lab instance of ak's config is touched. Not part of "all".
ak-login:
	./scripts/install-ak-login.sh

ak-logout:
	./scripts/install-ak-login.sh --uninstall

ak-logout-manual:
	./scripts/install-ak-login.sh --manual

# NOT part of "all". Run by hand after "make artifact-keeper": makes the cluster pull images from the
# Artifact Keeper registry (OCI repository, read-only service account, pull secrets, Talos node config).
cluster-use-ak-registry:
	./scripts/cluster-use-ak-registry.sh

cluster-use-ak-registry-remove:
	./scripts/cluster-use-ak-registry.sh --uninstall

# NOT part of "all". Run by hand after "make all": creates the GitLab container
# registry, its read-only pull credentials, and configures the nodes to use it.
cluster-use-gitlab-registry:
	./scripts/cluster-use-gitlab-registry.sh

# Airgap runner: jobs tagged "airgap" run in their own namespace on the existing
# workers, with NetworkPolicies limiting job pods to the lab's GitLab and registry.
gitlab-runner-airgap:
	./scripts/install-gitlab-runner.sh airgap

lab-hosts:
	./scripts/lab-hosts.sh
