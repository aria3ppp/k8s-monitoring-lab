> Superseded by [05-drills.md](05-drills.md). Kept as an older draft; follow the canonical runbook listed in `docs/README.md`.

# Runbook 06 — Operations drills

Run these only after the stack is healthy. Record the observed result for each.

## Drain a node (Longhorn reattach)

```bash
kubectl drain k8s-cp3 --ignore-daemonsets --delete-emptydir-data
kubectl get pods -n orders -o wide -w
kubectl -n longhorn-system get volumes.longhorn.io
kubectl -n longhorn-system get replicas.longhorn.io
```

Expected: the CNPG pod on cp3 is evicted and rescheduled; Longhorn detaches/reattaches the volume (or CNPG promotes a standby). With `microk8s-hostpath` the pod would stay Pending.

```bash
kubectl uncordon k8s-cp3
```

## Lose one VM

```bash
multipass stop k8s-cp3
kubectl get nodes
kubectl -n orders get cluster orders-db
kubectl -n orders get pods -o wide
curl -s http://api.lab.test/api/v1/orders >/dev/null && echo "API still serving"
```

Expected: 2-of-3 dqlite quorum holds; CNPG promotes a standby; the app pod on cp3 reschedules; API writes continue.

```bash
multipass start k8s-cp3
kubectl get nodes -w
kubectl -n orders get pods -w
```

## Lose two VMs (quorum loss)

```bash
multipass stop k8s-cp2
kubectl get nodes            # API may hang or fail
```

Expected: control plane loses quorum. Already-running pods may keep serving, but API writes stop. This is the HA boundary.

Restart both before continuing.

## Kill an app pod

```bash
kubectl -n orders delete pod -l app.kubernetes.io/name=orders-api --field-selector=status.phase=Running
kubectl -n orders get pods -w
```

Expected: the ReplicaSet recreates pods; readiness gates traffic; the PDB keeps at least 2 available during voluntary disruptions.

## Failed migration

Create a scratch namespace and run a broken migration Job (bad SQL). Expected:

- the Job fails (`backoffLimit: 0`);
- Argo sync stays failed;
- the old app version keeps serving.

Fix forward by correcting the migration and re-syncing. Never `migrate down` live.

## Backup and restore

Trigger a backup:

```bash
kubectl -n orders create -f - <<'EOF'
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: orders-db-drill
spec:
  cluster:
    name: orders-db
EOF
kubectl -n orders get backup orders-db-drill -w
```

Recover into a scratch cluster using CNPG `bootstrap.recovery` (see the CNPG docs for the pinned version) or restore a `pg_dump` into a scratch database. Verify row counts before deleting the scratch cluster.

## Upgrade under load

Run the load generator, tag a new release, and watch Grafana:

- 5xx stays 0 (or within SLO);
- p95 stays flat;
- pods roll without dropping requests;
- Argo history shows the new revision and can roll back.
