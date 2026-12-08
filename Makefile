.DEFAULT_GOAL := all

.PHONY: all stack iso iso-url vms destroy-vms destroy-cluster rebuild info-vms eject-isos cluster cert-manager ingress nginx nginx-demo monitoring proxmox-monitoring download-dashboard metrics-server postgresql valkey garage garage-token gitlab gitlab-monitoring gitlab-runner gitlab-runner-monitoring gitlab-registry-auth cluster-add-gitlab-registry gitlab-admin gitlab-admin-remove glab-login glab-logout glab-logout-manual talosctl nodegroup-create nodegroup-drop nodegroup-status nodegroup-taint nodegroup-prune gitlab-runner-fastlane gitlab-runner-airgap gitlab-runner-tags gitlab-runner-tags-remove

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
	$(MAKE) gitlab-runner-tags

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

eject-isos:
	./scripts/eject-talos-isos.sh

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

# Pending jobs per tag set + unsupported-tag alert + dashboard (see dashboards/gitlab-runner-tags/README.md)
gitlab-runner-tags:
	$(MAKE) -C dashboards/gitlab-runner-tags install

gitlab-runner-tags-remove:
	$(MAKE) -C dashboards/gitlab-runner-tags uninstall

gitlab-registry-auth:
	./scripts/install-gitlab-registry-auth.sh

# Dedicated GitLab admin user (labadmin) - password defaults to the root password.
# glab-login creates it automatically if missing. Not part of "all".
gitlab-admin:
	./scripts/install-gitlab-admin.sh

gitlab-admin-remove:
	./scripts/install-gitlab-admin.sh --uninstall

# glab (GitLab CLI): log in to the lab GitLab as labadmin (not root) / remove it again. Only the
# lab host's entry in glab's config is touched. Not part of "all".
glab-login:
	./scripts/install-glab-login.sh

glab-logout:
	./scripts/install-glab-login.sh --uninstall

glab-logout-manual:
	./scripts/install-glab-login.sh --manual

# NOT part of "all". Run by hand after "make all": creates the GitLab container
# registry, its read-only pull credentials, and configures the nodes to use it.
cluster-add-gitlab-registry:
	./scripts/cluster-add-gitlab-registry.sh

# --- Node groups: opt-in extra nodes (never part of "all") -------------------
# Groups are defined by TALOS_<GROUP>_* in env.sample / .env.
#   make nodegroup-create GROUP=fastlane [COUNT=3]
#   make nodegroup-drop   GROUP=fastlane [NODES="talos-fast2"] [FORCE=1] [YES=1]
#   make nodegroup-status|nodegroup-taint|nodegroup-prune GROUP=fastlane
# fastlane-* and airgap-* below are shortcuts for the two defined groups.

nodegroup-create:
	./scripts/nodegroup.sh $(GROUP) create $(COUNT)

nodegroup-drop:
	./scripts/nodegroup.sh $(GROUP) drop $(NODES) $(if $(FORCE),--force) $(if $(YES),--yes)

nodegroup-status:
	./scripts/nodegroup.sh $(GROUP) status

nodegroup-taint:
	./scripts/nodegroup.sh $(GROUP) taint

nodegroup-prune:
	./scripts/nodegroup.sh $(GROUP) prune

NODEGROUPS := fastlane airgap
define NODEGROUP_SHORTCUTS
.PHONY: $(1)-create $(1)-drop $(1)-status $(1)-taint $(1)-prune
$(1)-create $(1)-drop $(1)-status $(1)-taint $(1)-prune:
	@$$(MAKE) --no-print-directory nodegroup-$$(subst $(1)-,,$$@) GROUP=$(1)
endef
$(foreach g,$(NODEGROUPS),$(eval $(call NODEGROUP_SHORTCUTS,$(g))))

# Runners for the node groups (airgap also gets NetworkPolicies).
gitlab-runner-fastlane:
	./scripts/install-gitlab-runner.sh fastlane

# Airgap runner: jobs tagged "airgap" run in their own namespace, where a
# NetworkPolicy limits job pods to the lab's GitLab and registry.
gitlab-runner-airgap:
	./scripts/install-gitlab-runner.sh airgap
