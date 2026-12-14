#!/usr/bin/env bash
set -euo pipefail

CP1=k8s-cp1

# Enable addons one at a time so a failure is easy to isolate.
# MicroK8s 1.36 ingress is Traefik (not ingress-nginx); registry needs 20Gi+.
enable() {
  echo "== enabling $* =="
  multipass exec "$CP1" -- sudo microk8s enable "$@"
}

enable dns
enable hostpath-storage
enable ingress
enable registry --size 20Gi
enable metrics-server

echo "== waiting for addons =="
multipass exec "$CP1" -- sudo microk8s status --wait-ready --timeout 900

echo
multipass exec "$CP1" -- sudo microk8s kubectl get pods -A
echo
multipass exec "$CP1" -- sudo microk8s kubectl get storageclass
echo
multipass exec "$CP1" -- sudo microk8s kubectl get daemonset -n ingress
