# Glossary

**act_runner** — the agent that executes Gitea Actions workflows, usually in Docker containers.

**Advisory lock** — a Postgres lock used by golang-migrate so two migration runs cannot execute at once.

**Argo CD** — a GitOps controller that continuously reconciles cluster state with a Git repository.

**Canary** — sending a small share of traffic to a new version before promoting it. Here, a weighted TraefikService splits traffic between the stable and canary Services.

**CloudNativePG (CNPG)** — a Kubernetes operator that runs and manages PostgreSQL clusters: replication, failover, services, backups.

**dqlite** — MicroK8s's distributed SQLite datastore, using Raft for consensus.

**Expand/contract (parallel change)** — a migration pattern: add the new shape, dual-write, backfill, switch reads, then remove the old shape.

**GitOps** — the desired state lives in Git; a controller (Argo CD) applies and continuously reconciles it.

**golang-migrate** — a migration tool that applies versioned SQL files and records them in `schema_migrations`.

**Immutable tag** — an image tag that is never reused, e.g. `v2.0.0-abc1234` or `abc1234`. Avoids "which code is `latest`?".

**Ingress** — Kubernetes HTTP routing. MicroK8s 1.36's addon runs Traefik, which also provides IngressRoute and Gateway API resources.

**Longhorn** — CNCF distributed block storage. Volumes are replicated across nodes and presented as block devices.

**PDB (PodDisruptionBudget)** — limits voluntary disruptions (drains) so a service keeps a minimum number of pods.

**PreSync hook** — an Argo CD Job that runs before the main sync. Used here for migrations.

**RED metrics** — Rate, Errors, Duration: the core service health signals.

**SemVer** — `MAJOR.MINOR.PATCH`; major means breaking, minor means additive, patch means fix.

**StatefulSet** — workload controller for stateful pods with stable identity and storage.

**Topology spread** — scheduler rule that spreads pods across nodes/zones. The app uses `kubernetes.io/hostname`.

**WAL** — Postgres write-ahead log; replication and point-in-time recovery depend on it.
