# Runbook 01 — storage and CloudNativePG

## Longhorn

```bash
kubectl get storageclass
kubectl -n longhorn-system get pods
kubectl -n longhorn-system get nodes.longhorn.io
kubectl -n longhorn-system get volumes.longhorn.io
kubectl -n longhorn-system get replicas.longhorn.io
```

Expected:

- `longhorn` StorageClass exists and is **not** default;
- every Longhorn pod Running;
- each CNPG volume `robust=healthy`;
- each volume has two replicas on different nodes.

Check a volume's replica placement:

```bash
kubectl -n longhorn-system get replicas.longhorn.io \
  -o custom-columns=NAME:.metadata.name,VOLUME:.spec.volumeName,NODE:.spec.nodeID,STATE:.status.currentState
```

## CNPG cluster

```bash
kubectl -n orders get cluster orders-db -o yaml | less
kubectl -n orders get pods -o wide -L cnpg.io/instanceRole
kubectl -n orders get svc | grep orders-db
kubectl -n orders get pvc
```

Expected:

- 3 instances, one primary and two standbys;
- `orders-db-rw`, `orders-db-ro`, `orders-db-r`;
- one `orders-db-<n>` PVC per instance, each on `longhorn`.

Connect to the primary:

```bash
PRIMARY=$(kubectl -n orders get pods -l cnpg.io/instanceRole=primary -o jsonpath='{.items[0].metadata.name}')
kubectl -n orders exec -it "$PRIMARY" -- psql -U postgres -d orders
```

Useful queries:

```sql
select version();
select * from pg_stat_replication;
select * from schema_migrations;
select count(*) from orders;
```

## Primary failover

```bash
PRIMARY=$(kubectl -n orders get pods -l cnpg.io/instanceRole=primary -o jsonpath='{.items[0].metadata.name}')
kubectl -n orders delete pod "$PRIMARY"
kubectl -n orders get pods -o wide -L cnpg.io/instanceRole -w
```

Expected:

- a standby is promoted within seconds;
- `orders-db-rw` endpoints point at the new primary;
- the app reconnects; brief 5xx is acceptable but should recover.

Verify through the service:

```bash
kubectl -n orders get endpoints orders-db-rw
```

## One node down

```bash
multipass stop k8s-cp3
kubectl get nodes
kubectl -n orders get pods -o wide
kubectl -n longhorn-system get volumes.longhorn.io
```

Expected:

- dqlite keeps quorum (2 of 3);
- the CNPG instance on cp3 disappears; if it was the primary, a standby promotes;
- the app pod on cp3 reschedules to a surviving node;
- affected Longhorn volumes become `degraded`, not `faulted`.

Restart:

```bash
multipass start k8s-cp3
kubectl get nodes -w
```

## Manual backup

```bash
kubectl apply -f - <<'EOF'
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: orders-db-manual
  namespace: orders
spec:
  cluster:
    name: orders-db
EOF

kubectl -n orders get backup
kubectl -n orders describe backup orders-db-manual
```

Check MinIO:

```bash
docker run --rm --network lab-ci_default \
  -e MC_HOST_local=http://labadmin:labadmin12345@minio:9000 \
  cgr.dev/chainguard/minio-client:latest ls -r local/postgres-backups | head
```

## Restore into a scratch cluster

`orders-deploy/cnpg/examples/restore-example.yaml` creates `orders-db-restore` from the object store. Apply it, wait for healthy, then compare row counts:

```bash
kubectl apply -f orders-deploy/cnpg/examples/restore-example.yaml
kubectl -n orders get cluster orders-db-restore
kubectl -n orders exec -it orders-db-restore-1 -- psql -U postgres -d orders -c 'select count(*) from orders;'
```

Delete the scratch cluster when done:

```bash
kubectl -n orders delete cluster orders-db-restore
kubectl -n orders delete pvc -l cnpg.io/cluster=orders-db-restore
```

## Backup API note

This lab pins CNPG operator 1.31.0, which still accepts `spec.backup.barmanObjectStore`.
`barmanObjectStore` is deprecated in 1.31 and removed in 1.32; when upgrading, move the backup
configuration to the `ObjectStore` resource and the Barman Cloud plugin/`externalClusters` API.
`retentionPolicy` is a sibling of `barmanObjectStore` under `spec.backup`, and `ScheduledBackup`
uses a six-field cron (seconds first) in this version.

## Fallback: local-path storage

If RAM or Longhorn is causing trouble, change one line in `orders-deploy/cnpg/cluster.yaml`:

```yaml
storage:
  storageClass: microk8s-hostpath
```

Apply it and recreate the cluster only if the existing PVCs cannot be reused. Postgres replication still provides database HA; only volume reattach behavior changes.
