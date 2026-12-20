# spree-platform

Umbrella chart for the Aypex Spree commerce platform: the Spree backend
(`rails-server` aliased as `web` + `worker`, `rails-task` as `migrate`/`seed`/
`rake`), the Next.js storefront and an optional Payload CMS (`nextjs`), a shared CNPG
Postgres cluster, and dedicated Dragonfly instances (`redis-queue` /
`redis-cache` / `redis-cable`). Multi-tenant — consumed by gitops with
per-customer overlays (`customers/<slug>/{base,stg,prd}/values.yaml`).

## Runbooks

- [Dragonfly queue persistence & Sidekiq worker liveness](./docs/runbook-dragonfly-persistence-and-sidekiq-liveness.md)
  — durable single-master snapshot-PVC queue + the heartbeat-freshness worker
  liveness probe: design, config, verification (pod-delete survival test), the
  Kargo promote step, and the pitfalls each cost a release.

## Subcharts / aliases

| Alias | Subchart | Workload |
|---|---|---|
| `web` | `rails-server` | Spree puma (HTTP, `/up` probe) |
| `worker` | `rails-server` | Sidekiq (no HTTP; file-freshness liveness probe) |
| `migrate` / `seed` / `rake` | `rails-task` | one-shot Jobs (Helm hooks, or Argo CD Sync hooks: see below) |
| `fill` | `rails-task` | a second seeding step, off by default (see below) |
| `storefront` / `cms` | `nextjs` | Next.js Deployments |

`cms.enabled: false` runs the shop without Payload. See the note on it in
`values.yaml` for the database entries to drop at the same time.

**Workload switches:** `web.enabled`, `worker.enabled`, `migrate.enabled`,
`seed.enabled`, `rake.enabled` and `storefront.enabled` turn each workload on or
off. All default to on, and a production overlay sets none of them. An environment
whose images are still being built starts with all of them off, so only its
database, caches and search exist. The routes follow `web.enabled` and
`storefront.enabled`, and the ReferenceGrant goes when no route is left, so its
hosts answer 404 instead of pointing the gateway at a Service that isn't there.
Its overlay turns them on together, with the image tags, once the images exist.
Turning a switch off on a live release deletes that workload.

**Several releases in one namespace (previews):** `sharedNamespace: true` makes
every name this chart chooses itself start with the release's: the Dragonfly
instances and their Services (`<release>-redis-queue`), Typesense
(`<release>-typesense`, Service `<release>-typesense-svc`), the Dragonfly
NetworkPolicies, the ReferenceGrant and the CNPG Database and ObjectStore. Off by
default, so a release alone in its namespace keeps its fixed names. The overlay
that turns it on also:

- blanks `fullnameOverride` on `web`, `worker`, `migrate`, `seed`, `rake` and
  `storefront`, so they are named `<release>-web` and so on. The routes follow.
- writes the apps' addresses with the release name, which the subcharts' `tpl`
  fills in, e.g. `redis://{{ .Release.Name }}-redis-queue:6379/0`.
- sets its own `cnpg.name` and each workload's `database.host`.
- sets `externalSecrets.asmKeys.bundle` and `.spreeS3` to `""`. The Secrets keep
  the customer's names, so in a shared namespace they are rendered once, outside
  the releases.

Typesense's Raft refuses peer names of 64 characters or more, so in a shared
namespace the release name can be at most 14 characters; the chart refuses to
render a longer one. `ci/preview-values.yaml` is such a release, and
`bash ci/check-preview-releases.sh` (run in CI) renders two of them and fails on
any shared name.

**A second seeding step:** `fill` is a Job that runs a command the overlay
gives, after `seed`, for an environment filled with more than `db:seed` (a
preview: real shop settings, then made-up test data). Off by default and never
on in production; the chart refuses to render it without a command. Every sync
runs it, so the command must be safe to run again.

**Migrating before the apps start:** by default `migrate`, `seed` and `rake` are
Helm hooks, which Argo CD runs after the new pods (PostSync). An overlay can run
them first instead, as revue-platform does, by making them Argo CD Sync hooks:

```yaml
migrate: {hook: "", argocd: {hook: Sync, syncWave: "-5"}}
seed:    {hook: "", argocd: {hook: Sync, syncWave: "-4"}}
fill:    {hook: "", argocd: {hook: Sync, syncWave: "-3"}}
```

The apps (wave 0) then start only after those finish, and `rake` stays a
PostSync hook after the apps. While `migrate.argocd.hook` is set, the chart puts
what the Jobs use in earlier waves: the CNPG ObjectStore (-9); the Cluster, the
Dragonfly instances, their policies and Typesense (-8); then the Pooler and
Databases (-7). The Jobs need Redis: on a new database `db:prepare` runs the
seeds, which queue Sidekiq jobs. Argo CD waits for the CNPG Cluster to be
healthy, but has no health check for Dragonfly or Typesense, so it can't wait for
those. They start in the Cluster's wave, while Argo CD waits about a minute for
the Cluster, but nothing guarantees they are ready in time, and a retry is no
fallback: when the first `db:prepare` on a new database fails partway, the retry
leaves the seeds' defaults half made. So the overlay must also make `migrate`
wait until Redis answers, for instance with an init container (`initContainers`).
A release that doesn't set `migrate.argocd.hook` renders as before.

**Deleting a preview's leftover disks:** the Redis queue and search keep their
disks when they are deleted, because their operators give the disks no owner.
`deleteDisksAfterRelease.enabled: true` adds a Job that Argo CD runs after it has
deleted the release (a PostDelete hook; plain Helm runs it as post-delete). It
deletes the disks labelled with this release's `redis-queue`, `redis-cache`,
`redis-cable` and `typesense` instances, and nothing else, with a Role that may
only list and delete disks. Off by default, and the chart refuses to render it
without `sharedNamespace`: it is for previews, never for a shop whose data must
outlive its release. If the Job fails, Argo CD keeps the App, marked as deleting,
until it succeeds.

The `redis-queue` / `redis-cache` / `redis-cable` Dragonfly instances and the
CNPG cluster are defined directly in this chart's `templates/`.

## Versioning

Bump `version:` in `Chart.yaml`, merge, then tag `spree-platform-vX.Y.Z` — the
GitHub Action publishes to `oci://ghcr.io/aypex-io/charts/`. Kargo's Warehouse
picks up the new version and promotes it (stg auto, prd manual gate).
