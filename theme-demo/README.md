# theme-demo

The public demos of Aypex Spree themes, such as daylight.aypex.tech. One Spree,
the store, holds every demo's products and is upgraded in one place. Each theme
is a shop on its own address that reads it. All of them are releases in
namespace `theme-demos-prd`, and the release name prefixes everything this chart
makes.

A release is one of two things:

- **The store** (`spree.enabled: true`), release `store`.
- **A theme** (`shop.enabled: true`), released under the theme's name, such as `daylight`.

A release that sets both, or neither, fails to render.

| Part | Mode | What it is |
|---|---|---|
| `spree` (rails-server) | store | The demo Spree: the spree-starter image built by `aypex-io/theme-demos`. It has one replica, its jobs run inside Puma, and its photos live on a volume at `/rails/storage`. |
| `<release>-db` | store | A one-instance CNPG cluster, database `spree`, with no backups. CNPG's `<release>-db-app` secret supplies `DATABASE_URL`. |
| `<release>-storage` | store | A 5Gi `ceph-filesystem` volume, ReadWriteMany. |
| `shop` (nextjs) | theme | The theme's shop, built from its release zip's own Dockerfile. It runs `node build` on port 3000, has TCP probes, and reaches the store's Spree in the cluster at `http://<global.storeRelease>-spree`. |
| Route | both | The store's `global.hosts.spree` goes to all of Spree; a theme's `global.hosts.shop` goes to its shop. Both use the gateway listener `wildcard-aypex-tech-https`, and every response carries `X-Robots-Tag: noindex, nofollow`. |
| Secrets | both | Read from one AWS Secrets Manager bundle, named by `externalSecrets.bundle`. The store reads the Spree keys; each theme reads its own publishable key. |

## How it behaves

- **Migrations:** Spree migrates itself on start. Its command keeps `spree-entrypoint` in front, so the image's own `db:prepare` runs. On a new database that also seeds it and prints the first-admin link. There is no migrate job.
- **Which products a theme shows:** its publishable key's sales channel, set in Spree. A product can be in several channels.
- **Visitor data:** every night at 03:00 UTC, `Demo::CleanUpJob` deletes what visitors left: accounts, carts and orders. The products stay. It runs only where `DEMO_CLEAN_UP=yes`, which this chart sets on the store.
- **Email:** none. The demo Spree sends no mail.

## Values gitops sets

The store, `demos/store`:

```yaml
global:
  hosts:
    spree: demo-spree.aypex.tech
spree:
  enabled: true
  image:
    tag: 0.1.7            # Kargo (kargo-theme-demos) rewrites this
externalSecrets:
  bundle: <the bundle's name>
```

A theme, `demos/daylight`:

```yaml
global:
  hosts:
    shop: daylight.aypex.tech
    spree: demo-spree.aypex.tech
shop:
  enabled: true
  image:
    repository: daylight
    tag: 1.2.0            # Kargo rewrites this
externalSecrets:
  bundle: <the bundle's name>
  keys:
    publishableKey: daylight_spree_publishable_key
```

## Check

`bash ci/check.sh` renders `ci/store-values.yaml` as the store and `ci/theme-values.yaml` as a theme, checks each setting the demos depend on, and checks that a release missing a required setting fails. PR lint runs it.
