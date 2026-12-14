#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091
source "$ROOT/versions.env"
CLOUD_INIT_SRC="$ROOT/infra/cloud-init/node.yaml"

if [[ ! -f "$CLOUD_INIT_SRC" ]]; then
  echo "missing $CLOUD_INIT_SRC" >&2
  exit 1
fi

# Multipass is a snap and cannot read the repo on the media mount.
# Copy cloud-init to $HOME, which the snap can read.
CLOUD_INIT="$HOME/multipass-cloud-init.yaml"
cp "$CLOUD_INIT_SRC" "$CLOUD_INIT"
chmod 644 "$CLOUD_INIT"

IMAGE="${UBUNTU_IMAGE:-24.04}"
CPUS="${VM_CPUS:-3}"
MEMORY="${VM_MEMORY:-5G}"
DISK="${VM_DISK:-30G}"

for name in k8s-cp1 k8s-cp2 k8s-cp3; do
  if multipass info "$name" >/dev/null 2>&1; then
    echo "== $name already exists =="
    continue
  fi

  echo "== launching $name ($CPUS cpu, $MEMORY, $DISK) =="
  multipass launch "$IMAGE" \
    --name "$name" \
    --cpus "$CPUS" \
    --memory "$MEMORY" \
    --disk "$DISK" \
    --timeout 1800 \
    --cloud-init "$CLOUD_INIT" || {
      # Multipass may time out while snap is still installing.
      # Continue if the VM exists.
      if multipass info "$name" >/dev/null 2>&1; then
        echo "== $name exists after a launch timeout; continuing =="
      else
        exit 1
      fi
    }
done

echo
echo "== waiting for cloud-init on each VM =="
for name in k8s-cp1 k8s-cp2 k8s-cp3; do
  echo "-- $name --"
  # cloud-init may still install MicroK8s; retry up to 30 minutes.
  ready=0
  for _ in $(seq 1 360); do
    if multipass exec "$name" -- test -x /snap/bin/microk8s 2>/dev/null; then
      ready=1
      break
    fi
    sleep 5
  done
  if [[ "$ready" -ne 1 ]]; then
    echo "MicroK8s did not install on $name within 30 minutes" >&2
    multipass exec "$name" -- sudo tail -n 50 /var/log/cloud-init-output.log || true
    exit 1
  fi
  multipass exec "$name" -- sudo cloud-init status --long || true
done

echo
multipass list
