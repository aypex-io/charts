#!/usr/bin/env bash
# Renders the chart as gitops-aypex products/theme-store/preview does for pull
# requests: two previews (ts-pr-1, ts-pr-2) in the shared theme-store-preview
# namespace, and one still waiting for its images (ts-pr-3). Each goes over prd's
# settings, as base/values.yaml puts them underneath. Checks that the releases
# don't collide, that a preview makes nothing the previews share, that it reads
# only the shared Secrets, that Spree migrates and seeds before it serves, and
# that nothing of prd is left in it. Run from the chart folder:
# bash ci/check-previews.sh
set -euo pipefail
cd "$(dirname "$0")/.."

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
err=$tmp/err
ns=theme-store-preview
# render <release> <PR number> [helm args]...: the PR's hosts, as the
# ApplicationSet passes them.
render() {
  local release=$1 n=$2; shift 2
  helm template "$release" . --namespace $ns -f ci/prd-values.yaml -f ci/preview-values.yaml \
    --set "global.hosts.shop=themes-pr-$n.aypex.tech" --set "global.hosts.spree=themes-pr-$n-spree.aypex.tech" "$@"
}

fail=0
pass() { echo "ok   $1"; }
miss() { echo "FAIL $1"; fail=1; }
is() { # is <description> <got> <expected>
  if [[ "$2" == "$3" ]]; then pass "$1"; else miss "$1: expected [$3], got [$2]"; fi
}
lines() { grep -v -- '^---$' || true; }
# rendered <file> <release> <PR number> [helm args]...: a release that doesn't
# render is a FAIL, and leaves an empty file, so the checks on it fail too.
rendered() {
  local f=$1; shift
  if render "$@" > "$f" 2> "$err"; then pass "$1 renders"; else miss "$1 renders: $(grep -m1 -i error "$err")"; : > "$f"; fi
}
q() { # q <rendered file> <kind> <name> <yq expression over the doc>
  yq "select(.kind == \"$2\" and .metadata.name == \"$3\")" "$1" | yq -r "$4"
}
on= # the render that check, count and only read
check() { # check <description> <kind> <name> <expression> <expected>
  is "$1" "$(q "$on" "$2" "$3" "$4")" "$5"
}
objects() { yq -r "select(.kind) | .kind + \"/\" + (.metadata.namespace // \"$ns\") + \"/\" + .metadata.name" "$@" | lines; }
only() { # only <release> <expected kind/namespace/name, comma-separated>
  is "$1 renders exactly [$2]" "$(objects "$on" | sort | paste -sd, -)" "$2"
}
count() { # count <release> <kind>: it renders none
  is "$1 renders no $2" "$(yq -r "select(.kind == \"$2\") | .metadata.name" "$on" | lines | wc -l | tr -d ' ')" 0
}
fails() { # fails <description> <what the error must say> <helm args>...
  local what=$1 says=$2; shift 2
  if render ts-pr-1 1 "$@" > /dev/null 2> "$err"; then
    miss "$what: rendered"
  elif grep -qF -- "$says" "$err"; then
    pass "$what"
  else
    miss "$what: failed without [$says]: $(grep -m1 -i error "$err")"
  fi
}
c=".spec.template.spec.containers[0]"
env() { echo "$c.env[] | select(.name == \"$1\")"; }
pods=".spec.template.spec | (.containers + (.initContainers // []))[]"
# Every env var read from a Secret, as NAME=secret/key, sorted.
refs() { echo "[$pods | .env[]? | select(.valueFrom.secretKeyRef) | .name + \"=\" + .valueFrom.secretKeyRef.name + \"/\" + .valueFrom.secretKeyRef.key] | sort | join(\",\")"; }
sorted() { printf '%s\n' "$@" | sort | paste -sd, -; }

registry=517036156200.dkr.ecr.us-east-1.amazonaws.com
tag=pr-1-00000042-0123456789abcdef0123456789abcdef01234567
waiting=(--set spree.enabled=false --set shop.enabled=false --set spree.image.tag= --set shop.image.tag=)
rendered "$tmp/ts-pr-1" ts-pr-1 1
rendered "$tmp/ts-pr-2" ts-pr-2 2
rendered "$tmp/ts-pr-3" ts-pr-3 3 "${waiting[@]}"

# No clashes: the three share the namespace, and their routes the gateway's.
is "no kind/namespace/name is in two releases" "$(objects "$tmp"/ts-pr-{1,2,3} | sort | uniq -d | paste -sd, -)" ""

for n in 1 2; do
  r=ts-pr-$n on=$tmp/ts-pr-$n
  shop_host=themes-pr-$n.aypex.tech spree_host=themes-pr-$n-spree.aypex.tech
  only $r "$(sorted Cluster/$ns/$r-db Deployment/$ns/$r-shop Deployment/$ns/$r-spree \
    HTTPRoute/gateway/theme-store-$r-shop HTTPRoute/gateway/theme-store-$r-spree \
    ReferenceGrant/$ns/$r-gateway-to-services Service/$ns/$r-shop Service/$ns/$r-spree \
    ServiceAccount/$ns/$r-shop ServiceAccount/$ns/$r-spree)"

  # Nothing per release that the previews share: their Secrets come from one
  # shared set, and a preview's database keeps no backups.
  for k in ExternalSecret ObjectStore ScheduledBackup; do count $r $k; done
  check "$r: db has one instance" Cluster $r-db '.spec.instances' 1
  check "$r: db 2Gi, WAL 1Gi, on ceph-block" Cluster $r-db '.spec.storage.size + " " + .spec.walStorage.size + " " + .spec.storage.storageClass + " " + .spec.walStorage.storageClass' '2Gi 1Gi ceph-block ceph-block'
  check "$r: db archives nothing" Cluster $r-db '.spec | has("plugins")' false
  check "$r: db made new" Cluster $r-db '.spec.bootstrap | keys | join(",")' initdb
  check "$r: db requests" Cluster $r-db '.spec.resources.requests | .cpu + " " + .memory' '50m 256Mi'

  # Routes and addresses: each route reaches its own release's Service.
  for w in spree shop; do
    R=(HTTPRoute theme-store-$r-$w)
    host=$([[ $w == spree ]] && echo $spree_host || echo $shop_host)
    check "$r: $w route's host" "${R[@]}" '.spec.hostnames | join(",")' $host
    check "$r: $w route's backend" "${R[@]}" '[.spec.rules[].backendRefs[] | .name + "." + .namespace + ":" + (.port | tostring)] | join(",")' "$r-$w.$ns:80"
    check "$r: $w route sends noindex" "${R[@]}" '.spec.rules[0].filters[] | select(.type == "ResponseHeaderModifier") | .responseHeaderModifier.set[] | select(.name == "X-Robots-Tag") | .value' 'noindex, nofollow'
    check "$r: $w Service is the release's own" Service $r-$w '.metadata.namespace' $ns
    check "$r: $w every env value is a string" Deployment $r-$w "[$c.env[] | select(has(\"value\")) | .value | select(tag != \"!!str\")] | length" 0
    check "$r: $w images from its preview repo" Deployment $r-$w "[$pods | .image] | unique | join(\",\")" "$registry/theme-store-$w-preview:$tag"
    check "$r: $w reads no Secret but by key" Deployment $r-$w "[$pods | .envFrom[]? | select(has(\"secretRef\"))] | length" 0
  done
  check "$r: the grant covers its own two Services" ReferenceGrant $r-gateway-to-services '[.spec.to[] | .kind + "/" + .name] | sort | join(",")' Service/$r-shop,Service/$r-spree

  # The shop
  check "$r: shop's SPREE_API_URL is its own Spree" Deployment $r-shop "$(env SPREE_API_URL) | .value" http://$r-spree
  check "$r: shop's ORIGIN" Deployment $r-shop "$(env ORIGIN) | .value" https://$shop_host
  check "$r: shop's SPREE_PUBLIC_URL" Deployment $r-shop "$(env SPREE_PUBLIC_URL) | .value" https://$spree_host
  check "$r: shop's key from the shared shop Secret, and nothing else" Deployment $r-shop "$(refs)" SPREE_PUBLISHABLE_KEY=theme-store-preview-shop/SPREE_PUBLISHABLE_KEY
  check "$r: shop requests" Deployment $r-shop "$c.resources.requests | .cpu + \" \" + .memory" '25m 128Mi'

  # Spree's env: prd's, with mail to the log and the preview's own addresses.
  spree_env() { check "$r: spree's $1" Deployment $r-spree "$(env "$1") | .value" "$2"; }
  spree_env THEME_STORE_PREVIEW true
  spree_env THEME_STORE_SHOP_URL https://$shop_host
  spree_env SPREE_HOST $spree_host
  spree_env RAILS_LOG_LEVEL info
  spree_env SMTP_FROM_ADDRESS themes@aypex.tech
  spree_env AWS_BUCKET theme-store-preview-media-eu-west-2-411653576501
  check "$r: spree sends no mail" Deployment $r-spree "[$c.env[] | select(.name | test(\"^SMTP_(HOST|PORT|USERNAME|PASSWORD)$\")) | .name] | join(\",\")" ""
  check "$r: spree's Secrets are the shared ones and its database's" Deployment $r-spree "$(refs)" "$(sorted \
    AWS_ACCESS_KEY_ID=theme-store-preview-s3/AWS_ACCESS_KEY_ID \
    AWS_SECRET_ACCESS_KEY=theme-store-preview-s3/AWS_SECRET_ACCESS_KEY \
    DATABASE_URL=$r-db-app/uri \
    SECRET_KEY_BASE=theme-store-preview-spree/SECRET_KEY_BASE \
    ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY=theme-store-preview-spree/ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY \
    ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY=theme-store-preview-spree/ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY \
    ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT=theme-store-preview-spree/ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT \
    MISSION_CONTROL_PASSWORD=theme-store-preview-spree/MISSION_CONTROL_PASSWORD \
    SHOP_PUBLISHABLE_KEY=theme-store-preview-spree/SHOP_PUBLISHABLE_KEY \
    STRIPE_TEST_PUBLISHABLE_KEY=theme-store-preview-spree/STRIPE_TEST_PUBLISHABLE_KEY \
    STRIPE_TEST_SECRET_KEY=theme-store-preview-spree/STRIPE_TEST_SECRET_KEY)"
  check "$r: spree requests, prd's limit" Deployment $r-spree "$c.resources | .requests.cpu + \" \" + .requests.memory + \" \" + .limits.memory" '100m 768Mi 2Gi'
  check "$r: 10 minutes to migrate and seed" Deployment $r-spree "$c.startupProbe | (.failureThreshold * .periodSeconds)" 600

  # Spree's command: the entrypoint migrates only when its arguments contain
  # `bin/rails server`; then the seed, and Puma only if the seed succeeded.
  cmd=$(q "$on" Deployment $r-spree "$c.command | join(\" \")")
  check "$r: spree starts through the image's entrypoint" Deployment $r-spree "$c.command[0]" spree-entrypoint
  check "$r: spree's command runs in a shell" Deployment $r-spree "$c.command[1:3] | join(\" \")" 'sh -c'
  is "$r: the entrypoint still sees bin/rails server, so it migrates" "$([[ "$cmd" == *"bin/rails server"* ]] && echo yes || echo no)" yes
  is "$r: the seed, then Puma" "$([[ "$cmd" == *"bin/rails theme_store:seed:preview"*"exec ./bin/rails server"* ]] && echo yes || echo no)" yes
  is "$r: Puma only once the seed succeeded" "$([[ "$cmd" == *"bin/rails theme_store:seed:preview && exec ./bin/rails server"* ]] && echo yes || echo no)" yes

  # Nothing of prd: its account (in its bucket's and backups' names), its hosts.
  is "$r: nothing of prd" "$(grep -o -F -e 533158516642 -e themes.aypex.tech -e themes-spree.aypex.tech "$on" | sort -u | paste -sd, -)" ""
done

# A preview waiting for its images: only its database, which is ready by the
# time they land.
on=$tmp/ts-pr-3
only ts-pr-3 Cluster/$ns/ts-pr-3-db
check "ts-pr-3: db has one instance and archives nothing" Cluster ts-pr-3-db '(.spec.instances | tostring) + " " + (.spec | has("plugins") | tostring)' '1 false'
is "ts-pr-3: nothing of prd" "$(grep -o -F -e 533158516642 -e themes.aypex.tech -e themes-spree.aypex.tech "$on" | sort -u | paste -sd, -)" ""

# Name length: Kubernetes names stop at 63 characters.
rendered "$tmp/ts-pr-99999" ts-pr-99999 99999
on=$tmp/ts-pr-99999
is "ts-pr-99999 renders objects" "$([[ $(objects "$on" | wc -l) -gt 0 ]] && echo yes || echo no)" yes
is "ts-pr-99999: every name at most 63 characters" "$(yq -r 'select((.metadata.name | length) > 63) | .kind + "/" + .metadata.name' "$on" | lines | paste -sd, -)" ""

# What a preview must say
fails "refuses a preview with no secretsFrom" "global.preview.secretsFrom is required" --set global.preview.secretsFrom=
fails "refuses secretsFrom outside a preview" "global.preview.secretsFrom is read only by a preview" --set global.preview.enabled=false
fails "refuses Spree on with no image tag" "spree.image.tag is required" --set spree.image.tag=
fails "refuses the shop on with no image tag" "shop.image.tag is required" --set shop.image.tag=

exit $fail
