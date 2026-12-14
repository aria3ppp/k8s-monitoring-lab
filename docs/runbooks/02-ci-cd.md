# Runbook 02 — local CI and GitOps

## Start Gitea, the runner, and MinIO

```bash
make gitea
```

This starts the compose stack, creates the `lab` admin user (`labadmin123`), generates a runner token into `infra/gitea/.env`, starts the runner, and creates empty `orders-api` / `orders-deploy` repositories.

Check:

```bash
docker compose -f infra/gitea/docker-compose.yml ps
curl -s http://127.0.0.1:3000/api/healthz
docker logs lab-runner --tail=50
```

In Gitea: **Site Administration -> Actions -> Runners** should show `lab-runner` online.

## Seeding from GitHub

If the project is being followed from the public GitHub repos, run this after `make gitea` instead of pushing local checkouts by hand:

```bash
make seed-gitea GITHUB_OWNER=<github-owner>
```

It imports `k8s-monitoring-lab-orders-api` -> `lab/orders-api` and `k8s-monitoring-lab-orders-deploy` -> `lab/orders-deploy` (including tags), then re-runs the Gitea setup to apply branch protection and variables. Repository naming and the manual alternative are in [../github.md](../github.md).

## Push the repositories manually

The token is in `infra/gitea/.env` (`GITEA_TOKEN`).

```bash
source infra/gitea/.env

cd orders-api
git init -b main
git add .
git commit -m "orders-api initial"
git remote add origin "http://lab:${GITEA_TOKEN}@127.0.0.1:3000/lab/orders-api.git"
git push -u origin main

cd ../orders-deploy
git init -b main
git add .
git commit -m "orders-deploy initial"
git remote add origin "http://lab:${GITEA_TOKEN}@127.0.0.1:3000/lab/orders-deploy.git"
git push -u origin main
```

## Repository variables and secret

In `lab/orders-api` -> Settings -> Actions:

| Kind | Name | Value |
|---|---|---|
| Variable | `REGISTRY` | `<cp1-ip>:32000` (from `make discover`) |
| Variable | `DEPLOY_REPO` | `http://<gateway-ip>:3000/lab/orders-deploy.git` |
| Secret | `DEPLOY_REPO_TOKEN` | `GITEA_TOKEN` from `infra/gitea/.env` |

The gateway IP is the address pods and job containers use to reach the host; `make discover` prints it.

## What triggers what

| Event | Jobs that run | PR created? |
|---|---|---|
| push to a development branch, no PR open | none | no |
| open or update a pull request | `test` only | no; your PR stays yours |
| push to `main` | `test`, then `build-and-deploy` | yes, one promotion PR in `orders-deploy` |
| push a `v*` tag | `test`, then `build-and-deploy` | yes, one promotion PR in `orders-deploy` |

The workflow never creates pull requests for development branches. Its only PR is the deploy promotion
PR, from `deploy/<tag>` to the protected `main` of `orders-deploy`, and only for a push to `main` or a
version tag. Pushing more commits to an open development PR updates that PR and reruns `test`; it does
not open anything else.

## Trigger the first pipeline

```bash
cd orders-api
git tag v1.0.0
git push origin v1.0.0
```

`main` is protected, so release pushes send only the tag. For code changes, push a branch and open a
pull request. On a brand-new repository, push `main` once before re-running `make gitea` so the
script can apply the protection rule.

Expected:

1. `test` passes (`go test`, `go vet`).
2. `build-and-deploy` builds two images and pushes both to `<cp1-ip>:32000/lab/`:
   `orders-api:<tag>` and `orders-web:<tag>`.
3. It pushes a `deploy/<tag>` branch and opens a promotion pull request against `main` in
   `orders-deploy`, updating both `values.yaml` files. It does not push `main`.

Verify:

```bash
curl -s http://<cp1-ip>:32000/v2/_catalog
# open http://127.0.0.1:3000/lab/orders-deploy/pulls
```

## Merge the promotion PR

`main` is protected, so the PR is the only path to Argo CD. Merge it from the Gitea UI, or:

```bash
source infra/gitea/.env
curl -s -u "lab:${GITEA_TOKEN}" -X POST \
  -H 'Content-Type: application/json' -d '{"do":"merge"}' \
  http://127.0.0.1:3000/api/v1/repos/lab/orders-deploy/pulls/<number>/merge
```

Argo CD syncs the merge commit within its poll interval. Nothing is deployed before the merge.

Check the protection rule:

```bash
curl -s -u "lab:${GITEA_TOKEN}" \
  http://127.0.0.1:3000/api/v1/repos/lab/orders-deploy/branch_protections/main
```

Expected: `enable_push: false`, `block_admin_merge_override: true`, and `required_approvals: 0` in
this single-user lab. Set it to 1 and add a second reviewer for a two-person approval gate. A direct
`git push origin main` is rejected either way.

`orders-api` main uses the same rule, so application changes also land through a pull request. Check
it against `/repos/lab/orders-api/branch_protections/main`.

## Point Argo CD at the deploy repo

```bash
make argocd
```

This installs Argo CD 10.20.9, creates the Gitea repository Secret, renders the gateway IP into the Application manifests, and applies the project plus the `orders-api`, `orders-web`, and `orders-db` Applications.

For what Argo CD is responsible for, what it does not do, and how canaries, A/B tests, and slow
rollouts coexist with auto-sync, see [../argocd.md](../argocd.md).

Check:

```bash
kubectl -n argocd get applications
kubectl -n argocd get application orders-api -o yaml | grep -A5 status
```

Expected: `orders-api` and `orders-web` Synced/Healthy; `orders-db` may be OutOfSync until
manually synced (by design). The two workloads scale independently even though one CI run builds
and versions both images.

Open the UI:

```bash
kubectl -n argocd port-forward svc/argocd-server 8080:443
# https://localhost:8080
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
```

## Demonstrate drift correction

```bash
kubectl -n orders scale deploy orders-api --replicas=1
sleep 30
kubectl -n orders get deploy orders-api
```

`selfHeal: true` restores three replicas.

## Rollback

`orders-deploy` `main` is protected, so direct `git push origin main` is rejected. Use Gitea's **Revert** button on the merge commit, or open a revert PR from a branch:

```bash
cd orders-deploy
git fetch origin
git checkout main
git pull --ff-only origin main
git checkout -b revert/<name>
git log --oneline -5
git revert <bad-commit>
git push -u origin revert/<name>
# open the PR in Gitea and merge it
```

Argo syncs the previous immutable image tag. Prefer `git revert` over `argocd app rollback`; Git is the audit trail.

## Manual gate for breaking/destructive changes

- `orders-db` Application has no `automated` policy. Sync it from the UI or:

```bash
kubectl -n argocd patch application orders-db --type merge \
  -p '{"operation":{"sync":{}}}'
```

- For a contract migration, take a fresh backup first, then run the SQL manually (see [03-migrations.md](03-migrations.md)). Do not merge it into the auto-synced app path.
