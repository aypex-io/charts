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

Don't set `spree.extraEnvVars` or `shop.extraEnvVars` in an overlay: Helm
replaces a list, so all of the chart's env would be lost.

## Check

```sh
helm dependency update
helm lint .
bash ci/check.sh
```
