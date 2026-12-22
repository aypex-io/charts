# theme-demo

One public demo of an Aypex Spree theme, such as daylight.aypex.tech. Each demo
is one release in namespace `theme-demos-prd`. The release name is the demo's
name, and it prefixes everything this chart makes.

| Part | What it is |
|---|---|
| `spree` (rails-server) | The demo Spree: the spree-starter image built by `aypex-io/theme-demos`. It has one replica, its jobs run inside Puma, and its photos live on a volume at `/rails/storage`. |
| `shop` (nextjs) | The theme's shop, built from the release zip's own Dockerfile. It runs `node build` on port 3000 and has TCP probes. |
| `<release>-db` | A one-instance CNPG cluster, database `spree`, with no backups. CNPG's `<release>-db-app` secret supplies `DATABASE_URL`. |
| `<release>-storage` | A 5Gi `ceph-filesystem` volume, ReadWriteMany. |
| Routes | `global.hosts.shop` goes to the shop and `global.hosts.spree` to all of Spree, on the gateway listener `wildcard-aypex-tech-https`. Every response carries `X-Robots-Tag: noindex, nofollow`. |
| Secrets | Read from one AWS Secrets Manager bundle, named by `externalSecrets.bundle`. |

## How it behaves

- **Migrations:** Spree migrates itself on start. Its command keeps `spree-entrypoint` in front, so the image's own `db:prepare` runs. On a new database that also seeds it and prints the first-admin link. There is no migrate job.
- **Visitor data:** every night at 03:00 UTC, `Demo::CleanUpJob` deletes what visitors left: accounts, carts and orders. The shop itself stays. It runs only where `DEMO_CLEAN_UP=yes`, which this chart sets.
- **Email:** none. The demo Spree sends no mail.

## Values gitops sets

```yaml
global:
  hosts:
    shop: daylight.aypex.tech
    spree: daylight-spree.aypex.tech
spree:
  image:
    tag: 0.1.7            # Kargo (kargo-theme-demos) rewrites this
shop:
  image:
    repository: daylight
    tag: 1.2.0            # and this
externalSecrets:
  bundle: <the bundle's name>
  keys:
    publishableKey: daylight_spree_publishable_key
```

## Check

`bash ci/check.sh` renders `ci/default-values.yaml` and checks each setting the demo depends on. PR lint runs it.
