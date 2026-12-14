> Superseded by [02-ci-cd.md](02-ci-cd.md). Kept as an older draft; follow the canonical runbook listed in `docs/README.md`.

# Runbook 03 — Local CI and GitOps

## Host Docker trusts the registry

```bash
CP1_IP=$(multipass info k8s-cp1 --format json | jq -r '.info["k8s-cp1"].ipv4[0]')
sudo tee /etc/docker/daemon.json >/dev/null <<EOF
{"insecure-registries": ["$CP1_IP:32000"]}
EOF
sudo systemctl restart docker
```

Restarting Docker restarts the Gitea/runner/MinIO containers; they use `restart: unless-stopped`.

## Start the CI stack

```bash
make gitea
```

The script starts Gitea, MinIO, and `minio-init`, creates the `lab` admin user, writes a runner token and automation token to `infra/gitea/.env`, creates the `orders-api` and `orders-deploy` repositories, and starts the runner.

Open `http://127.0.0.1:3000` (`lab` / `labadmin123`).

## Repository variables

In `lab/orders-api` -> Settings -> Actions:

| Name | Value |
|---|---|
| `REGISTRY` | `<cp1-ip>:32000` |
| `DEPLOY_REPO` | `http://<gateway-ip>:3000/lab/orders-deploy.git` |
| secret `DEPLOY_REPO_TOKEN` | the `GITEA_TOKEN` from `infra/gitea/.env` |

`make discover` prints the exact values.

## Push the repositories

```bash
cd orders-api
git init -b main
git add .
git commit -m "orders-api v1"
git remote add origin "http://lab:<token>@127.0.0.1:3000/lab/orders-api.git"
git push -u origin main

cd ../orders-deploy
git init -b main
git add .
git commit -m "initial deploy state"
git remote add origin "http://lab:<token>@127.0.0.1:3000/lab/orders-deploy.git"
git push -u origin main
```

A push to `orders-api` main should:

1. run `go test ./...` and `go vet`;
2. build `$REGISTRY/lab/orders-api:<sha>`;
3. push it to the registry;
4. clone `orders-deploy`, update `charts/orders-api/values.yaml` `.image.tag`, and push `[skip ci]`.

Check the Actions tab and the deploy repo commit history.

## Argo CD

```bash
make argocd
```

The script installs Argo CD, registers the Gitea repo credentials, renders the Applications with the gateway IP, and applies `orders-api` (automated sync) and `orders-db` (manual sync).

```bash
PASSWORD=$(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d)
kubectl -n argocd port-forward svc/argocd-server 8080:443
# https://localhost:8080  admin / $PASSWORD
```

Verify:

```bash
kubectl -n argocd get applications
kubectl -n orders get deploy,pods
```

Drift drill:

```bash
kubectl -n orders scale deploy/orders-api --replicas=1
kubectl -n orders get deploy orders-api -w   # Argo restores 3 replicas
```

Rollback:

```bash
cd orders-deploy
git revert HEAD
git push
```

Argo syncs the previous immutable image tag.
