# Runbook 00 — bootstrap

From a clean host to a running app. Stop at each **Checkpoint** and verify before continuing.

## 0. Host prerequisites

- Ubuntu 24.04, KVM available, ~10 GiB free RAM, 48 GiB free on `/`.
- Docker, Go, kubectl, Helm, jq, git.
- If you cloned only the root repo from GitHub, clone the two sibling repos into the ignored directories before step 8:
  `git clone https://github.com/<owner>/k8s-monitoring-lab-orders-api.git orders-api` and
  `git clone https://github.com/<owner>/k8s-monitoring-lab-orders-deploy.git orders-deploy`.
  See [../github.md](../github.md).

## 1. Multipass

```bash
sudo snap install multipass
sudo multipass set local.passphrase=labpass123
multipass authenticate labpass123
multipass version
```

If `multipass find 24.04` cannot download the index while `curl -4` works:

```bash
echo 'precedence ::ffff:0:0/96  100' | sudo tee -a /etc/gai.conf
sudo systemctl restart snap.multipass.multipassd
multipass authenticate labpass123
```

**Checkpoint:** `multipass find 24.04` lists the image.

## 2. VMs

```bash
make host
make vms
```

`01-vms.sh` stages cloud-init in `$HOME` because the repo may be on a media mount the snap cannot read. It launches:

| Name | CPU | RAM | Disk |
|---|---|---|---|
| k8s-cp1 | 3 | 5G | 30G |
| k8s-cp2 | 3 | 5G | 30G |
| k8s-cp3 | 3 | 5G | 30G |

Cloud-init installs MicroK8s 1.36, `open-iscsi`, disables swap and `multipathd`, and configures kernel modules.

**Checkpoint:** `multipass list` shows three `Running` VMs; `multipass exec k8s-cp1 -- cloud-init status` eventually reports `done`.

## 3. Cluster

```bash
make cluster
```

This generates a join token on cp1 and joins cp2 and cp3 **without `--worker`**, so all three are dqlite voters.

**Checkpoint:**

```bash
multipass exec k8s-cp1 -- sudo microk8s status
multipass exec k8s-cp1 -- sudo microk8s kubectl get nodes -o wide
```

Expected: `high-availability: yes`, three datastore voters, three `Ready` nodes.

## 4. Addons and kubeconfig

```bash
make addons
make kubeconfig
export KUBECONFIG=$PWD/.kube/lab.yaml
make discover
```

Addons: `dns`, `hostpath-storage`, `ingress` (Traefik), `registry --size 20Gi`, `metrics-server`.
MicroK8s 1.36 rejects a registry volume smaller than 20Gi.

**Checkpoint:** `kubectl get pods -A`, `kubectl get sc`, `kubectl top nodes`.

## 5. Registry access from the host

```bash
CP1=$(multipass info k8s-cp1 --format json | jq -r '.info["k8s-cp1"].ipv4[0]')
sudo tee /etc/docker/daemon.json <<EOF
{"insecure-registries": ["$CP1:32000"]}
EOF
sudo systemctl restart docker
```

**Checkpoint:** build and push any tiny image, e.g. `docker pull busybox && docker tag busybox $CP1:32000/lab/busybox:test && docker push $CP1:32000/lab/busybox:test`.

## 6. Storage

```bash
make storage
```

**Checkpoint:**

```bash
kubectl get storageclass
kubectl -n longhorn-system get pods
kubectl -n longhorn-system get volumes.longhorn.io
```

Expected: `longhorn` exists but is not default; all Longhorn pods Running; no failed volumes.

## 7. Database

```bash
make cnpg
```

This installs the operator, then applies the namespace, MinIO endpoint, `orders-db` Cluster, and daily backup. `discover.sh` patches the MinIO endpoint with the VM→host gateway IP.

**Checkpoint:**

```bash
kubectl -n orders get cluster orders-db
kubectl -n orders get pods -o wide
kubectl -n orders get pvc
```

Expected: `Cluster in healthy state`; three Postgres pods, one per node; three 5 Gi Longhorn PVCs.

## 8. First images, app, and web console

```bash
make image          # builds/pushes v1.0.0 to <cp1-ip>:32000
make web            # builds/pushes the orders-web image
make app            # first Helm deploy, ServiceMonitor disabled
make web-app        # first web console deploy
```

**Checkpoint:**

```bash
kubectl -n orders get deploy,pods -o wide
kubectl -n orders get jobs
curl -s -H 'Host: api.lab.test' http://$CP1/healthz
curl -s -H 'Host: app.lab.test' http://$CP1/web-healthz
curl -s -H 'Host: app.lab.test' http://$CP1/api/v1/orders >/dev/null && echo "web proxy OK"
```

Expected: 3/3 API pods and 2/2 web pods, one per node where possible; migration Job completed;
health OK; the web tier proxies the API. Add `api.lab.test app.lab.test grafana.lab.test` to
`/etc/hosts` pointing at the cp1 IP for browser access.

## 9. Monitoring

```bash
make monitoring
```

**Checkpoint:** `kubectl -n monitoring get pods`; open `http://grafana.lab.test` (add the cp1 IP to `/etc/hosts`) and find the "Orders API — RED and rollout" dashboard.

Then enable the ServiceMonitor:

```bash
helm upgrade --install orders ./orders-deploy/charts/orders-api -n orders \
  --set image.tag=v1.0.0 --set serviceMonitor.enabled=true
```

## 10. CI and GitOps

```bash
make gitea
# Following from GitHub? import the two sibling GitHub repos into local Gitea:
make seed-gitea GITHUB_OWNER=<github-owner>
make argocd
```

If you are not importing from GitHub, follow [02-ci-cd.md](02-ci-cd.md) to push `orders-api` and `orders-deploy` to local Gitea and set the Gitea variables/secrets before expecting Argo to sync. See [../github.md](../github.md) for the three GitHub repository names and publishing instructions.

**Checkpoint:** `make verify` reports the cluster and app checks; Argo applications become `Synced/Healthy` after the deploy repo is seeded/pushed.

## Next

- [01-storage-cnpg.md](01-storage-cnpg.md)
- [02-ci-cd.md](02-ci-cd.md)
- [03-migrations.md](03-migrations.md)
- [04-api-v2.md](04-api-v2.md)
- [05-drills.md](05-drills.md)
