.PHONY: iso iso-url vms destroy-vms destroy-cluster rebuild info-vms cluster cert-manager nginx monitoring metrics-server postgresql valkey garage garage-token gitlab talosctl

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

nginx:
	./scripts/install-nginx.sh

monitoring:
	./scripts/install-monitoring.sh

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
