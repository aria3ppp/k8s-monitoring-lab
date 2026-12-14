#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
COMPOSE="$ROOT/infra/gitea/docker-compose.yml"
ENV_FILE="$ROOT/infra/gitea/.env"
CP1=k8s-cp1
CP1_IP="$(multipass info "$CP1" --format json | jq -r '.info["k8s-cp1"].ipv4[0]')"
GATEWAY="$(multipass exec "$CP1" -- ip route | awk '/default/{print $3}')"

docker compose -f "$COMPOSE" up -d gitea minio minio-init

echo "== waiting for Gitea =="
for _ in $(seq 1 90); do
  if curl -fsS http://127.0.0.1:3000/api/healthz >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
curl -fsS http://127.0.0.1:3000/api/healthz >/dev/null

# A fresh Gitea volume starts in installer mode (INSTALL_LOCK=false, no DB).
if ! docker exec -u git lab-gitea grep -q '^INSTALL_LOCK = true' /data/gitea/conf/app.ini 2>/dev/null; then
  echo "== completing Gitea install =="
  secret="$(openssl rand -hex 32)"
  docker exec -u git lab-gitea sed -i \
    -e 's/^INSTALL_LOCK = false/INSTALL_LOCK = true/' \
    -e "s/^SECRET_KEY =.*/SECRET_KEY = $secret/" \
    /data/gitea/conf/app.ini
  docker exec -u git lab-gitea gitea --config /data/gitea/conf/app.ini migrate
  docker compose -f "$COMPOSE" restart gitea >/dev/null
  for _ in $(seq 1 60); do
    if curl -fsS http://127.0.0.1:3000/api/healthz >/dev/null 2>&1; then
      break
    fi
    sleep 2
  done
fi

echo "== ensuring admin user =="
docker exec -u git lab-gitea gitea --config /data/gitea/conf/app.ini admin user create \
  --admin --username lab --password labadmin123 \
  --email lab@example.com --must-change-password=false || true

runner_token="$(grep -E '^GITEA_RUNNER_TOKEN=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- || true)"
if [[ -z "$runner_token" || "$runner_token" == "replace-me" ]]; then
  echo "== generating runner token =="
  token="$(docker exec -u git lab-gitea gitea --config /data/gitea/conf/app.ini actions generate-runner-token | tail -1)"
  if grep -q '^GITEA_RUNNER_TOKEN=' "$ENV_FILE" 2>/dev/null; then
    sed -i "s#^GITEA_RUNNER_TOKEN=.*#GITEA_RUNNER_TOKEN=$token#" "$ENV_FILE"
  else
    printf 'GITEA_RUNNER_TOKEN=%s\n' "$token" >> "$ENV_FILE"
  fi
  chmod 600 "$ENV_FILE"
fi

docker compose -f "$COMPOSE" up -d runner

if ! grep -q '^GITEA_TOKEN=' "$ENV_FILE" 2>/dev/null; then
  echo "== creating automation token =="
  api_token="$(curl -fsS -u lab:labadmin123 \
    -X POST http://127.0.0.1:3000/api/v1/users/lab/tokens \
    -H 'Content-Type: application/json' \
    -d '{"name":"lab-automation","scopes":["write:repository","write:user","write:admin"]}' \
    | jq -r '.sha1')"
  printf 'GITEA_TOKEN=%s\n' "$api_token" >> "$ENV_FILE"
fi

GITEA_TOKEN="$(grep '^GITEA_TOKEN=' "$ENV_FILE" | cut -d= -f2-)"

echo "== ensuring repositories =="
for repo in orders-api orders-deploy; do
  curl -fsS -u "lab:${GITEA_TOKEN}" \
    -X POST http://127.0.0.1:3000/api/v1/user/repos \
    -H 'Content-Type: application/json' \
    -d "{\"name\":\"$repo\",\"private\":false,\"auto_init\":false}" >/dev/null || true
done

# Protect main after it exists. Fresh repos have no main yet;
# re-run `make gitea` after the first push.
protect_main() {
  local repo="$1" approvals payload code
  echo "== protecting $repo main =="
  if ! curl -fsS -o /dev/null -u "lab:${GITEA_TOKEN}" \
    "http://127.0.0.1:3000/api/v1/repos/lab/$repo/branches/main" 2>/dev/null; then
    echo "$repo has no main branch yet; re-run this script after the first push"
    return 0
  fi
  approvals="${GATE_APPROVALS:-0}"
  case "$approvals" in
    ''|*[!0-9]*) echo "GATE_APPROVALS must be a number" >&2; exit 1 ;;
  esac
  payload="$(printf '{"branch_name":"main","enable_push":false,"enable_approvals_whitelist":false,"required_approvals":%s,"block_admin_merge_override":true,"block_on_rejected_reviews":true,"dismiss_stale_approvals":true,"block_on_outdated_branch":false,"enable_force_push":false}' "$approvals")"
  code="$(curl -s -o /dev/null -w '%{http_code}' -u "lab:${GITEA_TOKEN}" \
    -X POST -H 'Content-Type: application/json' -d "$payload" \
    "http://127.0.0.1:3000/api/v1/repos/lab/$repo/branch_protections")"
  if [[ "$code" == "409" ]]; then
    curl -fsS -o /dev/null -u "lab:${GITEA_TOKEN}" -X PATCH \
      -H 'Content-Type: application/json' -d "$payload" \
      "http://127.0.0.1:3000/api/v1/repos/lab/$repo/branch_protections/main"
  elif [[ "$code" != "201" ]]; then
    echo "failed to protect $repo main (HTTP $code)" >&2
    exit 1
  fi
  echo "$repo main protected (required approvals: $approvals)"
}

protect_main orders-deploy
protect_main orders-api

api="http://127.0.0.1:3000/api/v1/repos/lab/orders-api/actions"
set_var() {
  local name="$1" value="$2" code
  code="$(curl -s -o /dev/null -w '%{http_code}' -u "lab:${GITEA_TOKEN}" \
    -X POST -H 'Content-Type: application/json' -d "{\"value\":\"${value}\"}" \
    "${api}/variables/${name}")"
  if [[ "$code" == "409" ]]; then
    curl -fsS -o /dev/null -u "lab:${GITEA_TOKEN}" -X PUT \
      -H 'Content-Type: application/json' -d "{\"value\":\"${value}\"}" \
      "${api}/variables/${name}"
  fi
}
set_var REGISTRY "$CP1_IP:32000"
set_var DEPLOY_REPO "http://$GATEWAY:3000/lab/orders-deploy.git"
curl -fsS -o /dev/null -u "lab:${GITEA_TOKEN}" -X PUT \
  -H 'Content-Type: application/json' -d "{\"data\":\"${GITEA_TOKEN}\"}" \
  "${api}/secrets/DEPLOY_REPO_TOKEN"

echo
cat <<EOF
Gitea:   http://127.0.0.1:3000  (lab / labadmin123)
Runner token stored in $ENV_FILE
Automation token stored in the same file

Set these in the orders-api repository (Settings -> Actions):
  Variable REGISTRY    = $CP1_IP:32000
  Variable DEPLOY_REPO = http://$GATEWAY:3000/lab/orders-deploy.git
  Secret   DEPLOY_REPO_TOKEN = the GITEA_TOKEN value

CI opens a promotion PR from deploy/<tag> to orders-deploy main. Merge it to deploy.
Set GATE_APPROVALS=1 and add a second reviewer for a two-person approval gate.
EOF
