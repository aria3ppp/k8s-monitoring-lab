#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091
source "$ROOT/versions.env"
export KUBECONFIG="${KUBECONFIG:-$ROOT/.kube/lab.yaml}"
CP1=k8s-cp1
GATEWAY="$(multipass exec "$CP1" -- ip route | awk '/default/{print $3}')"

helm repo add argo https://argoproj.github.io/argo-helm >/dev/null
helm repo update >/dev/null

kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
helm upgrade --install argocd argo/argo-cd -n argocd \
  --version "$ARGO_CD_CHART_VERSION" \
  -f "$ROOT/infra/argocd-values.yaml" \
  --wait --timeout 15m

kubectl -n argocd rollout status deploy/argocd-server --timeout=5m

if [[ -f "$ROOT/infra/gitea/.env" ]]; then
  # shellcheck disable=SC1091
  source "$ROOT/infra/gitea/.env"
fi

if [[ -n "${GITEA_TOKEN:-}" ]]; then
  kubectl -n argocd create secret generic gitea-repo \
    --from-literal=type=git \
    --from-literal=url="http://$GATEWAY:3000/lab/orders-deploy.git" \
    --from-literal=username=lab \
    --from-literal=password="$GITEA_TOKEN" \
    --dry-run=client -o yaml | kubectl apply -f -
  kubectl -n argocd label secret gitea-repo \
    argocd.argoproj.io/secret-type=repository --overwrite
fi

"$ROOT/infra/scripts/discover.sh" >/dev/null

# Keep a placeholder URL in the repo; fill the real Gitea address when applying.
render_app() {
  sed "s#http://GITEA_GATEWAY:3000#http://$GATEWAY:3000#g" "$1"
}

kubectl apply -f "$ROOT/orders-deploy/argocd/project.yaml"
render_app "$ROOT/orders-deploy/argocd/application-db.yaml" | kubectl apply -f -
render_app "$ROOT/orders-deploy/argocd/application-api.yaml" | kubectl apply -f -
render_app "$ROOT/orders-deploy/argocd/application-web.yaml" | kubectl apply -f -

PASSWORD="$(kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d)"

cat <<EOF

Argo CD admin password: $PASSWORD
Open the UI:
  kubectl -n argocd port-forward svc/argocd-server 8080:443
  https://localhost:8080  (admin / $PASSWORD)

Applications are created; they show Unknown until orders-deploy is pushed.
EOF
