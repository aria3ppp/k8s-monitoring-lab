# Slide outline

10 slides for presenting the lab. Each slide has one point and one proof.

## 1. Goal

Learn Kubernetes parts that tutorials skip: HA control plane, database storage and safe changes.

Proof: architecture diagram and `make verify`.

## 2. Architecture

3 Ubuntu VMs, all MicroK8s control-plane nodes, one NAT bridge. Gitea, act_runner and MinIO on host.

Proof: `kubectl get nodes -o wide`; `multipass list`.

## 3. Control-plane HA

MicroK8s uses dqlite, not etcd. 3 voters = 2-of-3 quorum; one node can fail. 2 voters is worse than 1.

Proof: `microk8s status` shows `high-availability: yes` and 3 voters; stop a VM and API stays up.

## 4. Storage

`PGDATA` goes on block storage, never NFS. Local-path is fast but pinned to the node. Longhorn gives attach/detach like EBS.

Proof: 3 Longhorn volumes, 2 replicas each on different nodes. Note: all replicas share one host disk.

## 5. Database HA

CloudNativePG runs 3 Postgres instances, one per node, with a sync standby and `-rw` service. Operator handles failover.

Proof: `kubectl -n orders get pods -L cnpg.io/instanceRole`; delete primary and watch promotion.

## 6. Delivery pipeline

CI builds an immutable image and opens a promotion PR for the tag. Merge -> Argo CD syncs. Argo never builds.

Proof: Gitea Actions run, image tag in `orders-deploy`, Argo app history.

## 7. Schema evolution

Expand/contract under live traffic: add nullable column, dual-write, backfill, switch reads, stop old writes, drop later. Migration runs as PreSync Job with advisory lock.

Proof: Grafana 5xx stays 0; `schema_migrations`; Job logs.

## 8. API evolution

v1 and v2 coexist in 2.x. v1 gets deprecation headers; removal waits for zero traffic. Canary weights 10/50/100 test the server release.

Proof: curl both versions; Grafana per-version and per-track panels; weighted TraefikService.

## 9. Monitoring

RED metrics by API version and track; Postgres replication; Longhorn volume health; cluster resources. Alerts exist, Alertmanager is off to save RAM.

Proof: Grafana dashboards and `kubectl get servicemonitor,podmonitor -A`.

## 10. Failure drills and lessons

Stop one node: quorum holds, CNPG fails over, app reschedules. Stop two: control plane loses quorum, pods keep serving. Drain: Longhorn reattaches. Rollback: revert deploy PR.

Proof: results table in `docs/runbooks/05-drills.md`.

## Closing — what is missing

Registry auth/TLS, secret management, network policies, real fault domains, off-host DR, SLOs. Local lab, not production.

## Demo checklist

- [ ] 3 nodes Ready and HA reported
- [ ] Longhorn healthy with 2 replicas
- [ ] CNPG healthy, 3 instances
- [ ] Loadgen running, Grafana RED visible
- [ ] CI green, image tag bumped
- [ ] Expand migration done with zero errors
- [ ] Canary split 10 -> 50 -> 100
- [ ] v2 response correct, v1 unchanged
- [ ] Primary failover
- [ ] Rollback
- [ ] `make verify` passes
