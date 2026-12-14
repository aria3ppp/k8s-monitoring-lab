# Runbook 05 — operations drills

Run these one at a time, with Grafana and a load generator open. Record the observed outcome in the notes column.

## 1. Kill one node

```bash
multipass stop k8s-cp3
kubectl get nodes -w
kubectl -n orders get pods -o wide
kubectl -n orders get cluster orders-db
kubectl -n longhorn-system get volumes.longhorn.io
```

Expected: node `NotReady`; dqlite quorum holds; app pod reschedules; if the CNPG instance on cp3 was primary, a standby is promoted; affected Longhorn volumes are `degraded` but available.

Recover:

```bash
multipass start k8s-cp3
kubectl get nodes -w
kubectl -n orders get pods -o wide
```

## 2. Lose quorum (two nodes)

```bash
multipass stop k8s-cp2 k8s-cp3
kubectl get nodes          # may hang or fail
curl -s -H 'Host: api.lab.test' http://<cp1-ip>/healthz
```

Expected: control-plane API loses quorum; already-running pods on cp1 keep serving. This demonstrates the HA boundary. Recover both VMs.

## 3. Drain a node with a CNPG instance

```bash
kubectl drain k8s-cp3 --ignore-daemonsets --delete-emptydir-data
kubectl -n orders get pods -o wide
kubectl -n longhorn-system get volumes.longhorn.io
kubectl uncordon k8s-cp3
```

Expected: the CNPG pod is evicted; Longhorn detaches/reattaches the volume where the new pod schedules, or CNPG promotes a standby. Drains take longer than with local-path because of attach latency.

## 4. Primary failover only

```bash
PRIMARY=$(kubectl -n orders get pods -l cnpg.io/instanceRole=primary -o jsonpath='{.items[0].metadata.name}')
kubectl -n orders delete pod "$PRIMARY"
kubectl -n orders get pods -o wide -L cnpg.io/instanceRole -w
kubectl -n orders get endpoints orders-db-rw
```

Expected: promotion in seconds; the app reconnects; writes work again on the new primary.

## 5. Kill an app pod

```bash
kubectl -n orders delete pod -l app.kubernetes.io/name=orders-api --field-selector=status.phase=Running --dry-run=client -o name | head -1 | xargs kubectl -n orders delete
kubectl -n orders get pods -w
```

Expected: the Deployment recreates it; readiness gates traffic; the PDB keeps at least two available during voluntary disruption.

## 6. Failed migration

On a test branch, add a migration that references a missing table. Push and let Argo run the PreSync Job.

```bash
kubectl -n orders get jobs
kubectl -n orders logs job/orders-api-migrate --tail=100
kubectl -n orders get deploy orders-api
```

Expected: the Job fails, Argo stops the sync, and the previous pods keep serving. Fix forward; do not run `migrate down` live.

## 7. Backup and restore

```bash
kubectl apply -f orders-deploy/cnpg/examples/backup-now.yaml
kubectl -n orders get backup
kubectl -n orders describe backup orders-db-manual
```

Restore into a scratch cluster:

```bash
kubectl apply -f orders-deploy/cnpg/examples/restore-example.yaml
kubectl -n orders get cluster orders-db-restore
kubectl -n orders exec -it orders-db-restore-1 -- psql -U postgres -d orders -c 'select count(*) from orders;'
```

Compare with the source count, then delete the scratch cluster and its PVCs.

## 8. Upgrade under load

Keep the loadgen running. Tag a new app release, let CI push it, and let Argo roll it.

```bash
watch -n2 "kubectl -n orders get pods -o wide"
curl -s -H 'Host: api.lab.test' http://<cp1-ip>/api/v1/orders >/dev/null
```

Expected: `maxUnavailable: 0` plus readiness means the rollout adds a pod before removing one; loadgen failures stay at 0.

## 9. Rollback under load

```bash
cd orders-deploy
git revert HEAD
git push
kubectl -n argocd get application orders-api -w
```

Expected: the previous image tag returns; Grafana's `version` label changes; no schema rollback is required for additive migrations.

## Drill notes

| Drill | Observed | Surprise / lesson |
|---|---|---|
| Kill one node | | |
| Lose quorum | | |
| Drain | | |
| Primary failover | | |
| Kill app pod | | |
| Failed migration | | |
| Backup/restore | | |
| Upgrade under load | | |
| Rollback | | |
