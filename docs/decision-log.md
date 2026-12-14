# Decision log

Short ADR-style notes for the choices that shape the lab. Useful when someone asks "why not X?"

## ADR-001 — Three full control-plane nodes

**Decision:** three VMs, all joined without `--worker`.

**Why:** dqlite needs a majority. Three voters survive one node loss; two voters require both to be up. A worker-only second node avoids the 2-of-2 trap but gives no control-plane HA.

**Consequence:** ~15 GB of VM memory commit (5 GB per VM; the original 3 GB proved too small for the full stack) and a tight host budget. Workloads are spread one per node.

## ADR-002 — Multipass with QEMU

**Decision:** Multipass on the host, QEMU driver, NAT bridge.

**Why:** one command per VM, cloud-init support, easy rebuild. Bridged WiFi is unreliable.

**Gotchas:** Multipass 1.17 requires `local.passphrase` auth; the daemon needs IPv4 preference; the snap cannot read the media-mounted repo, so cloud-init is staged in `$HOME`.

## ADR-003 — Longhorn for database volumes

**Decision:** Longhorn `longhorn` StorageClass for CNPG, two replicas per volume; `microk8s-hostpath` remains default for everything else.

**Why:** block storage that can detach and reattach when a pod moves, like EBS/PD. Two replicas fit the 30 GiB disks and still tolerate one node loss.

**Rejected:** NFS for `PGDATA` (unsafe semantics); local-path only (node-pinned, drain leaves pod Pending); Ceph Rook (too much RAM/raw disk for this host).

**Limitation:** all replicas share one physical host; this simulates operability, not real fault isolation.

## ADR-004 — CloudNativePG with three instances

**Decision:** CNPG operator, one primary + two standbys, `minSyncReplicas: 1`, required anti-affinity.

**Why:** production-style Postgres HA: streaming replication, automatic failover, a stable `-rw` service, backups to S3.

**Rejected:** a single StatefulSet (database SPOF); two instances (failover works but not the odd-number/synchronous pattern).

## ADR-005 — Gitea Actions as local CI

**Decision:** Gitea 1.27.3 + act_runner 0.6.1 in Docker on the host.

**Why:** GitHub-Actions-style YAML, low memory, local, and a believable CI story. The runner uses the host Docker socket to build images.

**Tradeoff:** no hosted runners or managed secrets; lab-only credentials.

## ADR-006 — Argo CD for deployment

**Decision:** Argo CD watches the `orders-deploy` repo and polls every 60 s.

**Why:** GitOps gives drift detection, self-heal, history, and a clean rollback story. CI writes desired state; it never holds cluster credentials.

**Gate:** the app Application auto-syncs; the database Application is manual. Breaking changes go through a deploy-repo PR.

## ADR-007 — Helm for the app, raw CRs for operators

**Decision:** Helm chart for `orders-api`; plain YAML for CNPG and Longhorn values.

**Why:** Helm is good at parameterized Deployments, Services, Ingresses, PDBs, and a migration Job; operator CRs are already declarative and do not benefit from templating here.

## ADR-008 — Migrations as an Argo PreSync Job

**Decision:** golang-migrate in a Job annotated `argocd.argoproj.io/hook: PreSync`, `backoffLimit: 0`.

**Why:** one runner, advisory-lock serialization, and a failed migration blocks the sync while the old version keeps serving. App-startup migrations race across replicas and couple rollback order incorrectly.

## ADR-009 — Parallel API versions and a canary

**Decision:** one binary serves `/api/v1` and `/api/v2`; the v2 release is canaried with a weighted TraefikService; v1 is removed only when metrics show zero traffic.

**Why:** a breaking API change is a client migration, not a flag day. The canary validates the server release; the versioned routes let clients move independently.

## ADR-010 — Trimmed observability

**Decision:** kube-prometheus-stack with 6 h retention, Alertmanager disabled, etcd/controller/scheduler/proxy scraping disabled, 4 Gi local-path PVC.

**Why:** MicroK8s does not expose the standard control-plane endpoints, and the full stack does not fit the RAM budget alongside Longhorn and CNPG.

**Consequence:** dashboards and alerts demonstrate the workflow; production would add Alertmanager routing, longer retention, and remote storage.
