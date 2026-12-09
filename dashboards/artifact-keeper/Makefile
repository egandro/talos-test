# Artifact Keeper Grafana dashboard (metrics come from the chart's ServiceMonitor, see
# docs/artifact-keeper.md). No official dashboard exists (not upstream, not on grafana.com).
#
#   make install     dashboard ConfigMap, picked up by the Grafana sidecar
#   make uninstall
SHELL := bash
KUBECONFIG ?= $(abspath ../../cluster/kubeconfig)
export KUBECONFIG
NS ?= artifact-keeper
K := kubectl -n $(NS)

.PHONY: install uninstall
install:
	@test -f $(KUBECONFIG) || { echo "missing $(KUBECONFIG); run 'make cluster' in the parent first"; exit 1; }
	$(K) create configmap artifact-keeper-dashboard --from-file=artifact-keeper.json=dashboards/artifact-keeper.json \
	  --dry-run=client -o yaml | $(K) apply -f -
	$(K) label configmap artifact-keeper-dashboard grafana_dashboard=1 --overwrite
	@echo "Grafana dashboard: Artifact Keeper"

uninstall:
	-$(K) delete configmap artifact-keeper-dashboard --ignore-not-found
