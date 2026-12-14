#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091
source "$ROOT/versions.env"
export KUBECONFIG="${KUBECONFIG:-$ROOT/.kube/lab.yaml}"

helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null
helm repo update >/dev/null

kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
helm upgrade --install kube-prometheus-stack \
  prometheus-community/kube-prometheus-stack \
  --version "$KUBE_PROMETHEUS_STACK_CHART_VERSION" \
  -n monitoring \
  -f "$ROOT/observability/values.yaml" \
  --wait --timeout 20m

kubectl -n monitoring get pods

for DASHBOARD in "$ROOT"/observability/dashboards/*.json; do
  [[ -f "$DASHBOARD" ]] || continue
  DASHBOARD_NAME="$(basename "$DASHBOARD" .json)"
  kubectl -n monitoring create configmap "${DASHBOARD_NAME}-dashboard" \
    --from-file="${DASHBOARD_NAME}.json=$DASHBOARD" \
    --dry-run=client -o yaml > "/tmp/${DASHBOARD_NAME}-dashboard.yaml"
  kubectl label --local -f "/tmp/${DASHBOARD_NAME}-dashboard.yaml" \
    grafana_dashboard=1 -o yaml | kubectl apply -f -
done

echo
echo "Grafana: http://grafana.lab.test (admin / labadmin)"
echo "Add to /etc/hosts: <k8s-cp1-ip> grafana.lab.test api.lab.test app.lab.test"
