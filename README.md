# k8s-monitoring-lab

Local Kubernetes lab to showcase cluster operations, storage, GitOps and monitoring.

It runs on 3 Ubuntu VMs with Multipass:

- 3 MicroK8s control-plane nodes with dqlite quorum
- Go `orders-api` serving **v1** and **v2** during a breaking change
- PostgreSQL on **CloudNativePG**: 3 instances, one per node, a sync standby, failover
- **Longhorn** block storage for database volumes, 2 replicas per volume
- Live **expand/contract** migrations under load
- Local CI with **Gitea + act_runner**, images in the MicroK8s registry
- **Argo CD** GitOps with auto-sync, drift fix and rollback
- **Prometheus + Grafana** for app, web, Postgres, Longhorn and cluster metrics

## Screenshots

### Cluster health

![Cluster health: make verify, three Ready nodes, running pods, and Argo CD applications](docs/images/cluster-health.png)

Live output from the lab: `make verify` passes 24/24 checks, 3 nodes are Ready, all pods are running and Argo CD apps are healthy. `orders-db` is manual sync on purpose.

### Grafana dashboards

Captured with live API and web traffic:

| Orders API — RED and rollout | Orders Web — nginx and pods |
| :---: | :---: |
| [![Orders API Grafana dashboard](docs/images/orders-api-red.png)](docs/images/orders-api-red.png) | [![Orders Web Grafana dashboard](docs/images/orders-web.png)](docs/images/orders-web.png) |

| Orders DB — PostgreSQL (CloudNativePG) | Kubernetes cluster resources |
| :---: | :---: |
| [![Orders DB Grafana dashboard](docs/images/orders-db.png)](docs/images/orders-db.png) | [![Kubernetes cluster resources Grafana dashboard](docs/images/cluster-resources.png)](docs/images/cluster-resources.png) |

Click an image to see it full size. Panels cover request rate, errors, latency, canary split, DB pool, nginx connections, pod resources, Postgres replication and backups, and cluster CPU/memory.

## Quickstart

Host tools: Multipass, `kubectl`, `helm`, Docker, `jq`, `curl`, `git`.
`make host` checks them. CI downloads `yq` v4 inside the job container, so you don't need it on the host.

Install Multipass first (1.17+ needs a passphrase):

```bash
sudo snap install multipass
sudo multipass set local.passphrase=labpass123
multipass authenticate labpass123
```

Run from this directory:

```bash
make host          # check driver, resources, disk
make vms           # 3 CPU / 5 GB / 30 GB each; use VM_MEMORY=4G if host has ~13 GB free
make cluster       # join 3 nodes into one HA MicroK8s cluster
make addons        # dns, hostpath-storage, ingress (Traefik), registry, metrics-server
make kubeconfig    # write .kube/lab.yaml
make discover      # print VM/gateway IPs and refresh kubeconfig
make storage       # Longhorn, 2 replicas per volume
make cnpg          # CNPG operator + orders-db (3 instances)
# add <cp1-ip>:32000 to /etc/docker/daemon.json insecure-registries, restart Docker
make image         # build/push first orders-api image
make web           # build/push orders-web image
make app           # first app deploy (ServiceMonitor off)
make web-app       # first web deploy
make monitoring    # kube-prometheus-stack + Grafana
make gitea         # Gitea, act_runner, MinIO on host
make seed-gitea GITHUB_OWNER=<github-owner>  # optional: import sibling GitHub repos
make argocd        # Argo CD + Applications (after orders-deploy is ready)
make verify        # check lab status
```

Access:

| What | Where |
|---|---|
| Web console | `http://app.lab.test` (add `<cp1-ip> api.lab.test app.lab.test grafana.lab.test` to `/etc/hosts`) |
| API | `http://api.lab.test` |
| Grafana | `http://grafana.lab.test` (admin / labadmin) |
| Argo CD | `kubectl -n argocd port-forward svc/argocd-server 8080:443` |
| Gitea | `http://127.0.0.1:3000` (lab / labadmin123) |
| MinIO | `http://127.0.0.1:9003` (labadmin / labadmin12345) |

## Repositories

Three repos, locally and on GitHub:

| GitHub repository | Local directory | Local Gitea repository | What is inside |
|---|---|---|---|
| `k8s-monitoring-lab` | repo root | — | Infra scripts, monitoring values/dashboards, loadgen, docs |
| `k8s-monitoring-lab-orders-api` | `orders-api/` | `lab/orders-api` | Go app, migrations, Dockerfile, CI workflow |
| `k8s-monitoring-lab-orders-deploy` | `orders-deploy/` | `lab/orders-deploy` | Helm charts, CNPG, Longhorn values, Argo Applications |

The root `.gitignore` ignores `orders-api/` and `orders-deploy/` because each is its own Git repo with its own history and Gitea remote. If you clone only the root repo from GitHub, clone the two sibling repos into `orders-api/` and `orders-deploy/` before `make image`/`make app`. The lab itself uses local Gitea for CI and Argo CD. To seed local Gitea from GitHub:

```bash
make gitea
make seed-gitea GITHUB_OWNER=<owner>
make argocd
```

See [docs/github.md](docs/github.md) for publishing and follower steps. For the live migration and API v2 demos, see [03-migrations.md](docs/runbooks/03-migrations.md) and [04-api-v2.md](docs/runbooks/04-api-v2.md).

## Automatic vs gated

| Change | How | Gate |
|---|---|---|
| Merge -> test/build/push | Gitea Actions | automatic |
| Normal release | CI opens promotion PR; merge; Argo CD syncs | one merge |
| Drift | Argo CD self-heal | automatic |
| Breaking release | PR to `orders-deploy` | review |
| Canary weight | values change PR | review |
| Additive migration | PreSync Job | automatic |
| Contract migration | manual Argo sync + backup | manual |
| Rollback | revert PR / `argocd app rollback` | manual |

## Notes

- All VMs share one physical disk. Longhorn only simulates network block storage; it does not survive a host disk failure.
- Lab only: registry has no auth, secrets are plain YAML.
- Multipass 1.17 needs `local.passphrase`. If the image index fails, check [docs/troubleshooting.md](docs/troubleshooting.md).
- MicroK8s 1.36 ingress is Traefik, so canary uses a weighted `TraefikService`, not NGINX annotations.
- Docker Hub was slow during the build; compose uses `mirror.gcr.io` for Gitea and Chainguard for MinIO.
- `make destroy` deletes the three VMs.

## Docs

Start at [docs/README.md](docs/README.md): architecture, storage, upload/reproduce steps, demo script, runbooks and troubleshooting.
