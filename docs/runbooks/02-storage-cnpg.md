> Superseded by [01-storage-cnpg.md](01-storage-cnpg.md). Kept as an older draft; follow the canonical runbook listed in `docs/README.md`.

# Runbook 02 — Longhorn and CloudNativePG

## Longhorn

```bash
make storage
kubectl get storageclass
kubectl -n longhorn-system get pods
```

Expected: `longhorn` StorageClass exists and is **not** `(default)`; all Longhorn pods Running.

`longhorn-values.yaml` sets `csi.kubeletRootDir` to MicroK8s's kubelet root. Without it,
`longhorn-driver-deployer` crash-loops because it cannot detect the snap-confined `kubelite`
process. See [troubleshooting](../troubleshooting.md#longhorn-driver-deployer-fatal-failed-to-get-arg-root-dir).

Test a volume:

```bash
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: longhorn-test
  namespace: default
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: longhorn
  resources:
    requests:
      storage: 1Gi
EOF
kubectl get pvc longhorn-test
kubectl -n longhorn-system get volumes.longhorn.io
kubectl -n longhorn-system get replicas.longhorn.io
```

Expected: 1 volume, 2 healthy replicas on two nodes.

## CloudNativePG

Ensure MinIO is running on the host:

```bash
docker ps --filter name=lab-minio
```

Install the operator and cluster:

```bash
make cnpg
```

The script installs the operator, patches the MinIO endpoint to the Multipass gateway IP, applies `orders-deploy/cnpg/`, and waits for `Cluster in healthy state`.

Verify:

```bash
kubectl -n orders get cluster
kubectl -n orders get pods -o wide
kubectl -n orders get pvc
kubectl -n longhorn-system get volumes.longhorn.io
```

Expected:

- 3 Postgres pods, one per node;
- 3 Bound 5 Gi PVCs on `longhorn`;
- 3 Longhorn volumes, each with 2 healthy replicas;
- `orders-db-rw`, `orders-db-ro`, `orders-db-r` services;
- `orders-db-app` Secret exists.

## Failover drill

```bash
PRIMARY=$(kubectl -n orders get cluster orders-db -o jsonpath='{.status.currentPrimary}')
echo "$PRIMARY"
kubectl -n orders delete pod "$PRIMARY"
kubectl -n orders get pods -w
kubectl -n orders get cluster orders-db -o jsonpath='{.status.currentPrimary}'
```

Expected: a standby is promoted; `orders-db-rw` follows it; writes work again. Replication rebuilds the old instance.

## Backups

```bash
kubectl -n orders get scheduledbackup
kubectl -n orders get backup
```

A manual backup:

```bash
kubectl -n orders create -f - <<'EOF'
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: orders-db-manual
spec:
  cluster:
    name: orders-db
EOF
```

Inspect the MinIO console at `http://127.0.0.1:9003` for the `postgres-backups` bucket.
