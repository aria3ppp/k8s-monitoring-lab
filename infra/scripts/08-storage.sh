#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091
source "$ROOT/versions.env"
export KUBECONFIG="${KUBECONFIG:-$ROOT/.kube/lab.yaml}"

helm repo add longhorn https://charts.longhorn.io >/dev/null
helm repo update >/dev/null

kubectl create namespace longhorn-system --dry-run=client -o yaml | kubectl apply -f -
helm upgrade --install longhorn longhorn/longhorn \
  --version "$LONGHORN_CHART_VERSION" \
  -n longhorn-system \
  -f "$ROOT/orders-deploy/storage/longhorn-values.yaml" \
  --wait --timeout 20m

echo
kubectl get storageclass
echo
kubectl -n longhorn-system get pods
echo
kubectl -n longhorn-system get volumes.longhorn.io
