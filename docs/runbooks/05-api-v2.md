> Superseded by [04-api-v2.md](04-api-v2.md). Kept as an older draft; follow the canonical runbook listed in `docs/README.md`.

# Runbook 05 — Breaking API v1 -> v2

## Contracts

v1 (flat):

```bash
curl -s http://api.lab.test/api/v1/orders
# {"orders":[{"id":"...","customer_name":"Ada","amount_cents":1999,...}]}
```

v2 (nested envelope):

```bash
curl -s http://api.lab.test/api/v2/orders
# {"data":[{"id":"...","customer":{"name":"Ada"},"amount":{"cents":1999,"currency":"USD"},...}],
#  "meta":{"api_version":"v2","request_id":"..."}}
```

v1 responses carry:

```
Deprecation: true
Sunset: Wed, 31 Dec 2026 23:59:59 GMT
Link: </api/v2/orders>; rel="successor-version"
```

## Release 2.0.0

The 2.0.0 binary adds `/api/v2` and leaves `/api/v1` behavior unchanged. Deploy normally:

```bash
git tag v2.0.0
git push origin v2.0.0
```

CI builds `v2.0.0-<sha>` and bumps the deploy repo. Argo syncs it with a rolling update.

Verify both versions:

```bash
curl -s -D- http://api.lab.test/api/v1/orders | head
curl -s -D- http://api.lab.test/api/v2/orders | head
```

## Simulate client migration

Run one load generator per version:

```bash
(cd lab/loadgen && go run . -url http://api.lab.test -api v1 -rps 10 -duration 30m)
(cd lab/loadgen && go run . -url http://api.lab.test -api v2 -rps 10 -duration 30m)
```

Grafana shows request rate split by `api_version`.

## Optional canary of the server release

In `values.yaml`:

```yaml
canary:
  enabled: true
  weight: 10
```

Commit, watch errors/latency per `track`, then raise 10 -> 50 -> 100. Traefik
splits traffic through the generated `orders-api-weighted` TraefikService; at
`weight: 10` it routes 90% to stable and 10% to the canary. Inspect it with:

```bash
kubectl -n orders get traefikservice orders-api-weighted -o yaml
```

## Deprecate and remove v1

1. Keep v1 available through 2.x with the `Sunset` header.
2. Watch the Grafana `api_version=v1` panel until it is zero.
3. Release 3.0.0 removes the v1 routes; CI/GitOps deploy it.
4. Run the contract migration in a later, manually synced change.

## Rollback

`git revert` the deploy-repo commit. Argo returns to the previous immutable image. Schema is additive until the contract step, so the old binary still works.
