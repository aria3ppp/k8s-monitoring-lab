#!/usr/bin/env bash
set -euo pipefail

# Destructive: permanently deletes all three lab VMs and their disks.
for name in k8s-cp1 k8s-cp2 k8s-cp3; do
  if multipass info "$name" >/dev/null 2>&1; then
    echo "== deleting $name =="
    multipass delete --purge "$name"
  else
    echo "== $name not found =="
  fi
done

multipass list
