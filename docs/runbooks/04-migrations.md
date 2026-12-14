> Superseded by [03-migrations.md](03-migrations.md). Kept as an older draft; follow the canonical runbook listed in `docs/README.md`.

# Runbook 04 — Live expand/contract migration

Goal: add `customer_full_name` and move reads to it while v1 keeps serving, with zero failed requests.

## Preconditions

- `orders-db` healthy with 3 instances
- `orders-api` v1 running (3 replicas)
- Grafana open on the RED dashboard

## Start load

```bash
cd lab/loadgen
go run . -url http://api.lab.test -api v1 -rps 30 -workers 8 -duration 30m
```

Keep it running in a terminal. The error count must stay zero.

## Expand

`orders-api/migrations/000002_expand.up.sql` is additive:

```sql
ALTER TABLE orders ADD COLUMN IF NOT EXISTS customer_full_name text;
```

Deploying the new app image triggers the Argo CD **PreSync** Job, which runs:

```
/app/migrate -path=/app/migrations -database $DATABASE_URL up
```

The migration job takes a Postgres advisory lock, so concurrent pods cannot race it.

Verify:

```bash
kubectl -n orders get jobs
kubectl -n orders exec -it orders-db-1 -- psql -U orders -d orders -c '\d orders'
```

Expected: `customer_full_name` exists, nullable; v1 traffic still fine.

## Dual-write canary

Set in `orders-deploy/charts/orders-api/values.yaml`:

```yaml
canary:
  enabled: true
  weight: 10
  image:
    tag: "v2.0.0-<sha>"
```

Commit and push. Argo rolls out one canary pod. The v2 binary writes both `customer_name` and `customer_full_name`, and reads `COALESCE(customer_full_name, customer_name)`.

Raise the weight 10 -> 50 -> 100 in reviewed commits; watch errors and p95 per track.

## Backfill

Run the batched SQL repeatedly until it affects zero rows:

```bash
kubectl -n orders exec -it orders-db-1 -- psql -U orders -d orders -f - <<'SQL'
WITH batch AS (
  SELECT id FROM orders WHERE customer_full_name IS NULL LIMIT 1000
)
UPDATE orders o SET customer_full_name = o.customer_name
FROM batch b WHERE o.id = b.id;
SQL
```

Check:

```bash
kubectl -n orders exec -it orders-db-1 -- psql -U orders -d orders \
  -c 'SELECT count(*) FROM orders WHERE customer_full_name IS NULL;'
```

Expected: 0.

## Switch reads and promote

Deploy the release that reads only the new column, then set `canary.enabled: false` and promote the stable image tag. v1 clients continue to work because the v1 handler contract is unchanged.

## Contract (manual gate)

Only after:

1. v1 request rate in Grafana is zero for a soak period;
2. a fresh CNPG backup exists;
3. the release that removed `/api/v1` is live.

```bash
kubectl -n orders exec -it orders-db-1 -- psql -U orders -d orders -f - <<'SQL'
ALTER TABLE orders DROP COLUMN IF EXISTS customer_name;
DROP INDEX IF EXISTS orders_customer_name_idx;
SQL
```

`manual/contract.sql` documents the same. Never run `migrate down` against live traffic.

## Rollback

- Before the contract: `git revert` the deploy-repo commit; the additive schema is compatible with v1.
- After the contract: restore from a CNPG backup or fix forward. The dropped column's data is gone.
