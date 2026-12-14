#!/usr/bin/env bash
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
KUBECONFIG_FILE="${KUBECONFIG:-$ROOT/.kube/lab.yaml}"
export KUBECONFIG="$KUBECONFIG_FILE"

PASS=0
FAIL=0

ok()   { printf 'PASS  %s\n' "$1"; PASS=$((PASS + 1)); }
bad()  { printf 'FAIL  %s\n' "$1"; FAIL=$((FAIL + 1)); }
info() { printf 'INFO  %s\n' "$1"; }

for cmd in kubectl jq multipass curl; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "missing required command: $cmd" >&2
    exit 1
  fi
done

echo "== VMs =="
running="$(multipass list --format json 2>/dev/null | jq '[.list[] | select(.state == "Running")] | length')"
if [[ "${running:-0}" -ge 3 ]]; then
  ok "three Multipass VMs Running"
else
  bad "Multipass VMs Running: ${running:-0}/3"
fi

CP1_IP="$(multipass info k8s-cp1 --format json 2>/dev/null | jq -r '.info["k8s-cp1"].ipv4[0]')"
if [[ -n "$CP1_IP" && "$CP1_IP" != "null" ]]; then
  ok "k8s-cp1 IP $CP1_IP"
else
  bad "cannot determine k8s-cp1 IP"
fi

echo "== Kubernetes =="
if [[ -f "$KUBECONFIG_FILE" ]]; then
  ok "kubeconfig present"
else
  bad "missing $KUBECONFIG_FILE"
fi

ready="$(kubectl get nodes --no-headers 2>/dev/null | awk '$2 == "Ready" { n++ } END { print n + 0 }')"
if [[ "$ready" -eq 3 ]]; then
  ok "3/3 nodes Ready"
else
  bad "nodes Ready: $ready/3"
fi

if multipass exec k8s-cp1 -- sudo microk8s status 2>/dev/null | grep -q 'high-availability: yes'; then
  ok "dqlite high availability"
else
  bad "dqlite high availability not reported"
fi

for sc in microk8s-hostpath longhorn; do
  if kubectl get storageclass "$sc" >/dev/null 2>&1; then
    ok "StorageClass $sc"
  else
    bad "StorageClass $sc missing"
  fi
done

echo "== Longhorn =="
lh_total="$(kubectl -n longhorn-system get pods --no-headers 2>/dev/null | wc -l)"
lh_running="$(kubectl -n longhorn-system get pods --no-headers 2>/dev/null | awk '$3 == "Running" { n++ } END { print n + 0 }')"
if [[ "$lh_total" -gt 0 && "$lh_running" -eq "$lh_total" ]]; then
  ok "Longhorn pods running ($lh_running/$lh_total)"
else
  bad "Longhorn pods running: $lh_running/$lh_total"
fi

volumes="$(kubectl -n longhorn-system get volumes.longhorn.io -o json 2>/dev/null | jq '[.items[] | select(.status.robustness == "healthy")] | length')"
if [[ "${volumes:-0}" -ge 3 ]]; then
  ok "${volumes} healthy Longhorn volumes"
else
  bad "healthy Longhorn volumes: ${volumes:-0} (want >= 3)"
fi

echo "== CloudNativePG =="
phase="$(kubectl -n orders get cluster orders-db -o jsonpath='{.status.phase}' 2>/dev/null)"
if [[ "$phase" == "Cluster in healthy state" ]]; then
  ok "CNPG cluster healthy"
else
  bad "CNPG phase: ${phase:-missing}"
fi

instances="$(kubectl -n orders get pods -l cnpg.io/cluster=orders-db --no-headers 2>/dev/null | wc -l)"
if [[ "$instances" -eq 3 ]]; then
  ok "3 CNPG instances"
else
  bad "CNPG instances: $instances (want 3)"
fi

pvc="$(kubectl -n orders get pvc --no-headers 2>/dev/null | grep -c 'orders-db')"
if [[ "$pvc" -ge 3 ]]; then
  ok "${pvc} CNPG PVCs"
else
  bad "CNPG PVCs: $pvc (want 3)"
fi

echo "== App =="
avail="$(kubectl -n orders get deploy orders-api -o jsonpath='{.status.availableReplicas}' 2>/dev/null)"
if [[ "${avail:-0}" -ge 3 ]]; then
  ok "orders-api available ${avail}/3"
else
  bad "orders-api available ${avail:-0}/3"
fi

if [[ -n "$CP1_IP" ]]; then
  code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: api.lab.test' "http://$CP1_IP/healthz" 2>/dev/null)"
  if [[ "$code" == "200" ]]; then
    ok "API /healthz 200"
  else
    bad "API /healthz: ${code:-no response}"
  fi

  code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: api.lab.test' "http://$CP1_IP/api/v1/orders" 2>/dev/null)"
  if [[ "$code" == "200" ]]; then
    ok "API v1 200"
  else
    bad "API v1: ${code:-no response}"
  fi

  code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: api.lab.test' "http://$CP1_IP/api/v2/orders" 2>/dev/null)"
  if [[ "$code" == "200" ]]; then
    ok "API v2 200"
  else
    info "API v2: ${code:-no response} (expected before the 2.0.0 release)"
  fi
fi

echo "== Web =="
web_avail="$(kubectl -n orders get deploy orders-web -o jsonpath='{.status.availableReplicas}' 2>/dev/null)"
if [[ "${web_avail:-0}" -ge 2 ]]; then
  ok "orders-web available ${web_avail}/2"
else
  bad "orders-web available ${web_avail:-0}/2"
fi

if [[ -n "$CP1_IP" ]]; then
  code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: app.lab.test' "http://$CP1_IP/web-healthz" 2>/dev/null)"
  if [[ "$code" == "200" ]]; then
    ok "web /web-healthz 200"
  else
    bad "web /web-healthz: ${code:-no response}"
  fi

  code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: app.lab.test' "http://$CP1_IP/" 2>/dev/null)"
  if [[ "$code" == "200" ]]; then
    ok "web UI 200"
  else
    bad "web UI: ${code:-no response}"
  fi

  code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: app.lab.test' "http://$CP1_IP/api/v1/orders" 2>/dev/null)"
  if [[ "$code" == "200" ]]; then
    ok "web proxy -> API v1 200"
  else
    bad "web proxy -> API v1: ${code:-no response}"
  fi
fi

echo "== Argo CD =="
if kubectl get namespace argocd >/dev/null 2>&1; then
  for app in orders-api orders-web orders-db; do
    sync="$(kubectl -n argocd get application "$app" -o jsonpath='{.status.sync.status}' 2>/dev/null)"
    health="$(kubectl -n argocd get application "$app" -o jsonpath='{.status.health.status}' 2>/dev/null)"
    if [[ "$sync" == "Synced" && "$health" == "Healthy" ]]; then
      ok "Argo $app Synced/Healthy"
    else
      info "Argo $app ${sync:-?}/${health:-?}"
    fi
  done
else
  info "Argo CD not installed"
fi

echo "== Host services =="
if curl -fsS http://127.0.0.1:3000/api/healthz >/dev/null 2>&1; then
  ok "Gitea healthy"
else
  info "Gitea not reachable"
fi

if curl -fsS http://127.0.0.1:9002/minio/health/live >/dev/null 2>&1; then
  ok "MinIO healthy"
else
  info "MinIO not reachable"
fi

if [[ -n "$CP1_IP" ]] && curl -fsS "http://$CP1_IP:32000/v2/_catalog" >/dev/null 2>&1; then
  ok "registry reachable from host"
else
  info "registry not reachable from host"
fi

echo
echo "passed=$PASS failed=$FAIL"
[[ "$FAIL" -eq 0 ]]
