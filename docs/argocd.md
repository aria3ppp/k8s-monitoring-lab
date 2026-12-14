# Argo CD — responsibilities and progressive delivery

What Argo CD does here, what it does not do, and how slow rollouts, canaries and A/B tests work with auto-sync.

## What Argo CD is

Argo CD is a **GitOps continuous delivery controller**. Git holds the desired state of the cluster;
Argo CD compares that state with what is actually running and reconciles the difference.

It does not build images, run tests, or decide which version should receive traffic. Those decisions
are made elsewhere and written into Git. Argo CD's only job is to make the cluster match Git, again
and again, until they are identical.

## The reconciliation loop

```
orders-deploy repository (Helm charts, values, CNPG manifests)
        │
        │  Argo CD polls every 60 s
        ▼
render desired manifests ──► compare with live cluster
        │                              │
        │                              ├─ equal   -> Synced
        │                              └─ differs -> OutOfSync
        │
        └─ apply the difference (sync)
```

Two independent status fields describe an Application:

| Field | Values | Meaning |
|---|---|---|
| Sync | `Synced` / `OutOfSync` | Does the live cluster match the manifests rendered from Git? |
| Health | `Healthy` / `Progressing` / `Degraded` / `Missing` | Are the applied workloads actually working? |

An Application can be Synced but Degraded (Git says three replicas, the image is broken), or
OutOfSync but Healthy (Git wants a change that has not been applied yet).

### What a sync does

- **Apply**: create or update every resource rendered from the chart.
- **Self-heal**: when `selfHeal: true`, undo manual changes to managed resources, such as a
  `kubectl scale` that does not match `values.yaml`.
- **Prune**: when `prune: true`, delete resources that were removed from Git.
- **Hooks**: run Jobs at defined points. This lab uses a `PreSync` migration Job, so the schema
  changes before the new app pods roll out.
- **History**: record each synced revision, enabling rollback to an earlier commit.

## What Argo CD watches in this lab

| Application | Path in `orders-deploy` | Sync policy | Responsibility |
|---|---|---|---|
| `orders-api` | `charts/orders-api` | automated, prune, self-heal | Deployment, canary track, Services, TraefikService, IngressRoute, PDB, migration Job, ServiceMonitor |
| `orders-web` | `charts/orders-web` | automated, prune, self-heal | Independent web Deployment, Service, IngressRoute, PDB |
| `orders-db` | `cnpg` | **manual** | CloudNativePG Cluster, ObjectStore, ScheduledBackup — a human syncs database changes |

`orders-db` has no `automated` policy on purpose. Schema and backup changes are reviewed and applied
by a person; the other two Applications deploy continuously.

## What Argo CD does not do

| Task | Owner here |
|---|---|
| Run tests, lint, build the image | Gitea Actions (CI) |
| Push the image to the registry | Gitea Actions |
| Choose the image tag to deploy | CI (or a human) writing `values.yaml` |
| Decide how much traffic a new version gets | The routing manifest in Git (TraefikService weight) |
| Analyze error rates and auto-promote a canary | Nothing yet; Argo Rollouts is the natural next step |
| Store application secrets | Kubernetes Secrets created separately from Git |

The division is: **CI produces a versioned artifact and writes desired state; Argo CD applies desired
state.** Argo CD never holds build credentials and never talks to the registry.

## Auto-sync does not mean "deploy every image immediately"

This is the key point for progressive delivery. Argo CD does not watch the image registry and does not
react to every image push. It watches **Git**, and the image tag in Git is a pinned string:

```yaml
image:
  tag: "abc1234"
```

A new image is deployed only when that string changes in a commit Argo CD can see. You control the
pace by controlling commits:

- merge a PR to deploy;
- keep a change on a branch Argo CD does not track;
- turn off `automated` sync for a gated Application;
- use sync windows to block automatic sync during a freeze;
- write the rollout state itself into Git (the canary pattern below).

The pipeline pushes a `deploy/<tag>` branch and opens a promotion pull request against `main`.
`main` is protected, so direct pushes are rejected; the only way to change desired state is to merge
that PR. Argo CD tracks `main`, and after the merge it syncs exactly as before. The lab allows the
author to merge (`required_approvals: 0`) because it has one human account; production sets this to 1
and uses a separate reviewer.

Auto-sync means "the cluster always converges to the latest committed desired state." It does not
mean "the newest image is always live."

## CI is not a deployment gate

Argo CD has two inputs: a Git commit and the live cluster. It does not query Gitea Actions, does not
read workflow results, and does not watch the image registry. If a commit changes desired state, Argo
CD applies it whether or not a pipeline has run.

That is what happened when the web tier was first pushed:

| Time (local) | Event |
|---|---|
| 22:55:10 | `orders-web` Application synced revision `1250b97`, image `v0.1.3` |
| 22:55:39 | `orders-api` push triggered CI |
| 22:56:31 | CI finished building and pushing `8b8ea6c` |
| 22:58:25 | Argo synced the tag-bump commit `173600a`, image `8b8ea6c` |

The first sync was not a new deployment: `charts/orders-web/values.yaml` already named `v0.1.3`, an
image built manually earlier and already present in the registry. Argo adopted the existing Deployment
and reported it Synced. No image was built or pulled. CI ran afterwards, and its tag bump is what
rolled the new pods.

If the tag in Git does not exist, the sync still succeeds: Kubernetes accepts the Deployment, pods
fail with `ImagePullBackOff`, and Argo reports `Progressing` or `Degraded`. Argo can report that
failure; it cannot prevent it.

Tests therefore have to gate the **commit**, not the sync:

- let CI be the only writer of image tags to `orders-deploy` (the normal path in this lab);
- protect `main` and merge deploy-repo pull requests only after CI is green;
- use manual sync for Applications that need sign-off;
- use a sync window during change freezes;
- do not point a chart at a tag that has not been built and pushed.

**This is enforced in the lab.** Both `orders-deploy` and `orders-api` `main` are protected: direct
pushes are disabled,
`block_admin_merge_override` is on, and CI pushes `deploy/<tag>` plus a pull request. Nothing reaches
Argo until that PR is merged. The lab sets `required_approvals: 0` because there is a single human
account; production sets it to 1 and uses a separate reviewer (or a CI bot as the PR author). Argo CD
itself still does not check CI; the gate is the protected branch and the merge.

Argo Rollouts analysis is a runtime gate (error rate, latency), not a CI gate.

### Production shape of this flow

In a production setup the order is enforced by the pipeline, not by Argo CD:

1. A pull request runs tests, lint, build, image scanning, and signing.
2. Merging builds the image once and pushes an immutable tag, recording its digest.
3. CI opens a pull request against the deploy repository that changes the image **digest**, not a
   floating tag.
4. A reviewer merges it; only then does Argo CD see a new desired state.
5. Argo CD auto-syncs and self-heals; sensitive Applications use manual sync or sync windows.
6. Argo Rollouts can add canary steps and runtime analysis after the sync.
7. Admission control (for example Kyverno or a Sigstore policy) rejects unsigned or unverified images.

Build once and promote the same digest across environments. Pinning the digest rather than a tag
prevents a rebuilt tag from silently changing what runs.

One bootstrap caveat remains: the initial `v0.1.x` images were manual builds, and the first web chart
was pushed directly. Normal releases use the promotion PR described above, so Argo CD only syncs
images whose promotion a person merged.

## Where the image actually lives

Images are **not stored in Gitea**. Gitea holds the source repositories, the workflow, and the run
logs. It can host a package registry, but this lab does not use that feature.

The images live in the **MicroK8s registry addon**, which runs inside the cluster:

```
orders-api repo ──CI──► build image ──push──► registry (10.97.0.172:32000)
      │                                              ▲
      │ bump image tag                              │ pull
      ▼                                              │
orders-deploy repo ──Argo──► Deployment ──► kubelet/containerd on each node
```

- The registry is a pod in the `container-registry` namespace, exposed as a NodePort Service on
  port `32000` (container port `5000`).
- CI runs in a container on the host and pushes to `10.97.0.172:32000`; the `REGISTRY` repository
  variable holds that address. Host Docker must list it as an insecure registry.
- Manifests use `localhost:32000/lab/...` because MicroK8s configures containerd to resolve that
  address to the addon registry. That is why the image reference works inside the cluster without
  TLS or an external hostname.
- Argo CD does not pull, copy, or build the image. It writes the image string into the Deployment
  manifest; the kubelet on the target node asks containerd to pull that tag from the registry.
  `imagePullPolicy: IfNotPresent` means an already-cached tag is not downloaded again.

Inspect it with:

```bash
curl -s http://10.97.0.172:32000/v2/_catalog
curl -s http://10.97.0.172:32000/v2/lab/orders-web/tags/list
kubectl -n orders get deploy orders-web \
  -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
```

Tags are immutable: `v0.1.x` were manual builds, `8b8ea6c` came from CI. Nothing uses `latest`.
Rebuilding the same tag would be a mistake: nodes that already cached it with `IfNotPresent` would
keep running the old bytes.

## Slow rollouts

### 1. Kubernetes rolling update (already in use)

A Deployment replaces pods gradually using `maxSurge` and `maxUnavailable`. The Service sends traffic
to old and new pods while the rollout runs. This limits disruption, but it is **not a controlled
traffic split**: after it finishes, every pod runs the new version.

### 2. Canary with two tracks (supported by this chart)

The `orders-api` chart already models a canary:

```yaml
canary:
  enabled: false
  replicaCount: 1
  weight: 10          # percent of traffic to the canary
  image:
    repository: localhost:32000/lab/orders-api
    tag: "v2.0.0"
```

The chart renders a second Deployment/Service with `track: canary` and a Traefik `TraefikService`
that weights traffic between the stable and canary Services. A rollout is a sequence of commits:

| Step | Commit changes | Result |
|---|---|---|
| 1 | `canary.enabled: true`, `canary.image.tag: <new>`, `canary.weight: 10` | one canary pod serves 10% |
| 2 | `canary.weight: 50` | half the traffic |
| 3 | `canary.weight: 100` | all traffic on the canary, stable still running |
| 4 | set stable `image.tag` to `<new>`, `canary.enabled: false` | canary resources pruned, single track |

Every step is a normal Git commit, so Argo CD auto-syncs it like any other change. The rollout is slow
because the **commits** are slow, not because Argo CD is throttled. Put each weight change behind a
reviewed pull request and you get a human decision between steps without giving up auto-sync.

CI currently bumps only the stable `image.tag`. The canary tag and weight are set by a human commit
(or by extending CI), which is exactly the approval point you want for a rollout.

Watch the split in Grafana with the `track` label (`stable` vs `canary`) and in Traefik's service
weights. A canary at weight 0 is useful too: the new pod runs and passes readiness before receiving
any traffic.

### 3. A/B testing

A canary answers "how many users get the new version?" A/B testing answers "which users get it?"

A/B routing is based on an attribute of the request, not a percentage:

- a header or cookie, e.g. `X-Experiment: checkout-v2`;
- a user segment resolved by an edge service or feature flag;
- a geographic or tenant rule.

In Traefik, this is a matching rule on an `IngressRoute` that sends matching requests to a different
Service. Argo CD applies that routing object from Git just like any other manifest. The experiment
assignment itself (which users are in the group) usually lives in application code or a feature-flag
system, not in Argo CD. A minimal split looks like this (the first matching route wins):

```yaml
apiVersion: traefik.io/v1alpha1
kind: IngressRoute
metadata:
  name: orders-api-experiment
spec:
  entryPoints: [web]
  routes:
    - match: Host(`api.lab.test`) && Header(`X-Experiment`, `checkout-v2`)
      services:
        - name: orders-api-canary
          port: 80
    - match: Host(`api.lab.test`)
      services:
        - name: orders-api
          port: 80
```

Use A/B when the question is about behaviour or business outcome; use a canary when the question is
about reliability of a release.

### 4. Blue-green

Run two full environments, `blue` and `green`, and switch the router from one to the other with a
single commit. Rollback is switching back. This is the simplest slow-release pattern to reason about,
but it costs double the capacity during the switch.

### 5. Argo Rollouts (the next step, not installed here)

Argo CD and Argo Rollouts are separate projects that work together:

- Argo CD deploys a `Rollout` object from Git, exactly as it deploys a Deployment.
- The Rollouts controller owns the pod sets, the traffic weight, pauses between steps, and analysis
  runs (for example, querying Prometheus for error rate and latency).
- A rollout can promote automatically when analysis passes, or abort and roll back when it fails.

That moves the step timing out of human commits and into the rollout definition, while Argo CD stays
responsible for "the Rollout object in the cluster matches Git." Rollouts supports Traefik as a
traffic provider, so it fits this lab's ingress.

### 6. Sync windows and manual gates

- **Sync windows** allow or deny automated sync during defined periods, useful for change freezes.
- **Manual sync** (as used by `orders-db`) makes every change wait for a person, while still giving
  diff, history, and drift detection.
- **Separate Applications per environment or track** let staging auto-sync while production waits.

## Choosing a mechanism

| Goal | Mechanism | What Argo CD does |
|---|---|---|
| Ship a normal change | auto-sync | applies the commit |
| Replace pods without downtime | Deployment rolling update | applies the Deployment |
| Send 10% of traffic to a new version | canary track + TraefikService weight | applies each committed weight |
| Require approval per step | PR per weight change, or manual sync | applies only what is merged/synced |
| Route a user segment to a variant | header/cookie routing or feature flag | applies the routing manifest |
| Promote based on metrics | Argo Rollouts analysis | applies the Rollout; the controller promotes |
| Freeze deploys | sync window or `automated` off | refuses automatic sync |
| Roll back | `git revert` | syncs the previous revision |

## Trying it in this lab

The canary objects are already in the chart, so a local experiment needs no new code. With the lab
running:

```bash
# see the current weights (stable only while the canary is disabled)
kubectl -n orders get traefikservice orders-api-weighted -o yaml

# after a canary image exists, commit these values (or pass them with helm for a local trial):
#   canary.enabled=true
#   canary.image.tag=<new-tag>
#   canary.weight=10
```

Then send traffic through `api.lab.test` and compare `track="stable"` with `track="canary"` in
Grafana. Raise the weight in further commits. Disable the canary and move the stable tag only after
the canary has been healthy for the whole observation window.

For a one-off local trial without touching Git:

```bash
helm upgrade orders-api orders-deploy/charts/orders-api -n orders \
  --reuse-values \
  --set canary.enabled=true \
  --set canary.image.tag=<new-tag> \
  --set canary.weight=10
```

Argo CD will revert this at its next reconciliation because the Helm release is not the source of
truth once the Application is synced. Treat it as a temporary experiment, not a deployment method.
