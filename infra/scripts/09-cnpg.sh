#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091
source "$ROOT/versions.env"
export KUBECONFIG="${KUBECONFIG:-$ROOT/.kube/lab.yaml}"

helm repo add cnpg https://cloudnative-pg.github.io/charts >/dev/null
helm repo update >/dev/null

kubectl create namespace cnpg-system --dry-run=client -o yaml | kubectl apply -f -
helm upgrade --install cnpg cnpg/cloudnative-pg \
  --version "$CNPG_CHART_VERSION" \
  -n cnpg-system \
  --wait --timeout 10m

"$ROOT/infra/scripts/discover.sh" >/dev/null

GATEWAY="$(multipass exec k8s-cp1 -- ip route | awk '/default/{print $3}')"

kubectl apply -f "$ROOT/orders-deploy/cnpg/namespace.yaml"
kubectl apply -f "$ROOT/orders-deploy/cnpg/minio-secret.yaml"
sed "s#- ip: [0-9.]*#- ip: $GATEWAY#" "$ROOT/orders-deploy/cnpg/minio-endpoint.yaml" | kubectl apply -f -
kubectl apply -f "$ROOT/orders-deploy/cnpg/cluster.yaml"
kubectl apply -f "$ROOT/orders-deploy/cnpg/scheduled-backup.yaml"

echo "== waiting for the CNPG cluster =="
for _ in $(seq 1 120); do
  phase="$(kubectl -n orders get cluster orders-db -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  if [[ "$phase" == "Cluster in healthy state" ]]; then
    break
  fi
  sleep 10
done

kubectl -n orders get cluster,pods,pvc -o wide
