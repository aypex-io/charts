#!/usr/bin/env bash
# Two preview releases (shop-pr-1, shop-pr-2) share the shop-preview namespace,
# and their HTTPRoutes share the gateway namespace. Render both from
# ci/preview-values.yaml and fail if any object would collide, if a release
# renders its own ExternalSecrets, or if a route or an app's address points at
# something its own release doesn't render. Then check that a preview waiting for
# its images runs nothing, that a sync runs migrate, seed and fill before the
# apps, and that Typesense's peer-name guard holds.
set -euo pipefail
cd "$(dirname "$0")/.."

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
fail() { printf 'FAIL: %b\n' "$*" >&2; exit 1; }

render() {
  local release=$1 n=$2; shift 2
  local args=()
  for workload in web worker migrate seed rake; do
    args+=(--set "${workload}.database.host=shop-pr-${n}-db-rw")
  done
  helm template "$release" . -f ci/preview-values.yaml --namespace shop-preview \
    --set "cnpg.name=shop-pr-${n}-db" \
    --set "hostnames.admin=preview-${n}.shop.example.test" \
    --set "hostnames.api=preview-${n}-api.shop.example.test" \
    --set "hostnames.storefront={preview-${n}.shop-a.example.test,preview-${n}.shop-b.example.test}" \
    "${args[@]}" "$@"
}

render shop-pr-1 1 > "${out}/pr-1.yaml"
render shop-pr-2 2 > "${out}/pr-2.yaml"

# (a) No kind/namespace/name collides across the two releases.
# `yq e` (per document), not `ea`: eval-all joins every object onto one line.
dups=$(yq e '[.kind, (.metadata.namespace // ""), .metadata.name] | join("/")' \
  "${out}/pr-1.yaml" "${out}/pr-2.yaml" | grep -v '^---$' | sort | uniq -d)
[ -z "$dups" ] || fail "objects collide across two preview releases:\n${dups}"

for n in 1 2; do
  f="${out}/pr-${n}.yaml"

  # (b) No per-release ExternalSecrets: previews share one set.
  es=$(yq ea '[select(.kind == "ExternalSecret")] | length' "$f")
  [ "$es" = 0 ] || fail "shop-pr-${n}: renders ${es} ExternalSecrets, want 0"

  # (c) Every route points at a Service this release renders.
  services=$(yq e 'select(.kind == "Service") | .metadata.name' "$f" | grep -v '^---$' | sort -u)
  for backend in $(yq e 'select(.kind == "HTTPRoute") | .spec.rules[].backendRefs[].name' "$f" | grep -v '^---$' | sort -u); do
    grep -qx "$backend" <<<"$services" || fail "shop-pr-${n}: a route points at Service ${backend}, which this release doesn't render"
  done

  # (d) The apps' Redis and Typesense addresses are this release's own instances.
  own=$( { yq e 'select(.kind == "Dragonfly") | .spec.serviceSpec.name' "$f"
           yq e 'select(.kind == "TypesenseCluster") | .metadata.name + "-svc"' "$f"; } \
         | grep -v '^---$' | sort -u)
  hosts=$(yq e '.. | select(tag == "!!map") | select(has("name") and has("value")) | select(.name | test("^(REDIS|REDIS_CACHE|CABLE_REDIS|TYPESENSE)_URL$")) | .value' "$f" \
          | grep -v '^---$' | sed -E 's#^[a-z]+://([^:/]+).*#\1#' | sort -u)
  [ -n "$hosts" ] || fail "shop-pr-${n}: no Redis or Typesense address found to check"
  for host in $hosts; do
    grep -qx "$host" <<<"$own" || fail "shop-pr-${n}: an app uses ${host}, which isn't one of this release's own instances"
  done
done

# (e) A preview waiting for its images (every workload switched off) renders its
# database, caches and search, and nothing that pulls an app image: no
# Deployment, Job or CronJob, and no route or ReferenceGrant pointing at a
# Service that isn't there.
off="${out}/pr-off.yaml"
render shop-pr-3 3 --set web.enabled=false --set worker.enabled=false \
  --set migrate.enabled=false --set seed.enabled=false --set rake.enabled=false \
  --set fill.enabled=false --set storefront.enabled=false > "$off"
# The Job that deletes disks after the release is gone doesn't count: it runs
# only then.
pulls=$(yq ea '[select((.spec.template.spec.containers or .spec.jobTemplate)
  and .metadata.annotations["argocd.argoproj.io/hook"] != "PostDelete")] | length' "$off")
[ "$pulls" = 0 ] || fail "switched-off preview still renders ${pulls} pod-running objects"
clusters=$(yq ea '[select(.kind == "Cluster")] | length' "$off")
[ "$clusters" = 1 ] || fail "switched-off preview renders ${clusters} CNPG Clusters, want 1"
routes=$(yq ea '[select(.kind == "HTTPRoute" or .kind == "ReferenceGrant")] | length' "$off")
[ "$routes" = 0 ] || fail "switched-off preview renders ${routes} routes/ReferenceGrants, want 0"

# (f) Typesense's Raft refuses peer names of 64 characters or more. A release
# name of 14 characters fits; the chart refuses to render 15.
render shop-chart-999 4 > /dev/null || fail "a 14-character release name failed to render"
if render shop-chart-1234 4 > /dev/null 2>&1; then
  fail "a 15-character release name rendered: Typesense's peer names would be too long"
fi

# (g) The order of a sync: the database, caches and search first, then migrate,
# seed (level 1) and fill as Argo CD Sync hooks in that order, then the apps
# (wave 0), then rake (the search index) as a PostSync hook after them.
f="${out}/pr-1.yaml"
wave() { yq e "select(${1}) | .metadata.annotations[\"argocd.argoproj.io/sync-wave\"] // \"0\"" "$f" | grep -v '^---$'; }
job() { printf '.kind == "Job" and (.metadata.name | test("^shop-pr-1-%s-"))' "$1"; }
cluster=$(wave '.kind == "Cluster"')
migrate=$(wave "$(job migrate)"); seed=$(wave "$(job seed)"); fill=$(wave "$(job fill)")
[ "$cluster" -lt "$migrate" ] && [ "$migrate" -lt "$seed" ] && [ "$seed" -lt "$fill" ] && [ "$fill" -lt 0 ] \
  || fail "want Cluster < migrate < seed < fill < 0, got ${cluster} ${migrate} ${seed} ${fill}"
for w in $(wave '.kind == "Pooler" or .kind == "Database"'); do
  [ "$w" -lt "$migrate" ] || fail "a Pooler or Database is in wave ${w}, not before migrate (${migrate})"
done
# The Jobs need Redis, and Argo CD can't tell when a Dragonfly is ready: it must
# start no later than the Cluster, so that it comes up while Argo CD waits for it.
for w in $(wave '.kind == "Dragonfly" or .kind == "TypesenseCluster" or .kind == "NetworkPolicy"'); do
  [ "$w" -le "$cluster" ] || fail "a Dragonfly, Typesense or NetworkPolicy is in wave ${w}, after the Cluster (${cluster})"
done
for w in $(wave '.kind == "Deployment"'); do
  [ "$w" = 0 ] || fail "an app is in wave ${w}, want 0"
done
for name in migrate seed fill; do
  hook=$(yq e "select($(job "$name")) | .metadata.annotations[\"argocd.argoproj.io/hook\"]" "$f" | grep -v '^---$')
  [ "$hook" = Sync ] || fail "${name} is not an Argo CD Sync hook (got '${hook}')"
done
rake=$(yq e "select($(job rake)) | .metadata.annotations[\"helm.sh/hook\"]" "$f" | grep -v '^---$')
[[ "$rake" == *post-install* ]] || fail "rake is not a post-install hook (got '${rake}'), so it would not run after the apps"
cmd=$(yq e "select($(job fill)) | .spec.template.spec.containers[0].command | join(\" \")" "$f" | grep -v '^---$')
[ "$cmd" = "sh -c bundle exec rails shop:fill" ] || fail "fill runs '${cmd}', not the overlay's command"

# (h) fill switched on without a command doesn't render.
if render shop-pr-5 5 --set-json 'fill.command=[]' > /dev/null 2>&1; then
  fail "fill rendered with no command"
fi

# (i) Deleting the release also deletes its leftover disks, and no one else's:
# every object of that step runs only after the release is deleted, its Job names
# exactly this release's Redis and search instances, and it may only list and
# delete disks.
for n in 1 2; do
  f="${out}/pr-${n}.yaml"
  dd="shop-pr-${n}-delete-disks"
  hooks=$(yq e "select(.metadata.name == \"${dd}\") | .metadata.annotations[\"argocd.argoproj.io/hook\"]" "$f" | grep -v '^---$' | sort -u)
  [ "$hooks" = PostDelete ] || fail "shop-pr-${n}: the disk clean-up isn't only PostDelete hooks (got '${hooks}')"
  kinds=$(yq e "select(.metadata.name == \"${dd}\") | .kind" "$f" | grep -v '^---$' | sort | tr '\n' ' ')
  [ "$kinds" = "Job Role RoleBinding ServiceAccount " ] || fail "shop-pr-${n}: the disk clean-up renders '${kinds}'"
  sel=$(yq e "select(.kind == \"Job\" and .metadata.name == \"${dd}\") | .spec.template.spec.containers[0].args[0]" "$f" | grep -o "app in ([^)]*)")
  want="app in (shop-pr-${n}-redis-queue,shop-pr-${n}-redis-cache,shop-pr-${n}-redis-cable,shop-pr-${n}-typesense-sts)"
  [ "$sel" = "$want" ] || fail "shop-pr-${n}: the disk clean-up selects '${sel}', want '${want}'"
  rules=$(yq e -o=json -I=0 "select(.kind == \"Role\" and .metadata.name == \"${dd}\") | .rules" "$f")
  [ "$rules" = '[{"apiGroups":[""],"resources":["persistentvolumeclaims"],"verbs":["list","delete"]}]' ] \
    || fail "shop-pr-${n}: the disk clean-up may do more than list and delete disks: ${rules}"
done

# (j) The disk clean-up refuses to render without sharedNamespace.
if render shop-pr-6 6 --set sharedNamespace=false > /dev/null 2>&1; then
  fail "the disk clean-up rendered without sharedNamespace"
fi

echo "OK: two preview releases render without collisions, in order; a switched-off one runs nothing"
