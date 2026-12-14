#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DATA_PATH="${MULTIPASS_DATA_PATH:-$HOME/multipass-data}"

echo "== Host tools =="
missing=()
for cmd in multipass kubectl helm docker jq curl git; do
  if command -v "$cmd" >/dev/null 2>&1; then
    printf 'ok      %-10s %s\n' "$cmd" "$(command -v "$cmd")"
  else
    printf 'missing %-10s\n' "$cmd"
    missing+=("$cmd")
  fi
done
if (( ${#missing[@]} > 0 )); then
  cat >&2 <<EOF

Install the missing tools, then rerun 'make host':
  multipass            sudo snap install multipass
  kubectl, helm        sudo snap install kubectl --classic; sudo snap install helm --classic
  docker               https://docs.docker.com/engine/install/ubuntu/
  jq, curl, git        sudo apt-get install -y jq curl git

The CI workflow downloads Mike Farah yq v4 inside the job; it is not a host prerequisite.
EOF
  exit 1
fi

echo
echo "== Docker =="
if docker info >/dev/null 2>&1; then
  echo "docker daemon reachable"
else
  echo "WARNING: docker daemon is not reachable; Gitea, act_runner, and MinIO need it." >&2
  echo "         Start Docker and ensure your user can access /var/run/docker.sock." >&2
fi

echo
echo "== Multipass =="
if ! multipass list >/dev/null 2>&1; then
  cat >&2 <<'EOF'
Multipass is installed but not reachable or not authenticated.

  sudo multipass set local.passphrase=labpass123
  multipass authenticate labpass123

If the socket is still unavailable, check: sudo systemctl status snap.multipass.multipassd
EOF
  exit 1
fi
multipass version

echo
echo "== Driver =="
driver="$(multipass get local.driver 2>/dev/null || true)"
echo "local.driver: ${driver:-unknown}"
if [[ "$driver" != "qemu" ]]; then
  cat <<'EOF'
Set the QEMU driver before creating VMs:
  sudo multipass set local.driver=qemu
EOF
fi

echo
echo "== Data path =="
data_path="$(multipass get local.data-path 2>/dev/null || true)"
if [[ -n "$data_path" ]]; then
  echo "local.data-path: $data_path"
  if [[ ! -d "$DATA_PATH" ]]; then
    echo "Creating $DATA_PATH"
    mkdir -p "$DATA_PATH"
  fi
else
  cat <<EOF
This Multipass version does not expose local.data-path; VM disks will use the
default location on /. Keep at least ~40 GB free, or install a newer Multipass
if you want the disks on the media mount.
EOF
fi

echo
echo "== Host resources =="
free -h
# Multipass 1.17 stores VM disks under /; show that filesystem explicitly.
df -h / "$ROOT" 2>/dev/null || df -h /

cat <<EOF

Expected VM sizing: 3 CPU / 5 GB / 30 GB each, 15 GB total commit.
4 GB per VM is the minimum for the full stack; cp2 has hit memory pressure at that size.
If the driver or data path is not what you want, set them before creating VMs:

  sudo multipass set local.driver=qemu
  sudo multipass set local.data-path=$DATA_PATH

If Multipass cannot write to the media mount, connect the removable-media
interface (requires sudo) or keep the default data path:

  sudo snap connect multipass:removable-media

Then run: make vms
EOF
