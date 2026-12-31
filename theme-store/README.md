# theme-store

Aypex's theme store in production, as one Helm release:

- Spree (`rails-server`, jobs inside Puma), which migrates its database on start;
- the shop (SvelteKit on Node, through the `nextjs` chart);
- a two-instance CNPG database, its WAL and hourly base backups in S3;
- an HTTPRoute for each of the two hosts, and the ReferenceGrant they need;
- ExternalSecrets for all the keys. No PersistentVolumeClaim: Spree's files go to S3.

Deployed by gitops-aypex `products/theme-store/`.

## Values that matter

| Value | What it is |
|---|---|
| `spree.image.tag`, `shop.image.tag` | The images to run (repositories `theme-store-spree` and `theme-store-shop` in ECR). Required. |
| `global.hosts.shop`, `global.hosts.spree` | The two public hostnames, without `https://`. Required. |
| `global.media.bucket` | The S3 bucket for Spree's files. Required. |
| `robotsTag` | Sent as `X-Robots-Tag` by both routes while set. Empty once the store is open. |
| `shop.podAnnotations` | The restart marker: change an entry to restart the shop, for example after changing its publishable key. |
| `global.database.name` | The database's name. Empty means `<release>-db`, which is `theme-store-db`. Change it only for a recovery (see below). |

Don't set `spree.extraEnvVars` or `shop.extraEnvVars` in an overlay: Helm
replaces a list, so all of the chart's env would be lost.

## Restoring the database

There are two ways to use a backup. Both are off by default.

- `database.restoreTest.enabled` makes a temporary copy, `<name>-restore-test`, beside the live
  database. It's made from the backups of `database.restoreTest.from` (empty means the live
  database), up to `database.restoreTest.upTo` if that's set. Nothing uses it, it saves no backups,
  and turning it off deletes it.
- `database.restoredFrom` is a real recovery. `global.database.name` gets a new name, and the
  database is made from the old one's backups, up to `database.restoredUpTo` if that's set. Spree's
  `DATABASE_URL` and the hourly backups follow the new name, so nothing else needs changing. Both
  values stay set afterwards.

Both read from `aws-s3`, where the live database saves its backups. To read from another bucket,
such as the second copy of the backups, set `database.restoreStore`: its `bucket`, its `path`, and
`secret`, the name of a Secret holding a key that can read it. The chart then renders the
ObjectStore `restore-store`. The live database goes on saving to `aws-s3`.

The new name matters because it is also the S3 folder the new database saves its backups in, so the
render fails if `restoredFrom` is the database's own name. ArgoCD never deletes a database for
leaving the chart (`Prune=false`), so the old one stays until someone removes it by hand. A Cluster
is made from a backup only once: changing these values afterwards changes nothing in it.

While `database.restoredFrom` is set, a restore test must name its database in
`database.restoreTest.from`. Use the live name once that database has its first backup, or the old
name to test the old backups. During a recovery the new database has no backups yet, and the render
can't tell a recovery under way from one finished, so it fails rather than leave ArgoCD waiting on
the test for ever.

## Check

```sh
helm dependency update
helm lint .
bash ci/check.sh
```
