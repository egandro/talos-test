.PHONY: iso iso-url vms destroy-vms info-vms talosctl

iso:
	./scripts/install-talos-iso.sh

iso-url:
	./scripts/install-talos-iso.sh --url-only

vms:
	./scripts/create-talos-vms.sh

destroy-vms:
	./scripts/destroy-talos-vms.sh

info-vms:
	./scripts/info-talos-vms.sh
