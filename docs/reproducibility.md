# Reproducibility

Everything needed to rebuild the lab is in this repository. This page records the exact versions and the host-level gotchas that are easy to lose.

## Host baseline

| Item | Value |
|---|---|
| OS | Ubuntu 24.04 |
| CPU | 20 cores (i7-12700H) |
| RAM | 30 GiB total, ~10 GiB free during the lab |
| Disk | 48 GiB free on `/`, 148 GiB on the media mount |
| Virtualization | KVM (`/dev/kvm`), libvirt installed |
| Multipass | 1.17.2 (snap) |
| Docker | 29.10.1 with Compose v5.8.1 |
| Go / kubectl / Helm | 1.27.4 / 1.37.3 / 4.3.2 |

The repo lives on the media mount. Multipass is a snap and cannot read that path, so `infra/scripts/01-vms.sh` stages `node.yaml` into `$HOME/multipass-cloud-init.yaml` before launching.

**Memory sizing:** use **5 GiB per VM** (the default in `01-vms.sh`). With 3 GiB, cp2 reached
~2.8 GiB used and went `NotReady` with kine socket errors. With 4 GiB it still filled to
3.8 GiB, kswapd ran continuously, and memory/IO pressure left dqlite unable to keep a leader
after a cold start. 5 GiB leaves headroom for Longhorn, CNPG, Argo CD, and monitoring on the
node that also runs the registry. If the host cannot spare ~15 GiB for the VMs, use 4 GiB and
trim monitoring/Argo resources rather than 3 GiB. See
[troubleshooting](troubleshooting.md#a-node-goes-notready-with-kinesock-connection-errors) and
[runbook 07](runbooks/07-dqlite-recovery.md).

## Pinned versions

`versions.env` is the single source of truth. The Helm scripts source it, the Dockerfile defaults match it, and cloud-init pins the MicroK8s channel.

| Component | Pin |
|---|---|
| Ubuntu image | `24.04` |
| MicroK8s | `1.36/stable` (v1.36.2 at build time) |
| Ingress | MicroK8s `ingress` addon = Traefik `v3.6.13` |
| Gitea | `mirror.gcr.io/gitea/gitea:1.27.3` |
| act_runner | `mirror.gcr.io/gitea/act_runner:0.6.1` |
| MinIO | `cgr.dev/chainguard/minio:latest` (pin by digest after first pull; see below) |
| MinIO client | `cgr.dev/chainguard/minio-client:latest` |
| Go builder | `mirror.gcr.io/library/golang:1.27.5-alpine` |
| Runtime base | `mirror.gcr.io/library/alpine:3.22` |
| Web server | `mirror.gcr.io/nginxinc/nginx-unprivileged:1.27-alpine` |
| golang-migrate | `v4.20.1` |
| Argo CD chart | `10.20.9` (app v3.6.6) |
| kube-prometheus-stack | `96.2.1` |
| Longhorn | `1.13.0` |
| CloudNativePG chart | `0.30.0` (operator 1.31.0) |
| PostgreSQL image | `ghcr.io/cloudnative-pg/postgresql:19.0-system-trixie` (operator default at build time) |

Docker Hub pulls were unreliable during this build, so Gitea and act_runner use the Google
registry mirror and MinIO uses Chainguard's public OCI build. To pin MinIO by digest after the
first pull:

```bash
docker image inspect --format '{{index .RepoDigests 0}}' cgr.dev/chainguard/minio:latest
docker image inspect --format '{{index .RepoDigests 0}}' cgr.dev/chainguard/minio-client:latest
```

Put the digests in `infra/gitea/docker-compose.yml` (`image: cgr.dev/chainguard/minio@sha256:...`).

## GitHub repository layout

The public project is three sibling GitHub repos whose local directories are separate Git repositories:

- `k8s-monitoring-lab` — this root repository (infra, docs, monitoring).
- `k8s-monitoring-lab-orders-api` — `orders-api/` (Go app, migrations, CI).
- `k8s-monitoring-lab-orders-deploy` — `orders-deploy/` (Helm charts, CNPG, Longhorn, Argo).

The root `.gitignore` excludes the two subdirectories intentionally; they have their own histories and local Gitea remotes. The local lab runs CI/Argo against `lab/orders-api` and `lab/orders-deploy` in Gitea. If you follow from GitHub, clone the two sibling repos into `orders-api/` and `orders-deploy/` before running `make image`/`make app`, then use `make seed-gitea GITHUB_OWNER=<owner>` to import them into local Gitea. Full publishing and follower steps are in [github.md](github.md).

## Bootstrap from zero

```bash
# 1. Multipass (once per host)
sudo snap install multipass
sudo multipass set local.passphrase=labpass123
multipass authenticate labpass123

# 1b. If the daemon cannot fetch the image index, prefer IPv4
echo 'precedence ::ffff:0:0/96  100' | sudo tee -a /etc/gai.conf
sudo systemctl restart snap.multipass.multipassd

# 2. Cluster
make vms          # image download + 3 x cloud-init (10-40 min on a slow link)
make cluster      # join nodes; verifies 3 dqlite voters
make addons       # dns, hostpath-storage, ingress, registry, metrics-server
make kubeconfig   # .kube/lab.yaml
make discover     # prints CP1 IP, gateway IP, registry URL

# 3. Storage + database
make storage      # Longhorn 1.13.0, 2 replicas per volume
make cnpg         # CNPG operator + 3-instance orders-db

# 4. First image and app
# add the CP1 IP:32000 registry to /etc/docker/daemon.json first
make image        # builds/pushes v1.0.0
make app          # first deploy (ServiceMonitor disabled)

# 5. Observability
make monitoring   # Prometheus + Grafana + app dashboard ConfigMap

# 6. CI/CD
# no .env needed: make gitea generates the runner token and GITEA_TOKEN
make gitea        # Gitea, act_runner, MinIO; creates lab user and repos
# If you are following this lab from its public GitHub repos:
make seed-gitea GITHUB_OWNER=<github-owner>   # imports the two sibling repos into local Gitea
# Otherwise push orders-api and orders-deploy to local Gitea as shown in
# docs/runbooks/02-ci-cd.md, then re-run make gitea to protect main.
make argocd       # Argo CD + Applications

# 7. Checks
make lint         # scripts, dashboard JSON, go vet/test, helm lint/template
make verify       # read-only acceptance; nonzero exit on failure
```

`make status` prints nodes, app pods, the CNPG cluster, and Argo applications.

Expected wall-clock times on a healthy link:

| Phase | Time |
|---|---|
| Ubuntu image download | 2-20 min |
| Three VMs + cloud-init | 5-15 min |
| MicroK8s join | 2-5 min |
| Longhorn install | 3-6 min |
| CNPG cluster healthy | 3-8 min |
| kube-prometheus-stack | 5-10 min |
| Argo CD install | 2-5 min |

## Ingress is Traefik, not NGINX

MicroK8s 1.36's `ingress` addon deploys **Traefik v3.6.13**. The app chart therefore uses
`traefik.io/v1alpha1` `IngressRoute` and `TraefikService`, not NGINX canary annotations. The
weighted service is what splits stable and canary traffic.

If you change the MicroK8s channel, check what the addon installed:

```bash
kubectl -n ingress get daemonset -o wide
kubectl get ingressclass
kubectl get crd | grep traefik
```

If a future addon returns to ingress-nginx, the chart's ingress templates need to change back.
This is a real example of why the lab pins the MicroK8s channel.

## Stopping and resuming

`multipass stop k8s-cp1 k8s-cp2 k8s-cp3` is a supported pause, not a rebuild. When you start them again, start
the same three VMs, wait for MicroK8s, run `make discover` in case the NAT addresses changed, and
check CNPG/Longhorn before sending traffic. The full sequence, including the Argo/Gitea URL
refresh, is in [runbooks/06-restart.md](runbooks/06-restart.md).

## Rebuild and teardown

```bash
make destroy   # multipass delete --purge k8s-cp1..3
```

The repo is the source of truth. Re-running `make vms` after destroy recreates the same cluster; Gitea/MinIO volumes are separate Docker volumes and persist unless removed:

```bash
docker compose -f infra/gitea/docker-compose.yml down -v
```

## What is intentionally lab-only

- Registry is unauthenticated.
- Secrets are plain YAML.
- One physical host backs all Longhorn replicas.
- Single Postgres primary per CNPG cluster.
- No TLS on ingress.
- No backup of Gitea/MinIO volumes beyond Docker volumes.

These are documented in [architecture.md](architecture.md) and [storage.md](storage.md). Keep them visible when presenting; they show you understand the gap between a lab and production.

## Updating versions

1. Edit `versions.env`.
2. Update the matching cloud-init channel or Dockerfile default if the component is not templated.
3. Re-run the install script for that component (`make storage`, `make cnpg`, `make argocd`, `make monitoring`).
4. Run `make verify` and the demo script.
