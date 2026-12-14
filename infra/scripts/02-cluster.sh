#!/usr/bin/env bash
set -euo pipefail

CP1=k8s-cp1
CP2=k8s-cp2
CP3=k8s-cp3

wait_microk8s() {
  local name="$1"
  local ready=0
  echo "== waiting for MicroK8s on $name =="
  for _ in $(seq 1 360); do
    if multipass exec "$name" -- test -x /snap/bin/microk8s 2>/dev/null; then
      ready=1
      break
    fi
    sleep 5
  done
  if [[ "$ready" -ne 1 ]]; then
    echo "MicroK8s is not installed on $name; run 'make vms' first" >&2
    exit 1
  fi
  multipass exec "$name" -- sudo microk8s status --wait-ready --timeout 900
}

join_node() {
  local target="$1"
  local join_cmd

  echo "== generating a join token for $target =="
  join_cmd="$(multipass exec "$CP1" -- sudo microk8s add-node \
    | grep -o 'microk8s join [^[:space:]]*' \
    | tail -1)"
  if [[ -z "$join_cmd" ]]; then
    echo "could not parse a join command from k8s-cp1" >&2
    exit 1
  fi

  echo "== joining $target =="
  # No --worker: all three nodes are control-plane voters (2-of-3 quorum).
  multipass exec "$target" -- sudo bash -c "$join_cmd"
  wait_microk8s "$target"
}

wait_microk8s "$CP1"
join_node "$CP2"
join_node "$CP3"

echo
echo "== cluster status =="
multipass exec "$CP1" -- sudo microk8s status
echo
multipass exec "$CP1" -- sudo microk8s kubectl get nodes -o wide
