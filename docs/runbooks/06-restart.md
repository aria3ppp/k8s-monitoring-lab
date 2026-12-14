# Runbook 06 — stop and start the lab

The lab survives a normal host shutdown, but VM addresses and some rendered URLs can change.
This is the safe stop/start sequence.

## Stop

Stop the VMs gracefully; MicroK8s and Postgres get a shutdown signal, and Longhorn detaches
volumes.

```bash
multipass stop k8s-cp1 k8s-cp2 k8s-cp3
```

The host Docker services (Gitea, act_runner, MinIO) are separate. They use
`restart: unless-stopped`, so they come back when Docker starts unless you explicitly stopped
them:

```bash
docker compose -f infra/gitea/docker-compose.yml stop
```

## Start again

```bash
multipass start k8s-cp1 k8s-cp2 k8s-cp3
multipass exec k8s-cp1 -- sudo microk8s status --wait-ready --timeout 900
```

Each VM should have 5 GiB. A 4 GiB VM with the full stack can fill memory, start swapping, and
prevent dqlite from holding an election even though the host itself is healthy. Resize while the
VM is stopped:

```bash
multipass stop k8s-cp2
multipass set local.k8s-cp2.memory=5G
multipass start k8s-cp2
```

Start all three. With only one of three dqlite voters running, the API is expected to be
unavailable and `kubectl` will report `connect: connection refused` or hang; that is quorum
loss, not a broken kubeconfig. Confirm the VMs are actually running before debugging further:

```bash
multipass list
```

Do not use `multipass exec` on a stopped instance to "check" it: that starts the instance,
which can interrupt a resize or a controlled start order.

Then refresh host-side addresses and check the stack:

```bash
make discover                  # re-reads VM/gateway IPs, rewrites kubeconfig, patches MinIO endpoint
kubectl get nodes -o wide
kubectl -n orders get cluster orders-db -o wide
kubectl -n orders get pods -o wide
kubectl -n longhorn-system get volumes.longhorn.io
docker compose -f infra/gitea/docker-compose.yml up -d
```

If `lab-runner` is not running or `infra/gitea/.env` is missing, rerun `make gitea`; it
regenerates the runner token and starts the runner.

If `/etc/hosts` points at an old cp1 address, update it:

```bash
multipass info k8s-cp1 --format json | jq -r '.info["k8s-cp1"].ipv4[0]'
```

## What recovers by itself

- dqlite quorum: normally all three voters rejoin and the API is unavailable for a short window.
  If `microk8s status` still reports `high-availability: no` with `datastore master nodes: none`
  after five minutes, the raft state is wedged; follow [runbook 07](07-dqlite-recovery.md).
  Restarting all three nodes again will not fix that state.
- CNPG: the operator recreates the instance pods; PVCs reattach through Longhorn. The primary
  may change, but `orders-db-rw` follows it.
- Longhorn: volumes reattach to the node where each pod schedules; this can take 30-60 seconds.
- App pods: reschedule and pass readiness before receiving traffic.
- Argo CD: starts polling the Gitea repo again when it can reach it.

## When an IP changed

Multipass NAT addresses are not guaranteed stable across restarts. `make discover` fixes the
kubeconfig and the live MinIO endpoint, but two things need a rerun because they contain rendered
addresses:

```bash
make argocd     # re-renders Application repoURLs and the gitea-repo Secret
```

Also update the `DEPLOY_REPO` Actions variable in the Gitea `orders-api` repository if the
gateway IP changed (Settings -> Actions -> Variables).

## Verify

```bash
make verify
curl -s -H 'Host: api.lab.test' "http://$(multipass info k8s-cp1 --format json | jq -r '.info["k8s-cp1"].ipv4[0]')/healthz"
```

The CNPG cluster may take a few minutes to report `Cluster in healthy state` after a cold
start; that is expected while the Postgres images and Longhorn volumes come back.
