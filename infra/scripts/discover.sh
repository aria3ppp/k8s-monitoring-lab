#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CP1=k8s-cp1
KUBECONFIG_FILE="${KUBECONFIG:-$ROOT/.kube/lab.yaml}"

CP1_IP="$(multipass info "$CP1" --format json | jq -r '.info["k8s-cp1"].ipv4[0]')"
GATEWAY="$(multipass exec "$CP1" -- ip route | awk '/default/{print $3}')"

echo "CP1_IP=$CP1_IP"
echo "GATEWAY=$GATEWAY"
echo "REGISTRY=$CP1_IP:32000"

if [[ -f "$KUBECONFIG_FILE" ]]; then
  sed -i -E "s#server: https://[^:]+:16443#server: https://$CP1_IP:16443#" "$KUBECONFIG_FILE"
fi

# Host MinIO is reached via the Multipass gateway. Keep a placeholder in the
# manifest so the repo stays portable; 09-cnpg.sh renders it.
if [[ -f "$KUBECONFIG_FILE" ]]; then
  KUBECONFIG="$KUBECONFIG_FILE" kubectl -n orders patch endpoints minio --type merge \
    -p "{\"subsets\":[{\"addresses\":[{\"ip\":\"$GATEWAY\"}],\"ports\":[{\"name\":\"s3\",\"port\":9002}]}]}" \
    >/dev/null 2>&1 || true
fi

cat <<EOF

Docker daemon must trust the registry:
  /etc/docker/daemon.json
  {"insecure-registries": ["$CP1_IP:32000"]}
then: sudo systemctl restart docker

Gitea values for the orders-api repo:
  REGISTRY        = $CP1_IP:32000
  DEPLOY_REPO     = http://$GATEWAY:3000/lab/orders-deploy.git
EOF
