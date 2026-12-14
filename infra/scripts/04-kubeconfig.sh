#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CP1=k8s-cp1
OUT="$ROOT/.kube/lab.yaml"

IP="$(multipass info "$CP1" --format json | jq -r '.info["k8s-cp1"].ipv4[0]')"
if [[ -z "$IP" || "$IP" == "null" ]]; then
  echo "could not determine the IP of $CP1" >&2
  exit 1
fi

mkdir -p "$ROOT/.kube"
multipass exec "$CP1" -- sudo microk8s config > "$OUT"

# MicroK8s may report 127.0.0.1; point the kubeconfig at the VM instead.
sed -i -E "s#server: https://(127\.0\.0\.1|\[::1\]):16443#server: https://$IP:16443#" "$OUT"
chmod 600 "$OUT"

echo "wrote $OUT (server https://$IP:16443)"
echo
KUBECONFIG="$OUT" kubectl get nodes -o wide
