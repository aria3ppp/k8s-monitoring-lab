# Runbook 01 — Cluster bootstrap

## Host prerequisites

- Ubuntu 24.04, KVM available, ~10 GB free RAM, ~48 GB free on `/`
- `multipass` installed; 1.17+ requires a local passphrase

```bash
sudo snap install multipass
sudo multipass set local.passphrase=labpass123
multipass authenticate labpass123
```

If Multipass cannot download the image index, see `docs/troubleshooting.md` (IPv4 preference).

## Launch

```bash
make host
make vms
```

This creates `k8s-cp1`, `k8s-cp2`, `k8s-cp3` (3 CPU / 5 GB / 30 GB each). Override with
`VM_MEMORY=4G make vms` only on a host with roughly 13 GB free; 4 GB is the practical minimum
for the full stack and cp2 has hit memory pressure at that size. Cloud-init installs MicroK8s,
open-iscsi, and disables swap/multipathd.

## Join

```bash
make cluster
```

The script asks cp1 for a join token, joins cp2 and cp3 **without `--worker`** (all three are datastore voters), and waits for readiness.

Verify:

```bash
multipass exec k8s-cp1 -- sudo microk8s status
multipass exec k8s-cp1 -- sudo microk8s kubectl get nodes -o wide
```

Expected: `high-availability: yes`, three datastore voters on port 19001, and three `Ready` nodes.

## Addons and kubeconfig

```bash
make addons
make kubeconfig
export KUBECONFIG="$PWD/.kube/lab.yaml"
kubectl get nodes -o wide
kubectl get pods -A
kubectl get storageclass
kubectl get daemonset -n ingress
```

Expected: `microk8s-hostpath` StorageClass, ingress DaemonSet, CoreDNS, metrics-server, registry.

## Registry smoke test

```bash
CP1_IP=$(multipass info k8s-cp1 --format json | jq -r '.info["k8s-cp1"].ipv4[0]')
docker pull busybox
docker tag busybox "$CP1_IP:32000/lab/busybox:test"
docker push "$CP1_IP:32000/lab/busybox:test"   # requires insecure-registries in /etc/docker/daemon.json
kubectl run busybox --image=localhost:32000/lab/busybox:test --restart=Never -- true
kubectl get pod busybox
```

Host pushes use `$CP1_IP:32000`; pods pull `localhost:32000/...` because MicroK8s maps that to the registry.
