# FAQ and design reasoning

## Why three VMs instead of two?

MicroK8s's datastore is dqlite, a Raft-based distributed SQLite. Quorum needs a majority:

- 3 voters: 2 must be up, so one node can fail.
- 2 voters: both must be up, so losing either freezes the control plane — worse than a single node.
- 1 voter: no HA.

Three also lets the app run one replica per node and lets CNPG place three Postgres instances with required anti-affinity. That is the smallest cluster that demonstrates real HA.

## Is deployment automatic or manual?

Both, on purpose:

| Change | Path | Gate |
|---|---|---|
| Normal app commit | CI builds/pushes; opens deploy promotion PR; merge; Argo auto-syncs | automatic build, one merge |
| Breaking app release | deploy-repo PR; Argo syncs after merge | human review |
| Additive migration | Argo PreSync Job | automatic |
| Destructive contract migration | separate manual Argo sync + backup | human approval |

The point is not "everything automatic"; it is choosing which changes are safe to automate.

## How is a version assigned?

- Release: `git tag v2.0.0` -> image `v2.0.0-<sha>`.
- Main: image `<sha>`, version label `0.0.0-main.<sha>`.
- No `latest`; the deploy repo pins an immutable tag.
- SemVer communicates intent: major = breaking, minor = additive, patch = fix.

CI computes the tag, builds once, pushes once, and opens a promotion PR against the protected `main` in `orders-deploy`. Argo CD never builds; it only reconciles desired state.

## Why both v1 and v2 live at the same time?

A breaking API change is a migration, not a one-day switch:

1. release v2 alongside v1;
2. clients move at their own pace;
3. metrics prove v1 traffic is zero;
4. remove v1 in a later major release.

The binary serves both routes, so one deployment can support both contracts. The canary mechanism is for the server release itself; API-version migration is driven by consumers and measured in Grafana.

## Why not run migrations at app startup?

With multiple replicas, every pod would race the same migration. A failure would crash-loop the fleet, and rolling back the app image could roll back code before the schema. A single Kubernetes Job with golang-migrate's advisory lock serializes the change and blocks the Argo sync if it fails, while the old version keeps serving.

## Why expand/contract instead of `ALTER TABLE ... RENAME`?

A rename breaks the old code instantly. Expand/contract keeps both shapes valid during the transition:

1. add the new nullable column;
2. dual-write;
3. backfill;
4. switch reads;
5. stop writing the old column;
6. drop it in a later, manually gated release.

Every step is reversible until the final drop.

## Why Longhorn and not local-path or NFS?

- **NFS/shared filesystem:** unsafe for `PGDATA` (locking, `fsync`, corruption risk).
- **Local-path:** fastest, but the volume is pinned to one node; a drain leaves the pod Pending.
- **Longhorn:** network block with 2 replicas; pod can reschedule and the volume reattaches. Similar to EBS/PD.
- **Ceph RBD:** the real on-prem distributed block system, but needs dedicated disks and much more RAM than this host has.

The lab's Longhorn replicas share one physical host, so they simulate attach/detach, not true rack isolation.

## What is CloudNativePG?

CloudNativePG (CNPG) is a Kubernetes operator for PostgreSQL. You declare a `Cluster` resource
(instances, storage, replication, backup target) and the operator creates and manages the pods,
PVCs, Services, and credentials.

It does more than backups:

- primary/standby streaming replication and synchronous replication;
- automatic failover and switchover, with `orders-db-rw` always following the primary;
- rolling configuration and minor-version changes;
- continuous WAL archiving and base backups to S3-compatible storage;
- restoring or bootstrapping a new cluster from those backups.

In this lab the operator runs in `cnpg-system`; the `orders-db` Cluster has three instances, one per
node, each on a Longhorn volume. The app connects through the generated `orders-db-app` secret and
the `orders-db-rw` service. Backups use `barmanObjectStore` against host MinIO, and a
`ScheduledBackup` runs daily at 02:00 with seven-day retention. See
[runbook 01](runbooks/01-storage-cnpg.md).

## Why three Postgres instances?

CNPG with three instances gives:

- one primary and two standbys;
- one synchronous standby (`minSyncReplicas: 1`), so an acknowledged commit exists on another node;
- automatic promotion on primary failure;
- enough members to survive a node loss and rebuild.

A single instance is simpler, but the database is a single point of failure. Two instances can fail over, but 3 is the usual odd-number setup with one sync standby.

## Why is MinIO on the host instead of in the cluster?

Gitea does not use it. MinIO is the S3 target for CNPG backups, and it sits outside the cluster on
purpose: a backup target inside the same cluster disappears in the failure you are protecting
against. It also simulates an external S3 endpoint without internet access and keeps memory off the
VMs. The in-cluster Service `minio.orders.svc:9000` maps to the host through a selectorless Service
and an Endpoints object pointing at the Multipass gateway. See
[storage](storage.md#why-minio-runs-on-the-host).

## What does `orders-db-rw` do?

CNPG maintains three services:

- `orders-db-rw`: always the current primary (app writes, migrations);
- `orders-db-ro`: read-only standbys;
- `orders-db-r`: any instance.

Using `-rw` means the app follows a failover without changing configuration.

## Can I run this on a 16 GB laptop?

Very tightly. The default is now 5 GB per VM (15 GB committed) because 4 GB caused memory pressure
and a dqlite quorum loss on cp2. On a 16 GB host, use 4 GB per VM (12 GB), trim monitoring/Argo, and
expect slower builds; 3 GB is not enough for the full stack. A two-node cluster would remove one
control-plane voter and lose HA; do not do that and call it HA.

## Is this production-ready?

No. It is a local lab. Missing pieces:

- registry authentication and TLS;
- secret management (Sealed Secrets/SOPS);
- TLS and cert-manager;
- network policies;
- off-host disaster recovery;
- real fault domains;
- alert routing and SLOs.

## Main design points

- 3-node MicroK8s cluster with dqlite quorum; tested one-node failure.
- Postgres on CloudNativePG with 3 instances and sync replication; Longhorn block storage, not NFS.
- Expand/contract migrations as Argo PreSync Jobs; old version keeps serving if migration fails.
- CI tags images immutably and updates GitOps; Argo syncs, self-heals and rolls back.
- v1 and v2 run side by side; canary with Traefik weights; remove v1 only when Grafana shows zero v1 traffic.
- Normal deploys are automatic; breaking and destructive changes need a PR or manual sync.

## Where do I look when something breaks?

Start with [troubleshooting.md](troubleshooting.md), then:

```bash
make verify
kubectl -n orders get pods,events --sort-by=.lastTimestamp
kubectl -n longhorn-system get volumes.longhorn.io
kubectl -n argocd get applications
```
