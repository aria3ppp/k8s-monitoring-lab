# Documentation index

Read in order for the full picture, or jump to the runbook you need.

| Document | Purpose |
|---|---|
| [Architecture](architecture.md) | Components, quorum, scheduling, failure domains |
| [Argo CD](argocd.md) | What Argo CD syncs, auto-sync vs rollout pace, canary and A/B |
| [Storage](storage.md) | Block storage, Longhorn, CNPG, NFS notes, disk budget |
| [Reproducibility](reproducibility.md) | Host baseline, versions, bootstrap, teardown |
| [GitHub and Gitea](github.md) | Three-repo layout, publishing to GitHub, seeding local Gitea |
| [Demo script](demo-script.md) | 15-minute walkthrough with expected results |
| [Slide outline](presentation.md) | 10 slides, one claim and one proof each |
| [Project summary](project-summary.md) | Short description, main points, skills, lab limits |
| [Decision log](decision-log.md) | Why 3 nodes, Longhorn, CNPG, Gitea, Argo CD |
| [Build log](build-log.md) | What happened during the build, including failures |
| [FAQ](faq.md) | Why 3 nodes, automation vs gates, versions, production gaps |
| [Glossary](glossary.md) | dqlite, CNPG, Longhorn, GitOps, expand/contract, RED |
| [Troubleshooting](troubleshooting.md) | Errors seen during the build and fixes |

## Runbooks

| Runbook | Use it for |
|---|---|
| [00 — bootstrap](runbooks/00-bootstrap.md) | Clean host to running app |
| [01 — storage & CNPG](runbooks/01-storage-cnpg.md) | Volumes, failover, backup/restore |
| [02 — CI/CD](runbooks/02-ci-cd.md) | Gitea, act_runner, Argo CD, drift, rollback |
| [03 — migrations](runbooks/03-migrations.md) | Live PreSync expand/contract under load, backfill, contract gate |
| [04 — API v2](runbooks/04-api-v2.md) | v2.0.0 tag, promotion PR, canary, v1 removal |
| [05 — drills](runbooks/05-drills.md) | Node loss, drain, failed migration, restore |
| [06 — restart](runbooks/06-restart.md) | Stop/start VMs safely, fix changed IPs |
| [07 — dqlite recovery](runbooks/07-dqlite-recovery.md) | Lost quorum: `no known leader`, `database is locked` |

## Lab check

- [ ] `make verify` passes
- [ ] 3 nodes Ready, `high-availability: yes`
- [ ] Longhorn volumes healthy, 2 replicas each
- [ ] CNPG 3 instances, primary + standbys, backup in MinIO
- [ ] v1 and v2 responses correct
- [ ] Grafana shows RED panels and stable/canary split
- [ ] CI green; promotion PR merged; image tags in deploy repo
- [ ] Web console works at `app.lab.test` and proxies API
- [ ] Web scales separately from API
- [ ] Argo apps Synced/Healthy; drift fixed
- [ ] One-node failure survived
- [ ] Rollback tested
