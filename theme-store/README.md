# theme-store

Aypex's theme store in production, as one Helm release:

- Spree (`rails-server`, jobs inside Puma), which migrates its database on start;
- the shop (SvelteKit on Node, through the `nextjs` chart);
- a two-instance CNPG database, its WAL and hourly base backups in S3;
- an HTTPRoute for each of the two hosts, and the ReferenceGrant they need;
- ExternalSecrets for all the keys. No PersistentVolumeClaim: Spree's files go to S3.

Deployed by gitops-aypex `products/theme-store/`. The same chart runs a preview of each pull
request: see [Previews](#previews).

## Values that matter

| Value | What it is |
|---|---|
| `spree.image.tag`, `shop.image.tag` | The images to run (repositories `theme-store-spree` and `theme-store-shop` in ECR). Required. |
| `global.hosts.shop`, `global.hosts.spree` | The two public hostnames, without `https://`. Required. |
| `global.media.bucket` | The S3 bucket for Spree's files. Required. |
| `robotsTag` | Sent as `X-Robots-Tag` by both routes while set. Empty once the store is open. |
| `shop.podAnnotations` | The restart marker: change an entry to restart the shop, for example after changing its publishable key. |
| `global.database.name` | The database's name. Empty means `<release>-db`, which is `theme-store-db`. Change it only for a recovery (see below). |
| `global.preview.enabled` | Off for prd. On makes the release a pull request's preview (see below). |
| `global.preview.secretsFrom` | On a preview, the prefix of the Secrets it reads, which every preview shares. Empty means the release's own, which the chart makes. Required on a preview, and refused otherwise. |
| `global.store.*`, `gateway.sectionName(s)` | Which store this is. The defaults are the theme store's: see [Another store](#another-store). |
| `spree.enabled`, `shop.enabled` | On for prd. Off renders no workload, route or grant for it, and its image tag isn't required. |

Don't set `spree.extraEnvVars`, `spree.command` or `shop.extraEnvVars` in an overlay. Each is a
template string holding all of the chart's settings for it, so setting one would lose the rest.
Overlays set maps only.

## Another store

Any store built from the same Spree and SvelteKit shop can run on this chart. It sets, as maps in
its overlay:

| Value | What it is |
|---|---|
| `global.store.name` | In the labels and the routes' names, which share the gateway's namespace |
| `global.store.envPrefix` | A preview's Spree reads `<prefix>_PREVIEW` and `<prefix>_SHOP_URL` |
| `global.store.mailFrom` | `SMTP_FROM_ADDRESS` |
| `global.store.previewSeedTask` | The rake task a preview's Spree runs before it serves |
| `global.store.previewPaymentKeys` | The payment provider's test keys, read from `<secretsFrom>-spree` |
| `global.store.turnstile` | Cloudflare Turnstile on the shop's forms. Write `shop_turnstile_site_key` and `shop_turnstile_secret_key` to the bundle before turning it on |
| `gateway.sectionName`, `gateway.sectionNames.{shop,spree}` | The listeners. An apex and its subdomains are separate ones |
| `spree.image.repository`, `shop.image.repository` | Its images |
| `externalSecrets.bundle`, `externalSecrets.s3` | Its keys |
| `database.backup.destinationPath` | Its own folder. **Two stores must never share one** |

`ci/other-store-values.yaml` is such a store, and `ci/check-other-store.sh` fails if anything of the
theme store's is left in it.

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

## Previews

Each pull request's preview is its own release, `ts-pr-<N>`, in one namespace that every preview
shares, as spree-platform's previews are. gitops-aypex `products/theme-store/preview/` deploys them.
A preview sets `global.preview.enabled`, `global.preview.secretsFrom` and its own `global.hosts`.
`ci/preview-values.yaml` is such a release.

With `global.preview.enabled` on:

- **No ExternalSecrets.** Spree and the shop read Secrets made once for every preview, outside any
  release. Each key is named after the env var that reads it:

  | Secret | Keys |
  |---|---|
  | `<secretsFrom>-spree` | `SECRET_KEY_BASE`, `ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY`, `ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY`, `ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT`, `MISSION_CONTROL_PASSWORD`, `SHOP_PUBLISHABLE_KEY`, `STRIPE_TEST_PUBLISHABLE_KEY`, `STRIPE_TEST_SECRET_KEY` |
  | `<secretsFrom>-shop` | `SPREE_PUBLISHABLE_KEY` |
  | `<secretsFrom>-s3` | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` |

  The database's secret, `<release>-db-app`, is still the release's own.
- **No backups.** The database archives no WAL, and there is no ObjectStore or ScheduledBackup.
  Size it with `database.instances`, `database.size`, `database.walSize` and
  `database.storageClass`.
- **Spree's env is prd's, with mail to the log.** It adds `THEME_STORE_PREVIEW=true`,
  `THEME_STORE_SHOP_URL=https://<global.hosts.shop>` and the three preview keys above. It drops
  `SMTP_HOST`, `SMTP_PORT`, `SMTP_USERNAME` and `SMTP_PASSWORD`. `SMTP_FROM_ADDRESS` stays. A new
  env var added for prd reaches previews too.
- **Spree seeds before it serves.** The command is
  `spree-entrypoint sh -c "bin/rails theme_store:seed:preview && exec ./bin/rails server …"`. The
  entrypoint migrates first, because its arguments still contain `bin/rails server`. Puma starts
  only if the seed succeeded, so a failed seed is a crashing pod with its message in the log.

A preview waiting for its images sets `spree.enabled` and `shop.enabled` to false. It then renders
only its database, which is ready by the time the images land.

## Check

```sh
helm dependency update
helm lint .
bash ci/check.sh
bash ci/check-previews.sh
bash ci/check-other-store.sh
```
