.DEFAULT_GOAL := all

.PHONY: all stack iso iso-url vms destroy-vms destroy-cluster rebuild info-vms cluster cert-manager ingress nginx nginx-demo monitoring proxmox-monitoring download-dashboard metrics-server postgresql valkey garage garage-token gitlab gitlab-monitoring gitlab-runner gitlab-runner-monitoring gitlab-registry-auth talosctl

# Full lab stack, in dependency order.
# MetalLB is installed by the cluster target.
all:
	$(MAKE) cluster
	$(MAKE) cert-manager
	$(MAKE) ingress
	$(MAKE) monitoring
	$(MAKE) proxmox-monitoring
	$(MAKE) metrics-server
	$(MAKE) postgresql
	$(MAKE) valkey
	$(MAKE) garage
	$(MAKE) gitlab
	$(MAKE) gitlab-monitoring
	$(MAKE) gitlab-runner
	$(MAKE) gitlab-runner-monitoring
	$(MAKE) gitlab-registry-auth

stack: all

iso:
	./scripts/install-talos-iso.sh

iso-url:
	./scripts/install-talos-iso.sh --url-only

vms:
	./scripts/create-talos-vms.sh

destroy-vms:
	./scripts/destroy-talos-vms.sh

destroy-cluster:
	./scripts/destroy-talos-vms.sh
	rm -rf cluster

rebuild:
	$(MAKE) destroy-cluster
	$(MAKE) cluster

info-vms:
	./scripts/info-talos-vms.sh

cluster:
	./scripts/create-talos-cluster.sh

cert-manager:
	./scripts/install-cert-manager.sh

ingress:
	./scripts/install-ingress.sh

nginx-demo:
	./scripts/install-nginx-demo.sh

nginx: ingress nginx-demo

monitoring:
	./scripts/install-monitoring.sh

proxmox-monitoring:
	./scripts/install-proxmox-monitoring.sh

# Download a dashboard JSON: make download-dashboard ID=10347 OUT=/tmp/proxmox-monitoring.json
download-dashboard:
	./scripts/download-grafana-dashboard.sh "$(ID)" "$(OUT)" \
		$(if $(REVISION),--revision "$(REVISION)") \
		$(if $(DATASOURCE_UID),--datasource-uid "$(DATASOURCE_UID)")

metrics-server:
	./scripts/install-metrics-server.sh

postgresql:
	./scripts/install-postgresql.sh

valkey:
	./scripts/install-valkey.sh

garage:
	./scripts/install-garage.sh

garage-token:
	kubectl -n gitlab-deps get secret garage-admin-token \
	  -o jsonpath='{.data.admin-token}' | base64 -d; echo

gitlab:
	./scripts/install-gitlab.sh

gitlab-monitoring:
	./scripts/install-gitlab-monitoring.sh

gitlab-runner:
	./scripts/install-gitlab-runner.sh

gitlab-runner-monitoring:
	./scripts/install-gitlab-runner-monitoring.sh

gitlab-registry-auth:
	./scripts/install-gitlab-registry-auth.sh
