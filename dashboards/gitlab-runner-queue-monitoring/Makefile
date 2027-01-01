# GitLab CI Runner Tags: pending CI jobs per tag set, registered runner tags,
# unsupported-tag alert and Grafana dashboard. Self-contained.
#
#   make install     token + exporter + alerts + dashboard
#   make uninstall   remove all of it (also deletes the GitLab token)
#   make status | logs | metrics
SHELL := bash
KUBECONFIG ?= $(abspath ../../cluster/kubeconfig)
export KUBECONFIG
NS ?= gitlab
EXPORTER_IMAGE ?= python:3.13-alpine
export EXPORTER_IMAGE
LAB_DOMAIN ?= lab.home.arpa
# Base URL the dashboard links to (job links open in the browser)
GITLAB_EXTERNAL_URL ?= https://gitlab.$(LAB_DOMAIN)
export GITLAB_EXTERNAL_URL
K := kubectl -n $(NS)

.PHONY: install uninstall status logs metrics
install:
	@test -f $(KUBECONFIG) || { echo "missing $(KUBECONFIG); run 'make cluster' in the parent first"; exit 1; }
	./scripts/token.sh create
	$(K) create configmap gitlab-runner-tags-exporter --from-file=exporter.py=exporter/exporter.py \
	  --dry-run=client -o yaml | $(K) apply -f -
	envsubst '$$EXPORTER_IMAGE $$GITLAB_EXTERNAL_URL' < k8s/exporter.yaml | $(K) apply -f -
	$(K) apply -f k8s/alerts.yaml
	$(K) create configmap gitlab-runner-tags-dashboard --from-file=gitlab-runner-queue-monitoring.json=dashboards/gitlab-runner-queue-monitoring.json \
	  --dry-run=client -o yaml | $(K) apply -f -
	$(K) label configmap gitlab-runner-tags-dashboard grafana_dashboard=1 --overwrite
	$(K) rollout restart deployment/gitlab-runner-tags-exporter
	$(K) rollout status deployment/gitlab-runner-tags-exporter --timeout=120s
	@echo "Grafana dashboard: GitLab CI Runner Tags"

uninstall:
	-$(K) delete configmap gitlab-runner-tags-dashboard --ignore-not-found
	-$(K) delete -f k8s/alerts.yaml --ignore-not-found
	-envsubst '$$EXPORTER_IMAGE $$GITLAB_EXTERNAL_URL' < k8s/exporter.yaml | $(K) delete --ignore-not-found -f -
	-$(K) delete configmap gitlab-runner-tags-exporter --ignore-not-found
	-./scripts/token.sh remove

status:
	$(K) get deploy,pod,svc,servicemonitor,prometheusrule,cm -l 'app.kubernetes.io/name=gitlab-runner-tags-exporter' 2>&1 || true
	$(K) get prometheusrule/gitlab-runner-tags cm/gitlab-runner-tags-dashboard

logs:
	$(K) logs deployment/gitlab-runner-tags-exporter --tail=50

metrics:
	$(K) port-forward svc/gitlab-runner-tags-exporter 9876:9876 & p=$$!; sleep 2; curl -s localhost:9876/metrics; kill $$p
