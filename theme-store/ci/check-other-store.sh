#!/usr/bin/env bash
# Renders the chart as a store other than the theme store, live and as a pull
# request's preview, and checks that global.store and the gateway's sectionNames
# reach what they name, and that nothing of the theme store's is left.
# Run from the chart folder: bash ci/check-other-store.sh
set -euo pipefail
cd "$(dirname "$0")/.."

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
helm template other-store . --namespace other-store-prd -f ci/other-store-values.yaml > "$tmp/prd"
helm template os-pr-1 . --namespace other-store-preview -f ci/other-store-values.yaml \
  --set global.preview.enabled=true --set global.preview.secretsFrom=other-store-preview \
  --set global.hosts.shop=pr-1.example.com --set global.hosts.spree=pr-1-spree.example.com \
  --set gateway.sectionNames.shop= > "$tmp/preview"

fail=0
is() { # is <description> <got> <expected>
  if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: expected [$3], got [$2]"; fail=1; fi
}
q() { # q <render> <kind> <name> <expression>
  yq "select(.kind == \"$2\" and .metadata.name == \"$3\")" "$tmp/$1" | yq -r "$4"
}
env() { echo ".spec.template.spec.containers[0].env[] | select(.name == \"$1\")"; }

# helm.sh/chart names the chart, not the store.
for r in prd preview; do
  is "$r: nothing of the theme store's" "$(grep -v 'helm.sh/chart: theme-store-' "$tmp/$r" | grep -v '^# Source: ' | grep -ioE 'theme.?store[a-z0-9_:./-]*|[a-z0-9@.-]*aypex[.-]tech[a-z-]*|STRIPE_[A-Z_]*' | sort -u | paste -sd, -)" ""
done

is "prd: the shop's route takes the apex listener" "$(q prd HTTPRoute other-store-other-store-shop '.spec.parentRefs[0].sectionName')" example-com-https
is "prd: Spree's route takes the shared listener" "$(q prd HTTPRoute other-store-other-store-spree '.spec.parentRefs[0].sectionName')" wildcard-example-com-https
is "prd: mail's sender" "$(q prd Deployment other-store-spree "$(env SMTP_FROM_ADDRESS) | .value")" no-reply@example.com
is "prd: its own backup folder" "$(q prd ObjectStore aws-s3 '.spec.configuration.destinationPath')" s3://backups/pg/other-store/prd
for k in TURNSTILE_SITE_KEY TURNSTILE_SECRET_KEY; do
  is "prd: the shop's $k" "$(q prd Deployment other-store-shop "$(env $k) | .valueFrom.secretKeyRef | .name + \"/\" + .key")" "other-store-shop/$k"
  is "prd: $k from the bundle" "$(q prd ExternalSecret other-store-shop ".spec.target.template.data.$k")" "{{ .shop_$(tr '[:upper:]' '[:lower:]' <<< $k) }}"
done
is "preview: no Turnstile" "$(grep -c TURNSTILE "$tmp/preview" || true)" 0
is "prd: no preview settings" "$(q prd Deployment other-store-spree '[.spec.template.spec.containers[0].env[].name | select(test("^(OTHER_STORE|PAYPAL)_"))] | length')" 0

for w in shop spree; do
  is "preview: the $w route takes the shared listener" "$(q preview HTTPRoute other-store-os-pr-1-$w '.spec.parentRefs[0].sectionName')" wildcard-example-com-https
done
is "preview: marked as one" "$(q preview Deployment os-pr-1-spree "$(env OTHER_STORE_PREVIEW) | .value")" true
is "preview: its shop's address" "$(q preview Deployment os-pr-1-spree "$(env OTHER_STORE_SHOP_URL) | .value")" https://pr-1.example.com
for k in PAYPAL_SANDBOX_CLIENT_ID PAYPAL_SANDBOX_CLIENT_SECRET; do
  is "preview: $k from the shared Secret" "$(q preview Deployment os-pr-1-spree "$(env $k) | .valueFrom.secretKeyRef | .name + \"/\" + .key")" "other-store-preview-spree/$k"
done
is "preview: its own seed, then Puma" "$(q preview Deployment os-pr-1-spree '.spec.template.spec.containers[0].command[3]')" 'bin/rails other_store:seed:preview && exec ./bin/rails server -b 0.0.0.0 -p 3000'

exit $fail
