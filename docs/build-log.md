# Build log

What actually happened during this build, kept separate from the idealized runbook. Useful for
reproducing the lab because the failures are part of the procedure.

## 2026-12-13 — Host preparation

- Host: Ubuntu 24.04, 20 CPUs, ~30 GB RAM. At build time ~10 GB was available and `/` had ~48 GB
  free; the media mount had ~148 GB.
- `multipass` installed from snap (1.17.2). The install took roughly ten minutes.
- `sudo multipass set local.driver=qemu` applied. `local.data-path` **does not exist** in 1.17.2
  (`error: The following settings are not recognized`), so VM disks stayed on `/`. The plan's
  fallback was used; keep an eye on `df -h /`.
- Multipass requires authentication in this version:
  `sudo multipass set local.passphrase=labpass123` then `multipass authenticate labpass123`.
  Transient "cannot connect to the multipass socket" errors cleared on retry.
- `multipass find` failed while `curl` worked: the daemon preferred IPv6 and the host had no
  working IPv6 route. Fixed by appending `precedence ::ffff:0:0/96 100` to `/etc/gai.conf` and
  restarting `snap.multipass.multipassd`.

## 2026-12-13 — Cloud-init staging

- Multipass could not read the repo from the media mount:
  `launch failed: cloud-init file /media/... is invalid: bad file`.
- Fix: `01-vms.sh` copies `infra/cloud-init/node.yaml` to `$HOME/multipass-cloud-init.yaml` and
  launches with that path. This is now permanent in the script.

## 2026-12-13 — VM launch

- Three VMs launched: `k8s-cp1`, `k8s-cp2`, `k8s-cp3`, each 3 CPU / 3 GB / 30 GB. (Later raised
  to 5 GB each after memory pressure caused a dqlite quorum loss; see the recovery entry below.)
- The first node finished cloud-init (MicroK8s installed) before the other two; the script waits
  on each VM's cloud-init status in turn, so the total launch time is dominated by three serial
  snap installs.
- Observed addresses (dynamic, do not hard-code): cp1 `10.97.0.172` / host-facing `10.1.71.64`,
  cp2 `10.97.0.76`, cp3 `10.97.0.46`.
- Disk note: Multipass 1.17.2 has no `local.data-path`, so the 30 GiB sparse VM disks live on
  `/`. After the three VMs and images, `/` had ~28 GiB free (94% used). The sparse disks report
  ~5-8 GiB actual each. Watch `df -h /` during Longhorn/CNPG/monitoring; if it gets below a few
  GiB, reduce Prometheus retention or move Multipass storage on a fresh rebuild.

## 2026-12-13 — Cluster join

- `02-cluster.sh` generated a fresh join token before each join and joined cp2 and cp3 **without**
  `--worker`.
- Result:
  - `kubectl get nodes`: cp1, cp2, cp3 all `Ready`, `v1.36.2`, roles `<none>` (MicroK8s does not
    label control-plane nodes, but all three are datastore voters).
  - `microk8s status`: `high-availability: yes`; masters
    `10.97.0.172:19001`, `10.97.0.76:19001`, `10.97.0.46:19001`; no standby voters.
  - Addons at this point: `dns`, `ha-cluster`, `helm`, `helm3` only.

## 2026-12-13 — Addons and the Traefik surprise

- Enabled one at a time: `dns`, `hostpath-storage`, `ingress`, `registry --size 20Gi`,
  `metrics-server`. All reported enabled; ingress DaemonSet has one pod per node.
- The `ingress` addon in MicroK8s 1.36.2 is **Traefik v3.6.13**, not ingress-nginx. It exposes
  IngressClasses `public` (default), `nginx`, and `traefik`, all backed by
  `traefik.io/ingress-controller`. It also installs the `traefik.io/v1alpha1` CRDs.
- Consequence: the chart's original `nginx.ingress.kubernetes.io/canary*` annotations would have
  been silently ignored. Replaced the NGINX Ingress templates with:
  - `IngressRoute` for `api.lab.test` on entrypoint `web`;
  - `TraefikService` with weighted stable/canary services (stable 100 when canary is off,
    90/10 at weight 10, and so on).
- The registry addon refused a 5 Gi volume in this version; `03-addons.sh` uses 20 Gi. The PVC is
  sparsely used, but it is a larger *request* than the original plan.
- `make kubeconfig` produced `.kube/lab.yaml`; `discover.sh` rewrote its server address to the
  current cp1 IP.

## 2026-12-13 — Longhorn: kubelet root detection

- First `make storage` run left `longhorn-driver-deployer` in `Error` with:
  `failed to get arg root-dir. Need to specify "--kubelet-root-dir"`.
- Cause: Longhorn inspects processes named `kubelet` or `k3s` to find the kubelet root. MicroK8s
  runs a snap-confined `kubelite` instead, so detection fails.
- Confirmed root: `/var/snap/microk8s/current/args/kubelet` contains
  `--root-dir=${SNAP_COMMON}/var/lib/kubelet`; `/var/lib/kubelet` is a symlink to
  `/var/snap/microk8s/common/var/lib/kubelet`.
- Fix: `csi.kubeletRootDir: /var/snap/microk8s/common/var/lib/kubelet` in
  `orders-deploy/storage/longhorn-values.yaml`. The chart renders this as `KUBELET_ROOT_DIR`.
- The live deployment was patched with the same env to unblock the in-flight Helm wait; the
  deployer then created the CSI driver, attacher, provisioner, resizer, snapshotter, and
  `longhorn-csi-plugin` DaemonSet.
- Image pulls were slow (3-4 minutes for a ~40 MB layer) and one `longhorn-instance-manager`
  pull failed with a Docker Hub HTML error before retrying. This is network/registry latency,
  not a configuration error.
- End state of this phase: 29 Longhorn pods Running, `longhorn` and `longhorn-static`
  StorageClasses present, `longhorn` not default, no volumes yet (CNPG has not created them).

## 2026-12-13 — CloudNativePG

- `make cnpg` installed the operator chart `0.30.0` (operator `1.31.0`) and applied the `orders`
  namespace, MinIO credentials, rendered MinIO endpoint, `orders-db` Cluster, and daily backup.
- The operator defaulted to PostgreSQL `19.0-system-trixie` (not 16/17 as the plan guessed).
- Instances were created one at a time as each image pull finished:
  `orders-db-1` on cp2, `orders-db-2` on cp3, `orders-db-3` on cp1. Each has a 5 Gi `longhorn`
  PVC, and all three Longhorn volumes report `healthy`.
- `orders-db-1` became primary and the cluster reached `Cluster in healthy state` with
  `3/3` ready after roughly 10 minutes, dominated by image pulls (the Postgres image is ~279 MB).
- `orders-db-app` Secret contains the expected `uri` key pointing at
  `orders-db-rw.orders:5432/orders`.

## 2026-12-13 — API version gate

- First app deploy worked (3/3 pods, migration Job Completed), but the v1.0.0 image also served
  `/api/v2` because the router always registered both route sets. That made the "2.0.0 adds v2"
  story false.
- Fix: `internal/api/api.go` now registers `/api/v2` only when the build version's major is >= 2
  (`Version` comes from the `-X main.version` ldflag). The v1 `Deprecation`/`Sunset`/`Link`
  headers are gated the same way, so a v1.x build is not deprecated before v2 exists.
- Tests: `TestV1ReleaseHidesV2` asserts a v1.0.0 router returns 404 for `/api/v2` and no
  deprecation header; the existing v2 tests use a v2.0.0 router. `go test ./...` and `go vet`
  pass.
- Rebuilt the v1.0.0 image with `make image APP_TAG=v1.0.0`, removed the cached tag from each
  node's containerd, and restarted the Deployment. The rollout completed successfully.
- The VMs were stopped overnight after this; verification of the 404 after restart is pending.

## 2026-12-13 — Overnight stop and cold restart

- The VMs were stopped with `multipass stop k8s-cp1 k8s-cp2 k8s-cp3` and started again the next
  day. Multipass kept the same NAT addresses this time.
- After restart: all three nodes `Ready`; MicroK8s HA still reported; Longhorn reattached all
  three CNPG volumes (`healthy`); CloudNativePG recreated the three instances and returned to
  `Cluster in healthy state` with `3/3` ready. The primary moved to `orders-db-1` on cp1.
- `orders-api` rolled out 3/3 on `localhost:32000/lab/orders-api:v1.0.0`. Through Traefik:
  `GET /healthz` 200, `GET /api/v1/orders` 200, `GET /api/v2/orders` 404, and v1 has no
  `Deprecation`/`Sunset`/`Link` headers. The major-version gate works after a cold start.
- Placement caveat: the three app pods landed 2 on cp1, 1 on cp3, 0 on cp2. The chart uses a
  soft topology spread (`ScheduleAnyway`) and Kubernetes does not rebalance running pods after a
  node rejoins. Deleting one cp1 pod lets the replacement spread to cp2.
- Monitoring pods came back, but the interrupted install left no `orders-api` ServiceMonitor and
  no `orders-api-dashboard` ConfigMap. `make monitoring` (or the Argo app once synced) needs to
  recreate them.
- Host Docker came back with Gitea and MinIO (`restart: unless-stopped`); act_runner was not
  running and `infra/gitea/.env` was absent, so `make gitea` needs a rerun to generate a runner
  token and start the runner.

## 2026-12-13 — Morning re-verification

- Cluster/API still good: 3/3 nodes Ready, CNPG 3/3 healthy, app 3/3 on v1.0.0,
  `/api/v1/orders` 200, `/api/v2/orders` 404, no deprecation headers.
- Gitea and MinIO came back; `infra/gitea/.env` now exists and act_runner registered
  successfully (`lab-runner`, labels `ubuntu-latest`, `ubuntu-24.04`, `ubuntu-22.04`).
- Gitea repositories `lab/orders-api` and `lab/orders-deploy` exist but are still empty, so no CI
  run has happened yet.
- Argo CD is not installed (no `argocd` namespace/CRDs).
- The `orders-api` ServiceMonitor was still missing, but the `orders-api-dashboard` ConfigMap was
  recreated and Grafana serves the ingress (302 to login). The ConfigMap contains the 9-panel
  dashboard.
- App placement is still 2 on cp1, 1 on cp3, 0 on cp2 until a pod is recycled.
- `make verify` at this point: **18 passed, 0 failed**. Argo CD is reported as not installed,
  and the v2 404 is reported as expected until the 2.0.0 release.
- First CI attempt exposed a runner-image problem: `actions/checkout` needs Node, which the
  `mirror.gcr.io/library/golang:1.27.5` test container does not provide. The fix is to run the
  test job in an image that has both Node and Go (the act-latest runner image, or an explicit Go
  install step) rather than the plain golang image.
- Argo CD was then installed; the namespace and `applications.argoproj.io` CRD appeared while its
  pods were still pulling images.
- Memory incident: `k8s-cp2` reached 2.8 GiB used of 2.9 GiB with ~141 MiB available and load 13.
  Kubelet stayed active but logged `kine.sock: use of closed network connection` and stopped
  posting node status at 18:07, so the node went `NotReady`. The registry pod runs on cp2; when
  the node became NotReady its Ready condition went false, the Service lost its endpoint, and
  host pushes plus the running CI job stalled. Argo pods assigned to cp2 were stuck too.
  cp1 and cp3 were also tight (~500 MiB available), but cp2 was worst because it also hosted the
  registry. This is the 3 GiB-per-VM budget boundary the plan warned about.
- cp2 was resized to 4 GiB (3.8 GiB visible) and restarted; it rejoined as Ready, the registry pod
  became Ready again, and the EndpointSlice repopulated.
- Argo CD's server then crash-looped on its own: liveness/readiness probes issue HTTP GETs on port
  8080, but the server starts with `tls: true`, so kubelet sees connection refused/timeouts and
  restarts it. The fix is either `configs.params."server.insecure": "true"` (HTTP behind the lab's
  non-TLS ingress/port-forward) or probes with `scheme: HTTPS`. Longer probe timeouts alone do not
  fix the scheme mismatch.
- CI then succeeded (run 3). Registry gained `lab/orders-api:98a1fd8`; `orders-deploy` was bumped
  from `v1.0.0` to `98a1fd8`. Argo Applications `orders-api` and `orders-db` were created, and the
  `orders-api` ServiceMonitor appeared.
- Argo's first app sync created the PreSync migration Job, which completed, but the sync then hit
  a repo-server service timeout while cp3 was being restarted for a memory resize. The API was
  briefly unavailable during that resize, so verification paused until cp3 rejoined.
- After cp3 returned, Argo applied the new image: the Deployment moved to
  `localhost:32000/lab/orders-api:98a1fd8` and stayed at 3/3 available by keeping an old pod
  until the new ones were ready. One new pod on cp1 went `ImagePullBackOff` because the registry
  pod is on cp2, and cp2 went `NotReady` again (kubelet stopped posting at 18:37). The Argo
  repo-server and server pods are also on cp2, so the sync showed
  `ComparisonError: ... 10.152.183.148:8081 connection refused`. These are consequences of the
  cp2 restart, not of the app or chart.
- The resize work then took all three VMs down at once: cp2 and cp3 stopped posting at 15:07Z,
  `/readyz` reported `etcd failed`, and by 15:24Z `10.97.0.172:16443` refused connections.
  With 1 of 3 dqlite voters left the API cannot serve, so this is the expected quorum-loss
  state, not data loss. Verification continues once three nodes report Ready (and `make discover`
  is rerun if VM IPs changed).
- Recovery took two attempts because cp2 went `NotReady` again about 20 minutes after returning,
  then the apiserver briefly restarted once all three nodes were Ready (a one-minute `/readyz`
  probe recovered without intervention). Once the nodes were stable, the operator and Longhorn
  reconciled on their own: CNPG recreated db-1/db-3, Longhorn attached all three volumes, and the
  registry pod rescheduled onto cp2 and repopulated its endpoint.
- Final verified state after the restart:
  - 3/3 nodes Ready; CPNG `orders-db` at 3/3, `Cluster in healthy state`, primary `orders-db-1`
    on cp3, replicas on cp2 and cp1; each instance on its own 5 Gi Longhorn volume, all
    `attached / healthy`.
  - `orders-api` 3/3 on `localhost:32000/lab/orders-api:98a1fd8`; no ImagePullBackOff. `/healthz`
    and `/readyz` return 200 through the Traefik ingress, `/api/v1/orders` 200 with no
    deprecation headers, `/api/v2/orders` 404 (correct: this build is not 2.0.0).
  - Registry reachable at `10.97.0.172:32000`; tags `98a1fd8` and `v1.0.0`.
  - Argo `orders-api` Synced/Healthy, `orders-db` OutOfSync/Healthy (manual-sync application).
    Prometheus shows all 3 API pods and all 3 CNPG instances `up`; the `orders-api` dashboard
    ConfigMap is loaded.
  - Gitea and MinIO healthy on the host.
- Caveat: the app chart uses `whenUnsatisfiable: ScheduleAnyway`, so after the node restarts the
  three replicas landed 2 on cp3 and 1 on cp1. That is the intended availability tradeoff (a
  strict one-per-node spread would leave a pod Pending during a node loss), but it means the
  "one replica per node" demo should be shown after a fresh roll or with DoNotSchedule selected.
- This verification was done read-only with individual `kubectl`/`curl` checks. `make verify`
  itself was not run from this session because it invokes `multipass`; it should be run from a
  session that owns VM operations.

Record the rest of the phases here as they complete: CI, Argo CD, monitoring, and the drills.
Note the observed wait times and any errors, then fold fixes back into the scripts and runbooks.

## 2026-12-13 — dqlite quorum recovery

- After the overnight stop and the 4 GiB resize, the VMs booted but dqlite never elected a
  leader. `microk8s status` on cp1 and cp3 reported `high-availability: no` with
  `datastore master nodes: none`; dqlite logged `no known leader` and kine logged
  `exec (try: 500): database is locked`. cp1 alone still served some reads, which made the
  failure look partial.
- cp2 was the trigger: 3.8 GiB used of 3.8 GiB, load ~49, `some avg10=97` IO pressure, kswapd
  active, and `dmesg` showed `critical medium error` / `Aborting journal` on `sdb`. `sdb` was a
  Longhorn-backed Postgres volume, not the control-plane disk (`/` was `sda1`, rw); the storage
  errors were a symptom of the guest being starved, not a failing host disk. Host `/` was 87%
  used with 62 GB free and no kernel I/O errors.
- Restarting dqlite on cp1 and cp3 individually did not produce a leader. Used Canonical's
  lost-quorum procedure: stopped MicroK8s on all nodes, backed up
  `/var/snap/microk8s/current/var/kubernetes/backend`, edited `cluster.yaml` to cp1+cp3, and ran
  `dqlite ... ".reconfigure <backend> <cluster.yaml>"` on cp1. Copied the new `cluster.yaml`,
  latest snapshot, and segments to cp3, moving its stale raft files aside first. cp1+cp3 then
  elected a leader and served the API.
- cp2 was force-stopped from the host (SSH was dead), resized to 5 GiB, and rejoined with
  `microk8s add-node` + `microk8s join`. The join wrapper requires an existing `backend`
  directory; moving it aside without recreating it caused
  `FileNotFoundError: .../backend`. Recreating an empty directory fixed the join. `join` left
  containerd and cluster-agent disabled; `microk8s start` re-enabled them and cp2 went Ready.
- Final state: 3/3 nodes Ready, `high-availability: yes` with three voters (cp2 has a new dqlite
  member ID), CNPG `3/3` `Cluster in healthy state`, all three Longhorn volumes
  `attached/healthy`, `orders-api` 3/3 on `98a1fd8` (one pod per node after recycling one cp3
  pod), Argo `orders-api` Synced/Healthy, `orders-db` OutOfSync/Healthy (manual gate),
  Gitea/MinIO/registry healthy.
- `make verify` was run this time: **19 passed, 0 failed**. The v2 404 and the manual-sync
  `orders-db` OutOfSync are informational, not failures.
- Folded into [runbook 07](runbooks/07-dqlite-recovery.md), with memory guidance updated to
  5 GiB per VM in the scripts and docs.

## 2026-12-13 — Separate web tier

- Added `orders-web`: a static dispatch console served by
  `nginx-unprivileged:1.27-alpine`, with the same nginx reverse-proxying `/api/*`, `/healthz`,
  `/readyz`, and `/metrics` to `orders-api.orders.svc.cluster.local`. The browser uses one
  origin, so the Go API has no CORS layer.
- The UI supports v1 and v2 forms and lists, shows health/readiness and last-response latency,
  handles the current v2 404 with an explicit notice, and includes a raw API explorer. Fonts
  (Barlow Condensed, IBM Plex Sans/Mono) are bundled, so the console works offline.
- Added an independent `orders-web` Deployment (2 replicas, PDB, topology spread), Service,
  Traefik `IngressRoute` for `app.lab.test`, and a chart-level ConfigMap for the nginx proxy
  target. It has its own image, and CI now builds and bumps both images.
- Verified through Traefik: UI 200, `/web-healthz` 200, proxied `/api/v1/orders` 200,
  `/api/v2/orders` 404. Created an order through the proxy and through the UI; the table updated
  and the raw 201 response appeared. Scaled the web Deployment 2 → 3 → 2 while `orders-api`
  stayed at 3/3.
- `make verify` now checks the web Deployment, UI, health endpoint, and API proxy: **23 passed,
  0 failed**. Rendered desktop and mobile views and exercised v1/v2 switching, form submit, and
  the explorer with a headless Chrome/CDP pass.
- GitOps wiring is prepared (`charts/orders-web`, `argocd/application-web.yaml`, CI bump) but
  the local commits have not been pushed to Gitea yet; the running web tier was deployed with
  Helm for testing.

## 2026-12-14 — script review and branch protection

- Clarified in docs that MinIO on the host is the CNPG S3 backup target, not a Gitea dependency,
  and why it lives outside the cluster (backups must survive cluster loss; saves VM RAM/disk).
- `05-gitea.sh` now protects `main` on both `orders-api` and `orders-deploy` via a shared
  `protect_main` helper; the live Gitea had only `orders-deploy` protected, so the same rule was
  applied to `orders-api` with the API token.
- Release instructions changed from `git push origin main --tags` to pushing the tag only, since
  protected `main` rejects direct pushes. Code changes go through branches and pull requests.
- Documented CloudNativePG's role (operator: replication, failover, services, backups) and the
  CNPG 1.31 `barmanObjectStore` deprecation in the FAQ and storage runbook; corrected the 16 GB
  host guidance for the 5 GB VM default.
