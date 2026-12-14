# Storage design

## The short answer

Keep PostgreSQL's data on **block storage**, ideally local to the node, and get database HA from **Postgres streaming replication**, not from shared storage.

| Storage type | Examples | Use for Postgres? |
|---|---|---|
| Local block / local PV | MicroK8s `microk8s-hostpath`, cloud local NVMe | Yes, fast, node-pinned |
| Network block | EBS gp3, GCE PD, Ceph RBD, Longhorn | Yes, reattachable, higher latency |
| Shared filesystem | NFS, EFS, CephFS | **No** for `PGDATA`; backups only |
| Replicated local block | Mayastor, OpenEBS | Yes, but needs raw disks and tuning |

NFS-style filesystems have locking and `fsync` semantics that Postgres does not tolerate well for its data directory. Backups and WAL archives are different: object storage is the right place for those.

## What this lab uses

- **Longhorn** provides the `longhorn` StorageClass, used only by CNPG.
- Each CNPG instance gets a **5 Gi RWO block volume**.
- Longhorn keeps **2 replicas** of each volume on different VMs.
- CNPG runs **3 instances**, one per node, with required anti-affinity.
- The app connects to `orders-db-rw`; standbys are reachable through `orders-db-ro`.
- Backups go to **MinIO** on the host over S3 (`postgres-backups` bucket).

## Why MinIO runs on the host

Gitea does not use MinIO. The only consumer is CloudNativePG, which archives WAL and writes base
backups to the S3-compatible `postgres-backups` bucket.

MinIO runs outside the cluster on purpose:

- a backup target must survive the failure you are protecting against — losing all three VMs, all
  Longhorn replicas, or the CNPG custom resources;
- it simulates an external S3 endpoint (the production pattern) without internet access;
- it keeps RAM, CPU, and disk off the already tight VMs.

The in-cluster name `minio.orders.svc:9000` is backed by a **selectorless Service** plus an
**Endpoints** object pointing at the Multipass bridge gateway (`<gateway>:9002`). `09-cnpg.sh`
renders the gateway on first apply, and `discover.sh` re-renders it if the gateway changes. This is
a standard external-service mapping, not a data-path hack.

An in-cluster MinIO would be a modest change (Deployment/StatefulSet + PVC + Service) and is a
reasonable self-contained lab variant, but the backups would be lost with the cluster and MinIO
would compete for the same RAM and disk. Production would point CNPG at a managed S3 bucket or an
object store outside the Kubernetes failure domain.

Why 2 replicas and not Longhorn's default 3:

```
3 CNPG volumes x 5 Gi x 3 replicas = 45 Gi
3 CNPG volumes x 5 Gi x 2 replicas = 30 Gi
```

Thirty gigabytes fits the 30 Gi VM disks alongside the OS and images. Two replicas still survive one node loss. The tradeoff is that a second failure during rebuild can make a volume degraded/unavailable.

Why Longhorn rather than local-path for CNPG:

- a node drain evicts a CNPG pod; Longhorn detaches the volume and reattaches it where the pod lands;
- with `microk8s-hostpath`, the PV is pinned to the dead node and the pod stays Pending.
- Node-pinned local storage is faster and is a valid production choice when paired with Postgres replication, but it makes node maintenance more manual.

## Limits

- **One physical host.** All Longhorn replicas are on the same NVMe/controller. This simulates EBS-like attach/detach, not true fault isolation. Production spreads nodes across physical hosts and zones.
- **Double redundancy.** CNPG replicates data at the database layer, and Longhorn replicates at the storage layer. That is realistic (EBS + Postgres replication) but costs disk and write amplification.
- **iSCSI latency.** Postgres `fsync`-heavy writes are slower than local NVMe. Do not use this lab for performance numbers.
- **Ceph RBD** is the real on-prem distributed block system, but Rook-Ceph needs dedicated raw disks and more RAM than this host has.
- **Mayastor** needs raw NVMe devices and hugepages.

## Disk budget per node (30 Gi)

| Item | Approx |
|---|---|
| Ubuntu + MicroK8s | 5-7 Gi |
| Container images | 3-5 Gi |
| Longhorn replicas (3 x 5 Gi volumes x 2, spread) | ~10 Gi per node |
| Registry PVC (20 Gi request, one node) | sparse; images ~1-3 Gi |
| Prometheus PVC (4 Gi, one node) | 4 Gi |

The registry addon in MicroK8s 1.36 requires a 20 Gi volume request, so `03-addons.sh` uses
`registry --size 20Gi`. hostpath PVCs are not preallocated; the request does not reserve 20 Gi of
ext4 blocks, but it does mean the registry is the largest single claim on its node. The registry
and Prometheus use `microk8s-hostpath`, not Longhorn, so they do not multiply. If a node runs out
of space, reduce Prometheus retention/PVC or the registry's actual image retention before adding
replicas.

## Changing storage classes

The CNPG manifest has one line:

```yaml
storage:
  storageClass: longhorn
```

For a lower-RAM / lower-complexity run, change it to `microk8s-hostpath` and re-apply the CNPG Application. The database still has Postgres replication; only the volume reattach behavior changes.
