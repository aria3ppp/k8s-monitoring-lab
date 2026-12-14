#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ENV_FILE="$ROOT/infra/gitea/.env"
GITEA_URL="${GITEA_URL:-http://127.0.0.1:3000}"
GITHUB_BASE="${GITHUB_BASE:-https://github.com}"
GITHUB_OWNER="${GITHUB_OWNER:-}"
PREFIX="${PREFIX:-k8s-monitoring-lab}"

if [[ -z "$GITHUB_OWNER" ]]; then
  echo "Set GITHUB_OWNER=<github-user-or-org> (e.g. make seed-gitea GITHUB_OWNER=yourname)" >&2
  exit 1
fi

if [[ ! -f "$ENV_FILE" ]]; then
  echo "Missing $ENV_FILE. Run 'make gitea' first." >&2
  exit 1
fi

# shellcheck disable=SC1090
source "$ENV_FILE"
if [[ -z "${GITEA_TOKEN:-}" ]]; then
  echo "GITEA_TOKEN missing from $ENV_FILE. Run 'make gitea' first." >&2
  exit 1
fi

if ! curl -fsS --max-time 5 "$GITEA_URL/api/healthz" >/dev/null; then
  echo "Gitea is not healthy at $GITEA_URL. Run 'make gitea' first." >&2
  exit 1
fi

if ! curl -fsS --max-time 5 -H "Authorization: token $GITEA_TOKEN" \
  "$GITEA_URL/api/v1/user" >/dev/null; then
  echo "Gitea rejected GITEA_TOKEN. Re-run 'make gitea' to refresh the local stack." >&2
  exit 1
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

seed_repo() {
  local local_name="$1" github_name="$2"
  local source="$GITHUB_BASE/$GITHUB_OWNER/$github_name.git"
  local remote="$GITEA_URL/lab/$local_name.git"
  local status

  echo "== checking lab/$local_name =="
  status="$(curl -s -o /dev/null -w '%{http_code}' \
    -H "Authorization: token $GITEA_TOKEN" \
    "$GITEA_URL/api/v1/repos/lab/$local_name/branches/main")"
  if [[ "$status" == "200" ]]; then
    echo "lab/$local_name already has main; leaving it untouched"
    return 0
  elif [[ "$status" != "404" ]]; then
    echo "Unexpected HTTP $status checking lab/$local_name" >&2
    exit 1
  fi

  local repo_status
  repo_status="$(curl -s -o /dev/null -w '%{http_code}' \
    -H "Authorization: token $GITEA_TOKEN" \
    "$GITEA_URL/api/v1/repos/lab/$local_name")"
  if [[ "$repo_status" == "404" ]]; then
    curl -fsS -u "lab:$GITEA_TOKEN" -X POST "$GITEA_URL/api/v1/user/repos" \
      -H 'Content-Type: application/json' \
      -d "{\"name\":\"$local_name\",\"private\":false,\"auto_init\":false}" >/dev/null
  fi

  echo "== cloning $source =="
  git clone --quiet "$source" "$tmp/$local_name"

  echo "== pushing main and tags to $remote =="
  GITEA_TOKEN="$GITEA_TOKEN" git -C "$tmp/$local_name" \
    -c credential.helper='!f() { echo username=lab; echo "password=$GITEA_TOKEN"; }; f' \
    push --quiet --tags "$remote" HEAD:refs/heads/main
  echo "seeded lab/$local_name from $GITHUB_OWNER/$github_name"
}

seed_repo orders-api "${PREFIX}-orders-api"
seed_repo orders-deploy "${PREFIX}-orders-deploy"

echo
echo "Refreshing Gitea branch protection, runner config, and orders-api variables..."
"$ROOT/infra/scripts/05-gitea.sh" >/dev/null

cat <<EOF
Seeding complete.

Local Gitea:
  lab/orders-api     <- $GITHUB_OWNER/${PREFIX}-orders-api
  lab/orders-deploy  <- $GITHUB_OWNER/${PREFIX}-orders-deploy

Next: make argocd
EOF
