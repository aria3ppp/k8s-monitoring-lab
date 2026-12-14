# Troubleshooting

Errors are grouped by layer, with the exact fix used while building this lab.

## Multipass

### `not authenticated with the Multipass service`

Multipass 1.17+ requires a local passphrase:

```bash
sudo multipass set local.passphrase=labpass123
multipass authenticate labpass123
multipass list
```

Run `multipass authenticate` again after a daemon restart if the client token is lost.

### `cannot connect to the multipass socket`

Usually transient while the daemon restarts (for example right after setting the passphrase or restarting the snap). Retry:

```bash
snap services multipass
multipass authenticate labpass123
multipass list
```

### `multipass find` / image download fails, but `curl` works

The daemon prefers IPv6; this host has an IPv6 address but no working default route. Prefer IPv4:

```bash
sudo cp -n /etc/gai.conf /etc/gai.conf.bak
echo 'precedence ::ffff:0:0/96  100' | sudo tee -a /etc/gai.conf
sudo systemctl restart snap.multipass.multipassd
multipass authenticate labpass123
multipass find 24.04
```

### `Could not load cloud-init configuration: bad file: /media/...`

The repo is on the media mount and the Multipass snap cannot read it. `01-vms.sh` stages the file in `$HOME`:

```text
$HOME/multipass-cloud-init.yaml
```

If you launch manually, copy it there first.

### `set failed: Unrecognized settings key: 'local.data-path'`

Multipass 1.17.2 does not expose a storage-path setting. Keep the default data path on `/` (48 GiB free was enough for three sparse 30 GiB disks) and monitor:

```bash
df -h /
multipass list
```

If disk gets tight, reduce Prometheus retention/PVC and the registry size, prune unused Docker images, or destroy and recreate the VMs with smaller disks.

### Join token expired

Tokens are short-lived and single-use. Generate per node:

```bash
multipass exec k8s-cp1 -- sudo microk8s add-node
```

### `microk8s status` does not show `high-availability: yes`

HA needs **three full control-plane members** (join without `--worker`). Check:

```bash
multipass exec k8s-cp1 -- sudo microk8s status
multipass exec k8s-cp1 -- sudo microk8s kubectl get nodes -o wide
```

On clusters upgraded from older MicroK8s versions, the upgrade path may need `microk8s enable ha-cluster`; a freshly installed 1.36 cluster forms HA automatically.

## Registry and images

### `docker push` is denied / `server gave HTTP response to HTTPS client`

The MicroK8s registry is plain HTTP. Add it to the existing daemon config
(do not overwrite the whole file) and restart Docker:

```bash
sudo cp /etc/docker/daemon.json /etc/docker/daemon.json.bak
sudo jq '. + {"insecure-registries": ((."insecure-registries" // []) + ["<cp1-ip>:32000"] | unique)}' \
  /etc/docker/daemon.json | sudo tee /tmp/daemon.json >/dev/null
sudo mv /tmp/daemon.json /etc/docker/daemon.json
sudo systemctl restart docker
```

Then push to `<cp1-ip>:32000/lab/orders-api:<tag>`.

### Docker Hub pulls fail with `502 Bad Gateway` or `unauthorized`

A dead `registry-mirrors` entry in `/etc/docker/daemon.json` makes every
`docker.io` pull fail even when `curl https://registry-1.docker.io/v2/` works.
Remove the mirror and restart Docker:

```bash
sudo jq 'del(."registry-mirrors")' /etc/docker/daemon.json \
  | sudo tee /tmp/daemon.json >/dev/null
sudo mv /tmp/daemon.json /etc/docker/daemon.json
sudo systemctl restart docker
```

If a specific image is still denied, pull it through `mirror.gcr.io` (Gitea and
the Go build images work there) or use Chainguard's public MinIO build as the
compose file does.

### Pods cannot pull `localhost:32000/...`

MicroK8s configures containerd to map `localhost:32000` to the in-cluster registry. Keep manifests on `localhost:32000`, not the VM IP. If a pull fails, check the registry pod and its PVC:

```bash
kubectl -n container-registry get pods,pvc
kubectl -n container-registry logs deploy/registry
```

### Registry disappears after a node loss

The registry Deployment uses a hostPath PVC pinned to one node. Running pods keep their images; new pulls may fail until that node returns. This is a documented lab limitation.

## Longhorn

### Longhorn pods CrashLoop or volumes never attach

Longhorn needs iSCSI on every node:

```bash
multipass exec k8s-cp1 -- systemctl status iscsid
multipass exec k8s-cp1 -- lsmod | grep iscsi_tcp
multipass exec k8s-cp1 -- iscsiadm --version
```

Install `open-iscsi`, enable `iscsid`, load `iscsi_tcp`, and disable `multipathd` if it claims devices. Cloud-init does this for all three VMs.

### `longhorn-driver-deployer` fatal: failed to get arg root-dir

Seen on MicroK8s 1.36. Longhorn looks for a process named `kubelet` to discover the kubelet root
directory, but MicroK8s runs `/snap/microk8s/.../kubelite` under snap confinement. The deployer
crash-loops with:

```text
failed to get arg root-dir. Need to specify "--kubelet-root-dir"
```

MicroK8s's kubelet root is `/var/snap/microk8s/common/var/lib/kubelet` (`/var/lib/kubelet` is a
symlink to it; `/var/snap/microk8s/current/args/kubelet` sets `--root-dir`). Set it explicitly in
`orders-deploy/storage/longhorn-values.yaml`:

```yaml
csi:
  kubeletRootDir: /var/snap/microk8s/common/var/lib/kubelet
```

Then rerun `make storage` (or `helm upgrade longhorn longhorn/longhorn -n longhorn-system -f ...`).
The deployer should create the CSI DaemonSet and the `longhorn` StorageClass.

### A volume is `degraded` after a node loss

Expected with two replicas: one replica is on the lost node. The volume stays available while the surviving replica is healthy; it returns to `healthy` when the node rejoins or Longhorn rebuilds.

### Cannot schedule a new PVC

Check Longhorn settings and disk pressure:

```bash
kubectl -n longhorn-system get nodes.longhorn.io
kubectl -n longhorn-system get settings default-replica-count
kubectl get pvc -A
```

The lab uses two replicas and 30 GiB VM disks; three replicas do not fit.

## CloudNativePG

### Cluster stuck in `Setting up primary` / pods Pending

```bash
kubectl -n cnpg-system logs deploy/cnpg-cloudnative-pg
kubectl -n orders describe cluster orders-db
kubectl -n orders get pods,pvc -o wide
```

Common causes: the `longhorn` StorageClass missing, anti-affinity unsatisfiable (fewer than three schedulable nodes), or insufficient memory. The CNPG resources are intentionally small (256-512 Mi limits).

### `orders-db-rw` points at the wrong instance

That service is managed by CNPG. Check the cluster role:

```bash
kubectl -n orders get pods -L cnpg.io/instanceRole
kubectl -n orders get endpoints orders-db-rw
```

Do not edit the service by hand; the operator reconciles it.

### Backups fail

Check MinIO reachability from a pod and the endpoint IP:

```bash
kubectl -n orders get endpoints minio
kubectl -n orders run nettest --rm -it --image=busybox --restart=Never -- \
  wget -qO- http://minio.orders.svc:9000/minio/health/live
```

The Endpoints object must contain the Multipass bridge gateway IP, not the host's WiFi IP. Re-run:

```bash
make discover
```

Also confirm the `postgres-backups` bucket and credentials:

```bash
docker run --rm --network lab-ci_default \
  -e MC_HOST_local=http://labadmin:labadmin12345@minio:9000 \
  cgr.dev/chainguard/minio-client:latest ls local
```

### Migration Job fails during a failover

Expected: the advisory lock and the connection die with the old primary. The Argo sync stops and the old app keeps serving. Wait for the cluster to report healthy, then re-run the sync. Do not combine a failover drill with a migration.

## Argo CD

### Application is `Unknown` / `ComparisonError`

- Is `orders-deploy` pushed to Gitea on `main`?
- Does the repository Secret URL match the Application `repoURL` exactly?
- Does the Application contain `GITEA_GATEWAY` instead of an IP?

Regenerate the URL and secret:

```bash
make discover
kubectl -n argocd get secret gitea-repo -o jsonpath='{.data.url}' | base64 -d
```

### Sync fails with `no matches for kind "ServiceMonitor"`

Install `kube-prometheus-stack` before enabling the ServiceMonitor, or deploy the app once with:

```bash
helm upgrade --install orders ./orders-deploy/charts/orders-api -n orders \
  --set serviceMonitor.enabled=false
```

Then upgrade with `serviceMonitor.enabled=true` after monitoring is installed.

### The Orders API dashboard is missing from Grafana

If monitoring was interrupted before its last step, the stock dashboards exist but
`orders-api-dashboard` does not. Re-run the install (Helm is idempotent) and check:

```bash
make monitoring
kubectl -n monitoring get configmap orders-api-dashboard
```

Grafana's sidecar picks up ConfigMaps labeled `grafana_dashboard=1`; it may take a few seconds
to appear in the UI. The dashboard JSON has no data until the app ServiceMonitor exists.

### `argocd-server` is CrashLoopBackOff right after install

The server logs `serving on port 8080 ... tls: true`, but the chart's liveness/readiness probes
use HTTP GET on that port. Kubelet gets connection refused/timeouts and restarts the container.
Either set the server to insecure (fine behind this lab's non-TLS ingress/port-forward):

```yaml
configs:
  params:
    server.insecure: "true"
```

or give the probes `scheme: HTTPS`. Longer probe timeouts do **not** fix the scheme mismatch.

### Drift keeps reappearing

`selfHeal: true` is on purpose for the app. If you are experimenting, use a separate branch or disable auto-sync in the Application.

### Argo CD UI is not reachable

It is a ClusterIP service:

```bash
kubectl -n argocd port-forward svc/argocd-server 8080:443
# https://localhost:8080
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
```

## Ingress and app

### 404 from the ingress controller

MicroK8s 1.36 installs Traefik, and the chart routes through an `IngressRoute` on
the `web` entrypoint. A 404 usually means the host/path or entrypoint does not match:

```bash
kubectl get ingressclass
kubectl -n ingress get pods
kubectl -n orders get ingressroute orders-api -o yaml
```

The Traefik DaemonSet binds host ports 80/443, so no LoadBalancer IP is needed.

### `api.lab.test` does not resolve

Map it to the cp1 IP:

```bash
CP1=$(multipass info k8s-cp1 --format json | jq -r '.info["k8s-cp1"].ipv4[0]')
echo "$CP1 api.lab.test app.lab.test grafana.lab.test" | sudo tee -a /etc/hosts
```

Without `/etc/hosts`, use `curl -H 'Host: api.lab.test' http://$CP1/...`.

### v2 returns 404

This is expected on a v1.x image. The router registers `/api/v2` only when the build version's
major is at least 2, so a v1.0.0 deployment is v1-only on purpose. Check the deployed tag:

```bash
kubectl -n orders get deploy orders-api -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
```

Build or deploy a 2.x tag to expose v2:

```bash
make image APP_TAG=v2.0.0
```

A 2.x binary serves both `/api/v1` and `/api/v2`; there is no separate v2 deployment. If a 2.x
image still returns 404, confirm the build used `VERSION=v2.0.0` (the `-X main.version` ldflag)
and that the deploy repo/Argo app points at that tag.

### `kubectl` certificate error after a VM restart

The VM IP changed. Regenerate the kubeconfig:

```bash
make kubeconfig
make discover
```

Also update the Docker insecure registry, `/etc/hosts`, and the Gitea/Argo URLs if the IP
changed. The full stop/start sequence is in
[runbooks/06-restart.md](runbooks/06-restart.md).

## CI

### Runner is offline

```bash
docker compose -f infra/gitea/docker-compose.yml ps
docker logs lab-runner --tail=100
docker exec -u git lab-gitea gitea actions generate-runner-token
```

Re-create `infra/gitea/.env`, then restart the runner:

```bash
docker compose -f infra/gitea/docker-compose.yml up -d runner
```

### `docker: command not found` or permission denied inside a job

The build job uses `catthehacker/ubuntu:act-latest` with the host Docker socket mounted. Confirm the workflow has:

```yaml
container:
  options: --volume /var/run/docker.sock:/var/run/docker.sock
```

and the runner config has `valid_volumes: [/var/run/docker.sock]`.

### Pipeline passes but the deploy repo is not updated

Check the `orders-api` repository variables and secret in Gitea:

```text
REGISTRY           = <cp1-ip>:32000
DEPLOY_REPO        = http://<gateway-ip>:3000/lab/orders-deploy.git
DEPLOY_REPO_TOKEN  = <GITEA_TOKEN>
```

The workflow skips the bump on pull requests and when the image tag did not change.

## Host resources

### A node goes `NotReady` with `kine.sock` connection errors

Symptom on a 3 GiB VM after Argo CD/monitoring are added:

```text
kubelet ... kine.sock: use of closed network connection
Node k8s-cp2 status is now: NodeNotReady
```

The VM is out of memory, not necessarily crashed. Check:

```bash
multipass info k8s-cp2
multipass exec k8s-cp2 -- free -h
multipass exec k8s-cp2 -- uptime
```

If available memory is near zero and load is high, give that node headroom. Multipass can resize a
stopped instance:

```bash
multipass stop k8s-cp2
multipass set local.k8s-cp2.memory=5G
multipass start k8s-cp2
```

Quorum stays with cp1 and cp3 while cp2 is down. Alternatively, scale down Argo CD or monitoring
until the node recovers. If after a cold start `microk8s status` reports
`high-availability: no` with `datastore master nodes: none` and the dqlite log shows
`no known leader` / `database is locked`, the raft state is wedged — use
[runbook 07](runbooks/07-dqlite-recovery.md) rather than repeated restarts.

After the node returns, confirm the registry endpoint is populated before retrying CI:

```bash
kubectl get nodes
kubectl -n container-registry get endpointslices
```

A `NotReady` node removes its pods from Service endpoints, so a registry pod on that node makes
image pushes fail even though the registry container itself is still running.

### After a full-cluster stop, a returning node still shows `Unknown` pods

When all three VMs stop at once, dqlite loses quorum, so kubelets cannot post status and the API
stops serving. After the VMs return, the node can report `Ready` while pods from the previous
boot remain `Unknown` or `Terminating` and are never replaced:

```text
longhorn-manager-5gmnf          0/2   Unknown   k8s-cp2
longhorn-csi-plugin-xgnlf       0/3   Unknown   k8s-cp2
orders-db-2                     0/1   Unknown   k8s-cp2
```

That leaves Longhorn's CSI driver unregistered on the node (`driver.longhorn.io not found`), so
PVCs on it cannot attach, CNPG cannot start instances, and the app stays unready with 503s. Check
whether the node is actually staying up before touching pods:

```bash
kubectl get nodes
kubectl get node k8s-cp2 -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}{" "}{.status.conditions[?(@.type=="Ready")].lastHeartbeatTime}{"\n"}'
```

If the heartbeat is advancing and the node is Ready, delete the stale pods; their DaemonSets,
StatefulSets, and the CNPG operator recreate them:

```bash
kubectl -n longhorn-system delete pod -l app=longhorn-manager --field-selector spec.nodeName=k8s-cp2
kubectl -n longhorn-system delete pod -l app=csi-plugin --field-selector spec.nodeName=k8s-cp2
kubectl -n orders delete pod orders-db-2
```

If the heartbeat stops again within minutes, the VM is still failing (usually memory); fix that
first instead of deleting pods repeatedly.

### Host free RAM below 1.5 GiB / OOM kills

Stop one VM or trim monitoring:

```bash
multipass stop k8s-cp3
kubectl -n monitoring scale deploy kube-prometheus-stack-grafana --replicas=0
kubectl -n monitoring scale statefulset prometheus-kube-prometheus-stack-prometheus --replicas=0
```

Longhorn + CNPG + three control planes is the tightest combination. The plan's fallback is to switch CNPG `storage.storageClass` to `microk8s-hostpath` and re-apply the database Application.

### Disk pressure on `/`

```bash
df -h /
docker system df
multipass list
```

Do not delete `/var/snap/multipass` manually. Use `multipass delete --purge` for VMs you no longer need, and reduce the registry/Prometheus PVCs before adding more Longhorn replicas.
