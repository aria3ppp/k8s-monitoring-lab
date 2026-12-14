# Runbook 04 — breaking API v1 to v2

This walkthrough ships the breaking `orders-api` v2 contract through the local CI and GitOps pipeline without downtime for v1 clients, then shows the gated path to retire v1.

## Contracts

v1:

```json
POST /api/v1/orders
{"customer_name":"Ada","amount_cents":1999,"currency":"USD"}

201
{"id":"...","customer_name":"Ada","amount_cents":1999,"currency":"USD","status":"created","created_at":"..."}
```

v2:

```json
POST /api/v2/orders
{"customer":{"name":"Ada"},"amount":{"cents":1999,"currency":"USD"}}

201
{"data":{"id":"...","customer":{"name":"Ada"},"amount":{"cents":1999,"currency":"USD"},"status":"created","created_at":"..."},
 "meta":{"api_version":"v2","request_id":"..."}}
```

v1 responses carry:

```text
Deprecation: true
Sunset: Wed, 31 Dec 2026 23:59:59 GMT
Link: </api/v2/orders>; rel="successor-version"
```

In the 2.x line the same binary serves both versions. A v1.x image exposes only `/api/v1`; `internal/api/api.go` gates v2 on the build major version (`VERSION` >= 2.0.0). Shipping 2.0.0 changes the contract only under the new `/api/v2` routes; the flat v1 handler stays compatible and starts sending deprecation headers.

## Preconditions

Run from the repository root with the lab running and the CI/GitOps loop already verified:

```bash
export KUBECONFIG=$PWD/.kube/lab.yaml
source infra/gitea/.env
kubectl -n orders get deploy orders-api
kubectl -n argocd get application orders-api
make verify
```

`make gitea` must already have set the `REGISTRY`, `DEPLOY_REPO`, and `DEPLOY_REPO_TOKEN` variables/secret on `lab/orders-api`. Configure git auth for the two local repos once if you have not already:

```bash
git -C orders-api config credential.helper '!f() { echo username=lab; echo "password=$GITEA_TOKEN"; }; f'
git -C orders-deploy config credential.helper '!f() { echo username=lab; echo "password=$GITEA_TOKEN"; }; f'
```

Make sure your local `orders-api` main matches Gitea's merged main:

```bash
git -C orders-api fetch origin
git -C orders-api checkout main
git -C orders-api merge --ff-only origin/main
```

## Release 2.0.0

1. Tag the merged `main` commit and push the tag. The `main` branch is protected, but pushing a tag is allowed:

   ```bash
   git -C orders-api tag v2.0.0
   git -C orders-api push origin v2.0.0
   ```

2. The Gitea Actions workflow runs `test`, then builds and pushes:
   - `orders-api:v2.0.0-<7-char-sha>`
   - `orders-web:v2.0.0-<7-char-sha>`

   It then opens a promotion PR in `orders-deploy` from `deploy/v2.0.0-<sha>` to `main`, updating `.image.tag` in both `charts/orders-api/values.yaml` and `charts/orders-web/values.yaml`. It does **not** push `orders-deploy` `main`.

3. Watch the workflow in Gitea (`http://127.0.0.1:3000/lab/orders-api/actions`) and merge the promotion PR. From the UI open `http://127.0.0.1:3000/lab/orders-deploy/pulls`, or use the API:

   ```bash
   curl -sS -u "lab:$GITEA_TOKEN" \
     'http://127.0.0.1:3000/api/v1/repos/lab/orders-deploy/pulls?state=open' \
     | jq '.[] | {number, title, head: .head.ref}'

   curl -sS -u "lab:$GITEA_TOKEN" -X POST \
     -H 'Content-Type: application/json' -d '{"do":"merge"}' \
     "http://127.0.0.1:3000/api/v1/repos/lab/orders-deploy/pulls/<number>/merge"
   ```

4. Argo CD polls every 60 seconds, runs the PreSync migration Job, and rolls the Deployment. Check:

   ```bash
   kubectl -n argocd get application orders-api
   kubectl -n orders get deploy orders-api -o wide
   kubectl -n orders get deploy orders-api \
     -o jsonpath='{range .spec.template.spec.containers[*]}{.image}{"\n"}{end}'
   kubectl -n orders get pods -o wide
   ```

   Expected: image tag is `v2.0.0-<sha>`, 3/3 pods ready, and the PreSync Job completed. If you also added migration `000003` from [03-migrations.md](03-migrations.md), its column is present; otherwise the migration Job is a no-op at `schema_migrations` version 2.

## Validate both contracts

Set the cp1 IP and exercise both versions. The `Host` header routes through Traefik without needing `/etc/hosts`:

```bash
CP1=$(multipass info k8s-cp1 --format json | jq -r '.info["k8s-cp1"].ipv4[0]')

# v1 must still return the flat shape and deprecation headers
curl -sS -D- -H 'Host: api.lab.test' http://$CP1/api/v1/orders | head -30

# v2 create: nested request, envelope response
curl -sS -H 'Host: api.lab.test' -H 'Content-Type: application/json' \
  -d '{"customer":{"name":"Ada"},"amount":{"cents":1999,"currency":"USD"}}' \
  http://$CP1/api/v2/orders

# v2 list: data + meta envelope
curl -sS -H 'Host: api.lab.test' http://$CP1/api/v2/orders
```

Expected: v1 returns `200` with `customer_name`, `amount_cents`, `Deprecation: true`, `Sunset: ...`, and `Link: </api/v2/orders>; rel="successor-version"`. v2 returns `201`/`200` with `data` containing nested `customer` and `amount`, and `meta` containing `api_version: "v2"` and a `request_id`. A v1.x image returns `404` for `/api/v2/orders`.

Check Grafana's **Orders API — RED and rollout** dashboard: request rate split by `api_version`, `orders_created_total{api_version="v2"}` increasing, 5xx at zero, and p95 latency steady.

## Optional canary before promoting stable

If you want to compare tracks before changing all replicas, leave the CI promotion PR unmerged for now and deploy the same v2 tag as a canary from a reviewed `orders-deploy` PR.

1. Create a branch in `orders-deploy` and edit `charts/orders-api/values.yaml`:

   ```yaml
   canary:
     enabled: true
     replicaCount: 1
     weight: 10
     image:
       repository: localhost:32000/lab/orders-api
       tag: "v2.0.0-<sha>"
   ```

   Keep the top-level `image.tag` at the current v1 release tag.

2. Commit, push the branch, open a PR in `orders-deploy`, and merge it. Argo creates `orders-api-canary`, its Service, and the weighted `TraefikService`; at `weight: 10` the split is 90% stable / 10% canary.

   ```bash
   kubectl -n orders get deploy,svc,ingressroute,traefikservice
   kubectl -n orders get traefikservice orders-api-weighted -o yaml | grep -A12 weighted
   ```

3. Raise the weight with reviewed PRs `10` -> `50` -> `100`, checking Grafana each time:
   - **Request split: stable vs canary** shows the expected ratio (`track` label);
   - 5xx ratio stays at 0;
   - p95 latency stays flat;
   - `orders_created_total` keeps increasing.

4. Promote: merge the CI promotion PR (sets stable `image.tag` to `v2.0.0-<sha>`), then merge a small PR setting `canary.enabled: false` (or `weight: 0`). Argo rolls stable to v2 and prunes the canary resources.

If you skip the canary, just merge the CI promotion PR; the normal rolling update handles the promotion.

At the end of 2.0.0 all replicas serve both APIs, with v1 marked deprecated. Monitor the v1 request rate in Grafana.

## Deprecate and remove v1 (3.0.0 exercise)

1. Keep v1 available and announce the `Sunset` date through the response headers.
2. Watch the Grafana `api_version=v1` panel until v1 request rate is zero for a soak period.
3. Prepare the 3.0.0 code change on an `orders-api` branch (not included in the published snapshot):
   - remove the `/api/v1` route registrations in `internal/api/api.go` and the v1 handlers in `internal/api/v1.go`;
   - in `internal/store/store.go`, stop selecting/inserting `customer_name` in the v2 paths (`CreateV2` writes only `customer_full_name`; `ListV2` reads only `customer_full_name`);
   - add a migration `ALTER TABLE orders ALTER COLUMN customer_name DROP NOT NULL;` and ship it earlier while dual-write is still active, so the new code can insert without the old column;
   - update tests for the removal.
4. Merge the code PR, tag `v3.0.0`, let CI open the promotion PR, merge it, and verify `/api/v1/orders` returns 404 while `/api/v2/orders` works.
5. Only then run the manual contract SQL from [03-migrations.md](03-migrations.md) after a fresh backup. Do not drop `customer_name` while the current 2.x image still writes it.

## Rollback

`orders-deploy` `main` is protected (`enable_push: false`), so `git push origin main` is rejected. Use the Gitea UI **Revert** action on the promotion/canary PR, or revert through a branch and PR:

```bash
cd orders-deploy
git fetch origin
git checkout main
git pull --ff-only origin main
git checkout -b revert/v2-release
git revert <merge-commit-sha>
git push -u origin revert/v2-release
cd ..
```

Open and merge the revert PR; Argo syncs the previous immutable image tag. For a canary rollback, merge a PR with `canary.enabled: false` or `weight: 0`. The schema remains additive until the contract step, so the previous app image continues to work.

## Key point

"The canary is for the server release; the API-version migration is for the clients. v1 and v2 coexist, v1 is deprecated with headers, and removal is gated on measured traffic — not on a date in a wiki."
