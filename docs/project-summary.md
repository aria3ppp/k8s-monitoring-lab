# Project summary

## Short description

Local Kubernetes lab on 3 Ubuntu VMs: MicroK8s HA, Go `orders-api`, CloudNativePG (3 PostgreSQL instances), Longhorn block storage, Gitea Actions CI, Argo CD GitOps, and Prometheus/Grafana monitoring.

## Main points

- 3-node MicroK8s cluster with dqlite 2-of-3 quorum; survives one node down.
- PostgreSQL on CloudNativePG: one primary, two standbys, one sync standby, automatic failover, required anti-affinity.
- Longhorn network-block PVCs for database volumes, 2 replicas each. No NFS for `PGDATA`.
- Expand/contract migrations as an Argo CD PreSync Job, with dual-write, batched backfill, read switch, and manual contract gate.
- API v1 -> v2 breaking change: both routes live in 2.x, v1 deprecation headers, Traefik weighted canary (10/50/100), v1 removal gated by Grafana traffic.
- Local CI/CD: Gitea Actions tests and builds immutable image tags; promotion PR on protected `orders-deploy` branch; Argo CD auto-sync, self-heal and rollback.
- Monitoring: Prometheus + Grafana for RED metrics, API version/track split, Postgres replication, Longhorn volumes, and cluster resources.
- Drills: node loss, quorum loss, drain with Longhorn reattach, primary failover, failed migration, backup/restore, rollout under load.

## Skills used

Kubernetes (MicroK8s, Deployments, PDB, topology spread, ingress), PostgreSQL HA (CloudNativePG, streaming replication, WAL), storage (Longhorn, PVC, local vs network block), GitOps (Argo CD, Helm), CI (Gitea Actions), monitoring (Prometheus, Grafana), Go, Docker, Linux networking (Multipass/NAT), migration design.

## Short explanation

I built this lab to practice the hard parts of Kubernetes: HA control plane, database storage, and safe changes. The cluster runs on 3 MicroK8s control-plane VMs. Postgres runs on CloudNativePG with one instance per node and synchronous replication, using Longhorn block volumes. Local Gitea Actions builds images and opens a promotion PR in the GitOps repo. Argo CD syncs, self-heals, and rolls back. The main demo is a breaking API change: v1 and v2 run together, v2 is canaried with Traefik weights, and v1 is removed only after Grafana shows zero traffic. Database changes use expand/contract, and migrations run as a PreSync Job so a failure blocks the sync while the old version keeps serving.

## Lab limits

- Single host: Longhorn replicas do not survive a host disk failure.
- Registry is unauthenticated; secrets are plain YAML.
- Alertmanager and TLS are not included in the first build.
