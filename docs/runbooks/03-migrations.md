# Runbook 03 — live expand/contract migration

This runbook takes the running lab through a schema change while traffic is flowing. It exercises the real GitOps path:

```
orders-api PR/commit -> CI builds image -> promotion PR in orders-deploy -> merge -> Argo CD sync
                                                                              |
                                                       PreSync Job: /app/migrate up
                                                                              |
                                                              rolling Deployment update
```

The migration Job template is `orders-deploy/charts/orders-api/templates/migration-job.yaml`. It runs `golang-migrate up` with `DATABASE_URL` from the CNPG `orders-db-app` Secret, has `backoffLimit: 0`, and takes Postgres's advisory lock. A failed migration blocks the Argo sync while the previous Deployment keeps serving.

> **Published snapshot note:** this repository already contains `000001_init.up.sql` and `000002_expand.up.sql` (`customer_name` -> `customer_full_name` + index). On a fresh lab, the first `make app`/Argo sync applies both, so `schema_migrations` starts at version `2`. To watch a brand-new migration run live through PreSync in the published snapshot, Step 1 adds a harmless sample migration `000003`; use the same release flow for any real schema change.

## Preconditions

Run from the repository root. The CNPG cluster must be healthy and `orders-api` at 3/3; do not combine this with a failover drill.

```bash
export KUBECONFIG=$PWD/.kube/lab.yaml
source infra/gitea/.env
kubectl -n orders get cluster orders-db
kubectl -n orders get deploy orders-api
kubectl -n orders get pods -l cnpg.io/instanceRole=primary
```

Configure the local Gitea credential helper for the app repo once (it reads `GITEA_TOKEN` from the sourced environment):

```bash
git -C orders-api config credential.helper '!f() { echo username=lab; echo "password=$GITEA_TOKEN"; }; f'
```

Get the primary pod and confirm the current migration state:

```bash
PRIMARY=$(kubectl -n orders get pods -l cnpg.io/instanceRole=primary -o jsonpath='{.items[0].metadata.name}')
kubectl -n orders exec "$PRIMARY" -- psql -U postgres -d orders \
  -c 'select version, dirty from schema_migrations order by version;'
```

Expected on the published snapshot: version `2`, `dirty = f` (`000001_init`, `000002_expand` already applied).

Start v1 load in a separate terminal (the hostname must resolve to the Traefik entry point; see the `/etc/hosts` note in `00-bootstrap.md`):

```bash
(cd lab/loadgen && go run . -url http://api.lab.test -api v1 -rps 20 -duration 30m)
```

Watch Grafana: request rate should be above zero and 5xx should remain 0.

## Step 1 — ship an additive expand migration live

Create a small additive migration `000003` on a branch, merge it through a pull request, and let CI/GitOps roll it out while v1 load is running:

```bash
cd orders-api
git checkout main
git pull --ff-only origin main
git checkout -b feature/expand-customer-note

cat > migrations/000003_expand_customer_note.up.sql <<'SQL'
-- Additive and safe while v1 is serving.
ALTER TABLE orders ADD COLUMN IF NOT EXISTS customer_note text;
CREATE INDEX IF NOT EXISTS orders_customer_note_idx ON orders (customer_note);
SQL

cat > migrations/000003_expand_customer_note.down.sql <<'SQL'
DROP INDEX IF EXISTS orders_customer_note_idx;
ALTER TABLE orders DROP COLUMN IF EXISTS customer_note;
SQL

git add migrations/000003_expand_customer_note.*.sql
git commit -m "expand: add optional customer_note column"
git push -u origin feature/expand-customer-note
cd ..
```

Open `http://127.0.0.1:3000/lab/orders-api/pulls`, create the PR, wait for the `test` job to pass, and merge it. Merging to `main` triggers CI `build-and-deploy`, which builds the new image and opens a promotion PR in `orders-deploy`. For a semantic release version you can also tag after pulling the merged `main`:

```bash
git -C orders-api checkout main
git -C orders-api pull --ff-only origin main
git -C orders-api tag v1.1.0
git -C orders-api push origin v1.1.0
```

Open `http://127.0.0.1:3000/lab/orders-deploy/pulls`; wait for the CI status to finish and merge the promotion PR (`Deploy <tag>`). If you created both a main push and a `v1.1.0` tag, you may see two promotion PRs; merge the one whose image tag you want Argo to deploy (the tag release is versioned `v1.1.0-<sha>`). Argo polls every 60 seconds.

Watch the PreSync Job run before the Deployment changes:

```bash
kubectl -n argocd get application orders-api
kubectl -n orders get jobs
kubectl -n orders logs job/orders-api-migrate --tail=50
kubectl -n orders get deploy orders-api -o wide
```

Verify the schema:

```bash
PRIMARY=$(kubectl -n orders get pods -l cnpg.io/instanceRole=primary -o jsonpath='{.items[0].metadata.name}')
kubectl -n orders exec "$PRIMARY" -- psql -U postgres -d orders \
  -c 'select version, dirty from schema_migrations order by version;'
kubectl -n orders exec "$PRIMARY" -- psql -U postgres -d orders -c '\d orders'
```

Expected: `schema_migrations` shows the new version with `dirty = f`; `customer_note` exists and is nullable; the load generator still reports zero failures; the old pods keep serving until the new Deployment is ready.

The `orders-api-migrate` Job has `ttlSecondsAfterFinished: 600`, so read its logs within ten minutes or inspect `kubectl -n orders get jobs` right after the sync.

## Step 2 — dual-write with API v2

The next release is `v2.0.0`, which enables `/api/v2` and makes the v2 write path insert **both** `customer_name` and `customer_full_name`. v1 still writes only `customer_name`.

Follow [04-api-v2.md](04-api-v2.md) to tag `v2.0.0`, merge its promotion PR, and verify both API versions. Then generate some v2 traffic and inspect the columns:

```bash
(cd lab/loadgen && go run . -url http://api.lab.test -api v2 -rps 5 -duration 60s)
kubectl -n orders exec "$PRIMARY" -- psql -U postgres -d orders -c \
  "select count(*) filter (where customer_name is not null) as old_col,
          count(*) filter (where customer_full_name is not null) as new_col
   from orders;"
```

New rows created through v2 should have both columns populated. Rows created earlier through v1 have `customer_full_name` null.

## Step 3 — backfill existing rows

Stop the v1 write load first (Ctrl-C in its terminal), in another terminal, or keep only v2 traffic running. While v1 creates orders, it keeps inserting rows with `customer_full_name` null, so a "zero nulls" check can never converge until v1 writes stop.

Run the idempotent batch until it updates zero rows:

```bash
while true; do
  out=$(kubectl -n orders exec "$PRIMARY" -- \
    psql -U postgres -d orders -tAc \
    "WITH batch AS (SELECT id FROM orders WHERE customer_full_name IS NULL LIMIT 1000)
     UPDATE orders o SET customer_full_name = o.customer_name
     FROM batch b WHERE o.id = b.id
     RETURNING 1" | grep -c . || true)
  echo "updated=$out"
  [[ "$out" -eq 0 ]] && break
  sleep 1
done
```

Verify:

```bash
kubectl -n orders exec "$PRIMARY" -- psql -U postgres -d orders \
  -c 'select count(*) from orders where customer_full_name is null;'
```

Expected: `0`. The same SQL is in `orders-api/manual/backfill.sql`; it is safe to stop and rerun.

## Step 4 — switch reads

The published v2 code reads `COALESCE(customer_full_name, customer_name)` in `orders-api/internal/store/store.go` (`ListV2`), so it is safe before, during, and after backfill. To complete the switch in your own branch, change `ListV2` to read/filter only `customer_full_name`, release it through the normal PR -> CI -> promotion PR -> Argo flow (for example `v2.1.0`), and verify the list still returns the same records:

```bash
CP1=$(multipass info k8s-cp1 --format json | jq -r '.info["k8s-cp1"].ipv4[0]')
curl -sS -H 'Host: api.lab.test' http://$CP1/api/v2/orders
```

At this point only writes to the old column remain.

## Step 5 — stop writing the old column

The published snapshot keeps writing `customer_name` in `CreateV2`, and the initial schema declares `customer_name text NOT NULL`. Before retiring that write path in a 3.0.0 release:

1. Add a migration that relaxes the old column while both app versions can still write it:
   ```sql
   ALTER TABLE orders ALTER COLUMN customer_name DROP NOT NULL;
   ```
   Ship it through the normal PreSync flow while v2 dual-write is still live; v1 always supplies a value, so it is compatible.
2. Change the v2 store path to stop inserting `customer_name`, remove the `/api/v1` routes/handlers, update tests, and release `v3.0.0` through a branch/PR, tag, promotion PR, and Argo sync.
3. Confirm the old app image is no longer running and v1 traffic is zero.

This code change is an exercise beyond the published snapshot; do not drop the column while the current app still writes it.

## Step 6 — contract (manual gate)

Preconditions:

1. Grafana shows **zero** requests to `/api/v1` for a full soak period.
2. The release that stopped writing `customer_name` is live (Step 5).
3. A fresh CNPG backup exists (see [01-storage-cnpg.md](01-storage-cnpg.md)).

Take the backup, then run:

```bash
kubectl -n orders exec -i "$PRIMARY" -- psql -U postgres -d orders \
  < orders-api/manual/contract.sql
```

This drops `customer_name` and its index. It is irreversible; rollback is restore from backup or a forward fix. Never run `migrate down` against live traffic.

## Failed-migration drill

Add a bad migration (for example, syntax error or a constraint that fails against existing data) on a branch, merge it and its promotion PR. Argo's PreSync Job fails:

```bash
kubectl -n orders get jobs
kubectl -n orders logs job/orders-api-migrate --tail=80
kubectl -n argocd get application orders-api
kubectl -n orders get deploy orders-api
```

Expected: the migration Job fails (`backoffLimit: 0`), Argo reports a failed/OutOfSync sync, and the previous Deployment keeps serving traffic. Fix forward with a new migration/commit; do not delete the failed Job and retry blindly, and do not run `migrate down` against live traffic.

## Rollback matrix

| Step | Safe rollback |
|---|---|
| Expand migration | Revert the app/promotion PRs; an additive nullable column can stay |
| Dual-write / v2 canary | Disable the canary via an `orders-deploy` PR or revert the promotion PR; v1 still works |
| Backfill | Stop the loop; it is idempotent |
| Switch reads | Revert the app release through a PR; `customer_name` is still populated |
| Stop-writing / 3.0.0 | Revert the release through a PR; keep the relaxed column until the old binary is gone |
| Contract | Restore from backup; no online rollback |
