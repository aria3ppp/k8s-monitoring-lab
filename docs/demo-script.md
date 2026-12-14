# Live demo script

A 15-minute walkthrough of the lab. Each command has an expected result.

## 0. Set the stage (1 min)

> "This is a three-node MicroK8s cluster on three Ubuntu VMs. All three are control-plane nodes, so dqlite has a 2-of-3 quorum. The app is a Go orders API on Postgres. Postgres is CloudNativePG with three instances, one per node, on Longhorn network-block volumes. CI is local Gitea Actions; CD is Argo CD; metrics are Prometheus and Grafana."

Show:

```bash
export KUBECONFIG=$PWD/.kube/lab.yaml
kubectl get nodes -o wide
multipass exec k8s-cp1 -- sudo microk8s status | grep -E 'high-availability|datastore'
```

Expected: three `Ready` nodes; `high-availability: yes`; three datastore voters on port 19001.

## 1. Show the data layer (2 min)

```bash
kubectl -n orders get cluster orders-db
kubectl -n orders get pods -o wide
kubectl -n orders get pvc
kubectl -n longhorn-system get volumes.longhorn.io
kubectl -n longhorn-system get replicas.longhorn.io
```

Expected:

- cluster phase `Cluster in healthy state`;
- three Postgres pods, one per node;
- three 5 Gi `longhorn` PVCs;
- each volume `robust=healthy` with two replicas on different nodes.

Key point: "The database is not on NFS. Each instance has its own block volume on its node; Postgres streaming replication provides HA, and Longhorn makes the volume reattachable when a pod moves."

## 2. Show the API contracts (1 min)

```bash
CP1=$(multipass info k8s-cp1 --format json | jq -r '.info["k8s-cp1"].ipv4[0]')
curl -s -H 'Host: api.lab.test' http://$CP1/api/v1/orders
curl -s -H 'Host: api.lab.test' http://$CP1/healthz
```

Expected: v1 flat list; `{"status":"ok"}`. v1 responses carry `Deprecation` and `Sunset` headers once 2.0.0 is live.

### Web console

Open `http://app.lab.test` (or port-forward `kubectl -n orders port-forward svc/orders-web 8081:80`).
The console is a separate Deployment with its own image. It serves the UI and proxies every API
route from the same origin, so there is no CORS layer in the Go service.

- Create an order in the v1 form; the ticket appears in the table and the raw 201 response shows
  in the response panel.
- Switch to v2: the panel explains that `/api/v2` is not enabled on this build (404), while v1
  keeps serving. After 2.0.0, the same form posts the nested contract.
- Open `API explorer` to send `GET /healthz`, `GET /readyz`, `/metrics`, or any v1/v2 route.
- Scale only the web tier and show the API untouched:

```bash
kubectl -n orders scale deploy orders-web --replicas=4
kubectl -n orders get pods -l app.kubernetes.io/name=orders-web -o wide
kubectl -n orders get deploy orders-api orders-web
```

## 3. Start load (1 min)

```bash
(cd lab/loadgen && go run . -url http://api.lab.test -api v1 -rps 20 -duration 20m)
```

Keep it running in a second terminal. Open Grafana: `http://grafana.lab.test` -> "Orders API — RED and rollout". Request rate and zero 5xx are visible.

## 4. CI builds a versioned image (2 min)

In `orders-api`:

```bash
git tag v2.0.0
git push origin v2.0.0
```

Expected in Gitea Actions:

1. `test` job passes.
2. `build-and-deploy` builds `v2.0.0-<sha>` and pushes it to `<cp1-ip>:32000/lab/orders-api`.
3. It pushes a `deploy/<tag>` branch and opens a promotion PR against `orders-deploy` `main`;
   merging it updates `orders-deploy/charts/orders-api/values.yaml`.

Show:

```bash
curl -s http://<cp1-ip>:32000/v2/_catalog
kubectl -n argocd get application orders-api
```

Expected: image tag visible; Argo `Synced/Healthy` within ~60 s.

## 5. Expand migration under load (2 min)

The release includes `000002_expand.up.sql` (nullable `customer_full_name`). Argo runs it as a **PreSync Job**:

```bash
kubectl -n orders get jobs
kubectl -n orders logs job/orders-api-migrate
kubectl -n orders exec orders-db-1 -- psql -U orders -d orders -c '\d orders'
```

Expected: the new column exists; loadgen error count is still zero; the old app kept serving while the Job ran.

Key point: "Migrations are not run at app startup. One Job, serialized by an advisory lock, blocks the Argo sync if it fails, and the old version keeps serving."

## 6. Canary v2 at 10, 50, 100 percent (3 min)

Edit `orders-deploy/charts/orders-api/values.yaml`:

```yaml
canary:
  enabled: true
  replicaCount: 1
  weight: 10
  image:
    repository: localhost:32000/lab/orders-api
    tag: "v2.0.0-<sha>"
```

Commit and push. Argo applies it. Then raise `weight` to `50`, then `100`, each as a reviewed commit.

Show:

```bash
curl -s -H 'Host: api.lab.test' http://$CP1/api/v2/orders
kubectl -n orders get traefikservice orders-api-weighted -o yaml
```

Expected:

- v2 returns `{"data":{"customer":{"name":...},"amount":{...}},"meta":{"api_version":"v2",...}}`;
- v1 is unchanged;
- Grafana "Request split: stable vs canary" shows the 10/90, 50/50, 100/0 shift;
- error ratio stays 0, p95 stays flat.

Key point: "The v2 binary still serves the v1 contract, so canary traffic is safe. The breaking contract is opt-in under /api/v2."

## 7. Promote and deprecate (1 min)

Set `image.tag` to the v2 tag, disable the canary, and release 3.0.0 only after Grafana shows **zero v1 requests** for a soak period. Then run the manual contract SQL:

```bash
kubectl -n orders exec -i orders-db-1 -- psql -U orders -d orders < orders-api/manual/contract.sql
```

Key point: "The breaking change is a process, not a deploy: dual-write, backfill, switch reads, stop writes, then drop the old column behind a manual gate and a fresh backup."

## 8. Failure drill (2 min)

Delete the primary pod:

```bash
PRIMARY=$(kubectl -n orders get pods -l cnpg.io/instanceRole=primary -o jsonpath='{.items[0].metadata.name}')
kubectl -n orders delete pod "$PRIMARY"
kubectl -n orders get cluster orders-db -w
```

Expected: the operator promotes a standby; `orders-db-rw` follows the new primary; the loadgen keeps succeeding after a short reconnect.

Then stop a whole node:

```bash
multipass stop k8s-cp3
kubectl get nodes
kubectl -n orders get pods -o wide
multipass start k8s-cp3
```

Expected: the node goes `NotReady`, dqlite keeps quorum, the app pod on that node reschedules, CNPG loses one instance and promotes/rebalances. The API stays available.

## 9. Rollback (1 min)

```bash
cd orders-deploy
git revert HEAD
git push
kubectl -n argocd get application orders-api
```

Expected: Argo syncs the previous immutable tag; Grafana shows the version label switching back. No schema rollback is needed because the migration was additive.

## 10. Close

> "The interesting part is the gates: routine releases are automatic, but a breaking release is a reviewed deploy-repo PR, and a destructive migration is a manual sync with a backup. That is the difference between deploying often and deploying safely."

## Backup notes

- 3 nodes is the minimum for dqlite quorum; 2 voters is worse than 1.
- Storage: local or network **block**, never NFS for `PGDATA`; HA comes from Postgres replication.
- Longhorn gives EBS-like attach/detach in the lab; all VMs share one physical host, so it is not real fault isolation.
- Expand/contract: additive first, backfill, switch reads, remove old last.
- API versioning: SemVer tags, immutable image tags, parallel v1/v2, metrics-gated removal.
- GitOps: CI writes the desired state; Argo reconciles; drift is visible and reversible.
