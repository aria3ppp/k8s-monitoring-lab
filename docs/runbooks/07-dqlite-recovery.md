# Runbook 07 — recover a lost dqlite quorum

Use this when all three VMs are running but MicroK8s cannot elect a datastore leader. Symptoms:

```text
microk8s is running
high-availability: no
  datastore master nodes: none
  datastore standby nodes: none
```

```text
[go-dqlite] ... no known leader
error in txn: ... exec (try: 500): database is locked
```

`kubectl` hangs or returns `connect: connection refused`, and nodes report `NotReady` with
`Kubelet stopped posting node status`. This is quorum loss, not a broken kubeconfig.

Do **not** run `microk8s reset` — it destroys cluster state and is not needed. Do not keep
rebooting all three nodes hoping for an election; if the raft state is wedged, it will not
converge. This is the procedure from Canonical's "Restore a lost quorum on dqlite" guide,
adapted to this lab.

## 1. Rule out memory pressure

A starved dqlite cannot hold an election, and a VM that is swapping will not help. On each VM:

```bash
multipass info k8s-cp2
multipass exec k8s-cp2 -- free -h
multipass exec k8s-cp2 -- uptime
multipass exec k8s-cp2 -- cat /proc/pressure/memory
```

In the 2026-12-13 incident cp2 showed 3.8 GiB used of 3.8 GiB, load ~49, and
`some avg10=97` IO pressure. Resize the VM to 5 GiB before recovering:

```bash
multipass stop k8s-cp2
multipass set local.k8s-cp2.memory=5G
multipass start k8s-cp2
```

## 2. Stop MicroK8s everywhere

```bash
multipass exec k8s-cp1 -- sudo microk8s stop
multipass exec k8s-cp2 -- sudo microk8s stop
multipass exec k8s-cp3 -- sudo microk8s stop
```

If SSH is dead because the guest is thrashing, force-stop that VM from the host:

```bash
multipass stop --force k8s-cp2
```

Confirm no dqlite process remains on the survivors:

```bash
multipass exec k8s-cp1 -- pgrep -c k8s-dqlite   # 0
```

## 3. Back up the datastore

Do everything on one surviving node with the freshest data — usually the node that kept serving
the API. In this lab that was cp1.

```bash
multipass exec k8s-cp1 -- sudo tar -cf /home/ubuntu/dqlite-backend-backup.tar \
  -C /var/snap/microk8s/current/var/kubernetes backend
```

## 4. Reconfigure to the surviving members

Edit `/var/snap/microk8s/current/var/kubernetes/backend/cluster.yaml` and keep only nodes that are
alive. Remove every dead entry. For cp1 + cp3:

```yaml
- ID: 3297041220608546238
  Address: 10.97.0.172:19001
  Role: 0
- ID: 14586415981013119975
  Address: 10.97.0.46:19001
  Role: 0
```

Use the IDs and addresses from the real file; do not copy these examples blindly. Then run:

```bash
sudo /snap/microk8s/current/bin/dqlite \
  -s 127.0.0.1:19001 \
  -c /var/snap/microk8s/current/var/kubernetes/backend/cluster.crt \
  -k /var/snap/microk8s/current/var/kubernetes/backend/cluster.key \
  k8s ".reconfigure /var/snap/microk8s/current/var/kubernetes/backend/ \
       /var/snap/microk8s/current/var/kubernetes/backend/cluster.yaml"
```

It prints `OK` and writes a new small raft segment. The dqlite service stays stopped; this is a
direct on-disk operation.

## 5. Seed the other surviving node

Copy from the reconfigured node to every other surviving node:

- `cluster.yaml`
- the latest `snapshot-*` and its `.meta`
- all segment files `0000*`

Keep the recipient's own `cluster.crt`, `cluster.key`, `dqlite-lock`, `failure-domain`, and
`info.yaml`. Move stale `snapshot-*`, `open-*`, and `metadata{1,2}` files aside first — move,
do not delete, so the old state is recoverable.

A reliable way to transfer the files is a tar archive through the host (the two `multipass exec`
calls do not share a shell, and globs must expand inside the VM):

```bash
# On the reconfigured node, with globs expanded inside the VM:
multipass exec k8s-cp1 -- sudo bash -c 'cd /var/snap/microk8s/current/var/kubernetes/backend && \
  tar -czf /home/ubuntu/dqlite-restore.tgz cluster.yaml 0000* snapshot-*'

multipass transfer k8s-cp1:/home/ubuntu/dqlite-restore.tgz /tmp/dqlite-restore.tgz
multipass transfer /tmp/dqlite-restore.tgz k8s-cp3:/home/ubuntu/dqlite-restore.tgz
```

On the recipient:

```bash
sudo bash -c '
  B=/var/snap/microk8s/current/var/kubernetes/backend
  S=/var/snap/microk8s/current/var/kubernetes/backend.stale-$(date +%Y%m%d-%H%M%S)
  mkdir -p "$S"
  mv "$B"/0000* "$B"/snapshot-* "$B"/open-* "$B"/metadata1 "$B"/metadata2 "$S"/ 2>/dev/null || true
  tar -xzf /home/ubuntu/dqlite-restore.tgz -C "$B"
  chown root:microk8s "$B"/cluster.yaml "$B"/0000* "$B"/snapshot-* 2>/dev/null || true
  chmod 660 "$B/cluster.yaml"
'
```

## 6. Start the survivors

```bash
multipass exec k8s-cp1 -- sudo microk8s start
multipass exec k8s-cp3 -- sudo microk8s start
```

Wait, then confirm a leader and API:

```bash
multipass exec k8s-cp1 -- sudo microk8s status
kubectl get nodes
```

Expected with two survivors:

```text
high-availability: no        # the flag needs three nodes
  datastore master nodes: 10.97.0.172:19001 10.97.0.46:19001
```

The API works even though the HA flag is `no`; two of two voters are quorate. (`high-availability`
returns to `yes` after step 7.)

## 7. Rejoin the removed node

The join creates a **new** dqlite member ID. The Kubernetes node object can keep its old name;
there is no need to delete it first.

On the removed VM, after it has booted:

```bash
sudo microk8s stop
```

Move the stale dqlite directory aside, then create an empty `backend` directory. The join wrapper
expects `backend` to exist (it moves it to `backend.backup` before writing the new cluster):

```bash
sudo bash -c '
  K=/var/snap/microk8s/current/var/kubernetes
  mv "$K/backend" "$K/backend.prejoin-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$K/backend"
'
```

Generate a token on a survivor and join immediately (tokens expire):

```bash
CONN=$(multipass exec k8s-cp1 -- sudo microk8s add-node --format short | awk '{print $3}')
multipass exec k8s-cp2 -- sudo microk8s join "$CONN" --skip-verify
```

The join disables some services. Start them explicitly and wait for the node to become Ready:

```bash
multipass exec k8s-cp2 -- sudo microk8s start
kubectl get nodes
multipass exec k8s-cp1 -- sudo microk8s status
```

With three voters again, `high-availability: yes` and all three addresses appear under
`datastore master nodes`.

## 8. Verify

```bash
make verify
kubectl -n orders get cluster orders-db
kubectl -n longhorn-system get volumes.longhorn.io
```

Longhorn may show the volume that lived on the unhealthy node as `degraded` while it rebuilds;
CNPG stays healthy if the other instances are up. In this lab the degraded volume detached,
reattached, and rebuilt on its own, and CNPG returned to `3/3` without recreating an instance.

## What not to do

- Do not copy a reconfigured `cluster.yaml` but leave the recipient's old segments/metadata in
  place; that is exactly the mixed state the guide warns about.
- Do not copy `info.yaml` between nodes; each node's ID and address must stay its own.
- Do not treat `high-availability: no` with two voters as a failure; it is the expected state
  until the third node rejoins.
- Do not run this procedure for a single slow node before checking memory and `dmesg`. In this
  incident cp2 was also logging `medium error` on a Longhorn volume (`sdb`) while the control
  plane disk (`sda`) was fine; the storage error was a symptom of the guest being starved, not a
  host disk failure.
