# GitHub and Gitea — repositories and bootstrap

The lab uses three Git repositories to match the CI and GitOps flow: the app repo builds images, the deploy repo holds desired state, and the root repo holds infrastructure and documentation.

| GitHub repository | Local directory | Local Gitea repository | Purpose |
|---|---|---|---|
| `k8s-monitoring-lab` | repository root | — | Multipass/MicroK8s scripts, monitoring values and dashboards, docs, load generator |
| `k8s-monitoring-lab-orders-api` | `orders-api/` | `lab/orders-api` | Go `orders-api` and `orders-web` source, migrations, CI workflow |
| `k8s-monitoring-lab-orders-deploy` | `orders-deploy/` | `lab/orders-deploy` | Helm charts, CNPG CRs, Longhorn values, Argo CD Applications |

The root `.gitignore` intentionally ignores `/orders-api/` and `/orders-deploy/`. They are separate Git repositories, not directories owned by the root repo. GitHub is the public publishing and distribution location; the local lab's CI and Argo CD still use **local Gitea** as the operational Git server.

## Publishing the three repos to GitHub

Replace `<owner>` with your GitHub username or organization. Keep the local Gitea remote as `origin` and add GitHub as a second remote named `github`; this keeps the lab's existing CI/Argo remotes intact.

From the repository root:

```bash
git remote add origin git@github.com:<owner>/k8s-monitoring-lab.git
git push -u origin main
```

Publish the app repository:

```bash
cd orders-api
git remote add github git@github.com:<owner>/k8s-monitoring-lab-orders-api.git
git push -u github main --tags
```

Publish the deploy repository:

```bash
cd ../orders-deploy
git remote add github git@github.com:<owner>/k8s-monitoring-lab-orders-deploy.git
git push -u github main
```

If you previously used `https://github.com/...` instead of SSH, that is fine; configure a GitHub credential helper or PAT outside this repository. Do not commit tokens.

After publishing, verify the default branch is `main` and pin all three repos on your GitHub profile. When you make changes later, push the three repositories to their GitHub remotes again (the local lab keeps using Gitea).

## For someone following the lab from GitHub

These steps assume the three public repos use the names above and that you want the full local CI/CD architecture, not a GitHub-hosted shortcut.

1. Clone the root repo and place the two sibling repos in the ignored directories (the Makefile builds from `orders-api/` and `orders-deploy/`):

   ```bash
   git clone https://github.com/<owner>/k8s-monitoring-lab.git
   cd k8s-monitoring-lab
   git clone https://github.com/<owner>/k8s-monitoring-lab-orders-api.git orders-api
   git clone https://github.com/<owner>/k8s-monitoring-lab-orders-deploy.git orders-deploy
   ```

2. Bootstrap the infra repo through Gitea:

   ```bash
   # follow README.md / docs/runbooks/00-bootstrap.md through:
   make host
   make vms
   make cluster
   make addons
   make kubeconfig
   make discover
   make storage
   make cnpg
   make image
   make web
   make app
   make web-app
   make monitoring
   make gitea
   ```

3. Seed the two application repositories into local Gitea from GitHub:

   ```bash
   make seed-gitea GITHUB_OWNER=<github-owner>
   ```

   The script clones `k8s-monitoring-lab-orders-api` and `k8s-monitoring-lab-orders-deploy`
   from GitHub, pushes their `main` branch and tags into `lab/orders-api` and
   `lab/orders-deploy` on local Gitea, then refreshes Gitea branch protection and the
   `orders-api` Actions variables/secret. Use the GitHub owner of the repos you are
   following; if you forked them, that is your own owner.

4. Point the local checkouts' `origin` at local Gitea (keep GitHub as `github`) so the runbooks push branches and tags to the lab's CI server, not to GitHub:

   ```bash
   for repo in orders-api orders-deploy; do
     git -C "$repo" remote rename origin github
     git -C "$repo" remote add origin "http://127.0.0.1:3000/lab/$repo.git"
   done
   source infra/gitea/.env
   for repo in orders-api orders-deploy; do
     git -C "$repo" config credential.helper '!f() { echo username=lab; echo "password=$GITEA_TOKEN"; }; f'
     git -C "$repo" fetch origin
     git -C "$repo" branch --set-upstream-to=origin/main main
   done
   ```

5. Point Argo CD at the deploy repo and verify:

   ```bash
   make argocd
   make verify
   ```

   Inside the cluster, the repo names remain `lab/orders-api` and `lab/orders-deploy`;
   only the GitHub repository names carry the `k8s-monitoring-lab-` prefix. Runbooks
   03 and 04 now work with `origin` = local Gitea; push to `github` manually when you
   want to publish a change publicly.

### Manual alternative to `make seed-gitea`

If you prefer to seed by hand, either use Gitea's **New Migration** page to import from the two GitHub URLs into `lab/orders-api` and `lab/orders-deploy`, or clone each GitHub repo and push it to the local Gitea HTTP URL using the `GITEA_TOKEN` from `infra/gitea/.env`. After the first push, run `make gitea` again so `05-gitea.sh` can protect `main` and set `REGISTRY`, `DEPLOY_REPO`, and `DEPLOY_REPO_TOKEN` on `lab/orders-api`.

`lab-gitea` is available at `http://127.0.0.1:3000` (`lab` / `labadmin123`). Branch protection blocks direct pushes to `main`; work on a branch and merge a PR.

### GitHub-hosted shortcut (not the canonical lab)

You can skip local Gitea by pointing Argo CD at the GitHub `orders-deploy` repo and converting the Gitea Actions workflow to GitHub Actions, but that changes the architecture and is not what the runbooks test. The local-Gitea path above is the reproducible local demo.

## Related runbooks

- [Reproducibility](reproducibility.md) — full host-to-cluster bootstrap
- [Runbook 02 — CI/CD](runbooks/02-ci-cd.md) — Gitea variables, CI promotion PRs, Argo sync
- [Runbook 03 — migrations](runbooks/03-migrations.md) — live expand/contract release flow
- [Runbook 04 — API v2](runbooks/04-api-v2.md) — breaking `orders-api` v2 upgrade
