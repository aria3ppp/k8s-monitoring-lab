# Architecture

```mermaid
flowchart TB
  subgraph HOST[Host]
    Gitea[Gitea + act_runner]
    MinIO[(MinIO S3)]
  end

  subgraph K8S[MicroK8s cluster: 3 control-plane voters]
    Ingress[Ingress] --> A1 & A2 & A3

    subgraph N1[k8s-cp1]
      A1[orders-api]
      D1[(Postgres primary)]
    end
    subgraph N2[k8s-cp2]
      A2[orders-api]
      D2[(Postgres standby)]
    end
    subgraph N3[k8s-cp3]
      A3[orders-api]
      D3[(Postgres standby)]
    end

    A1 & A2 & A3 --> RW[(orders-db-rw)]
    RW --> D1
    D1 -. streaming replication .-> D2 & D3
  end

  Gitea -->|image + GitOps commit| K8S
  D1 -. WAL backup .-> MinIO
```

```
HOST
├─ Gitea + act_runner + MinIO (Docker)
├─ Multipass NAT bridge
│   ├─ k8s-cp1 ─┐
│   ├─ k8s-cp2 ─┼─ one MicroK8s cluster (3 dqlite voters)
│   └─ k8s-cp3 ─┘
└─ Browser -> /etc/hosts -> VM IP
```

MinIO is a host service, not a Gitea dependency. Gitea uses its own data volume; MinIO is the S3
target for CNPG WAL and base backups, kept outside the cluster so backups survive a cluster loss.
The in-cluster `minio.orders.svc` name is a selectorless Service backed by an Endpoints object that
points at the host gateway. See [storage](storage.md#why-minio-runs-on-the-host).

## Control plane

All three nodes are full MicroK8s control-plane members. MicroK8s uses **dqlite**, a Raft-based distributed SQLite, as its datastore. Three voters give a 2-of-3 quorum:

- one node down: the API and scheduler continue;
- two nodes down: the control plane loses quorum, but already-running pods keep serving.

This is the smallest real HA control plane. Two voters would be worse than one: both would have to be up for quorum.

## Workloads

| Workload | Placement | Notes |
|---|---|---|
| `orders-api` stable | 3 replicas, one per node | topology spread on `kubernetes.io/hostname` |
| `orders-api` canary | 1 replica | only during a canary release |
| `orders-web` | 2 replicas, one per node | independent Deployment; scale it without touching the API |
| `orders-db` (CNPG) | 3 instances, one per node | required pod anti-affinity |
| Longhorn | DaemonSet/manager on all nodes | 2 replicas per DB volume |
| Prometheus/Grafana/Argo CD | scheduler-chosen | local-path PVCs for Prometheus |

The stable Deployment has a PodDisruptionBudget of `minAvailable: 2`, so voluntary disruptions (drains) cannot take the service below two replicas.

## Database

CloudNativePG runs one Postgres instance per node:

- each instance has its own **Longhorn RWO block PVC**;
- streaming replication keeps the standbys current;
- `minSyncReplicas: 1` guarantees one synchronous standby before a commit is acknowledged;
- the operator promotes a standby when the primary fails;
- the app and migrations connect to the `orders-db-rw` service, which always points at the current primary;
- daily `ScheduledBackup` objects go to MinIO over S3.

Longhorn is a network-block layer: a volume can detach and reattach when its pod moves. That makes node drains nicer than a node-pinned local PV, where the pod would stay Pending. Postgres replication is still what protects the data; Longhorn protects the volume's attachability.

## Ingress

MicroK8s 1.36's `ingress` addon runs **Traefik v3.6.13** on host ports 80/443, not ingress-nginx.
The app chart uses Traefik CRDs: an `IngressRoute` matches `api.lab.test` and forwards to a
`TraefikService` that holds the stable/canary weights. Changing `canary.weight` in the chart is
therefore a real traffic split; NGINX canary annotations would have been silently ignored.

A second `IngressRoute` matches `app.lab.test` and forwards to `orders-web`. That nginx tier serves
the dispatch console and reverse-proxies `/api/*`, `/healthz`, `/readyz`, and `/metrics` to the
`orders-api` Service. The browser therefore sees one origin, and the Go API needs no CORS rules.

## Delivery

```
push -> Gitea Actions -> orders-api :tag + orders-web :tag
                              |                    |
                              |            registry :32000
                              |            (MicroK8s addon)
                     commit both tags to orders-deploy
                              |
                      Argo CD polls (60s)
                              |
            PreSync migration Job -> orders-api rollout
                                  -> orders-web rollout (independent)
```

CI is automatic. Every CI deploy opens a promotion PR against the protected `main` of
`orders-deploy`; merging it is the approval surface. Breaking releases and contract migrations
additionally go through an explicit review or a manual Argo sync.

Argo CD's exact responsibilities, and how canaries, A/B tests, and slow rollouts work when auto-sync is
on, are described in [argocd.md](argocd.md).

## Versioning

- release tags: `vX.Y.Z` -> image `vX.Y.Z-<sha>`
- main commits: image `<sha>`, version label `0.0.0-main.<sha>`
- no `latest`; the deploy repo pins an immutable tag

## Failure domains

| Failure | Result |
|---|---|
| One VM stops | dqlite quorum holds; CNPG promotes a standby; app pod reschedules |
| Two VMs stop | control plane loses quorum; running pods continue, API writes stop |
| Host disk fails | everything is lost; Longhorn replicas share the host disk |
| Registry node stops | new image pulls may fail; running pods keep their images |

The last two are known lab limits, documented in [storage.md](storage.md).
