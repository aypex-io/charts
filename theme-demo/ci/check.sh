#!/usr/bin/env bash
# Renders the chart as gitops-aypex does, once as the store (demos/store, the
# one demo Spree) and once as a theme (demos/daylight, a shop reading it), then
# checks what each needs. Run from the chart folder: bash ci/check.sh
set -euo pipefail
cd "$(dirname "$0")/.."

store=$(mktemp)
theme=$(mktemp)
err=$(mktemp)
trap 'rm -f "$store" "$theme" "$err"' EXIT
helm template store . --namespace theme-demos-prd -f ci/store-values.yaml > "$store"
helm template daylight . --namespace theme-demos-prd -f ci/theme-values.yaml > "$theme"

fail=0
pass() { echo "ok   $1"; }
miss() { echo "FAIL $1"; fail=1; }
check() { # check <rendered file> <description> <yq expression over the doc> <expected> <kind> <name>
  local got
  got=$(yq "select(.kind == \"$5\" and .metadata.name == \"$6\")" "$1" | yq -r "$3")
  if [[ "$got" == "$4" ]]; then pass "$2"; else miss "$2: expected [$4], got [$got]"; fi
}
names() { # names <rendered file> <kind>: the names of every object of that kind
  yq -r "select(.kind == \"$2\") | .metadata.name" "$1" | sort | paste -sd, -
}
only() { # only <rendered file> <description> <kind> <expected names, comma-separated>
  local got
  got=$(names "$1" "$3")
  if [[ "$got" == "$4" ]]; then pass "$2"; else miss "$2: expected [$4], got [$got]"; fi
}
refuses() { # refuses <description> <message fragment> <helm template args...>
  local d=$1 m=$2
  shift 2
  if helm template x . --namespace theme-demos-prd "$@" > /dev/null 2> "$err"; then
    miss "$d: rendered"
  elif grep -qF "$m" "$err"; then
    pass "$d"
  else
    miss "$d: failed without [$m]: $(tail -1 "$err")"
  fi
}
env() { echo ".spec.template.spec.containers[0].env[] | select(.name == \"$1\")"; }

# The store: the one demo Spree, and nothing of a theme's
only "$store" "store: Spree is its only workload" Deployment store-spree
only "$store" "store: only Spree's secrets" ExternalSecret store-spree
only "$store" "store: only Spree's route" HTTPRoute theme-demo-store-spree
only "$store" "store: its database" Cluster store-db
only "$store" "store: its volume" PersistentVolumeClaim store-storage
S=("$store" Deployment store-spree)
c() { check "${S[0]}" "store: $1" "$2" "$3" "${S[1]}" "${S[2]}"; }
c "one replica" '.spec.replicas' 1
c "starts through the image's entrypoint, which migrates" '.spec.template.spec.containers[0].command | join(" ")' 'spree-entrypoint ./bin/rails server -b 0.0.0.0 -p 3000'
c "image" '.spec.template.spec.containers[0].image' '517036156200.dkr.ecr.us-east-1.amazonaws.com/theme-demos-spree:0.1.7'
c "SPREE_HOST" "$(env SPREE_HOST) | .value" demo-spree.aypex.tech
c "DEMO_CLEAN_UP" "$(env DEMO_CLEAN_UP) | .value" yes
c "jobs run in Puma" "$(env SOLID_QUEUE_IN_PUMA) | .value" true
c "DATABASE_URL from CNPG" "$(env DATABASE_URL) | .valueFrom.secretKeyRef.name + \"/\" + .valueFrom.secretKeyRef.key" store-db-app/uri
for k in SECRET_KEY_BASE ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT MISSION_CONTROL_PASSWORD; do
  c "$k from the ExternalSecret" "$(env $k) | .valueFrom.secretKeyRef.name + \"/\" + .valueFrom.secretKeyRef.key" "store-spree/$k"
done
c "files on the volume" '.spec.template.spec.containers[0].volumeMounts[] | select(.mountPath == "/rails/storage") | .name' storage
c "the volume is the PVC" '.spec.template.spec.volumes[] | select(.name == "storage") | .persistentVolumeClaim.claimName' store-storage
c "read-only root" '.spec.template.spec.containers[0].securityContext.readOnlyRootFilesystem' true
c "memory request" '.spec.template.spec.containers[0].resources.requests.memory' 1Gi
c "memory limit" '.spec.template.spec.containers[0].resources.limits.memory' 2Gi
c "cpu request" '.spec.template.spec.containers[0].resources.requests.cpu' 250m
c "on applications nodes" '.spec.template.spec.nodeSelector.role' applications
check "$store" "store: secrets come from the bundle" '.spec.dataFrom[0].extract.key' example/theme-demos ExternalSecret store-spree
check "$store" "store: one database instance" '.spec.instances' 1 Cluster store-db
check "$store" "store: database spree" '.spec.bootstrap.initdb.database' spree Cluster store-db
check "$store" "store: no backups" '.spec | has("backup") or has("plugins")' false Cluster store-db
check "$store" "store: 5Gi of files" '.spec.resources.requests.storage' 5Gi PersistentVolumeClaim store-storage
check "$store" "store: ceph-filesystem" '.spec.storageClassName' ceph-filesystem PersistentVolumeClaim store-storage
check "$store" "store: ReadWriteMany" '.spec.accessModes[0]' ReadWriteMany PersistentVolumeClaim store-storage
check "$store" "store: the gateway may reach Spree, and only Spree" '[.spec.to[] | .kind + "/" + .name] | join(",")' Service/store-spree ReferenceGrant store-gateway-to-services

# A theme: its shop, reading the store's Spree, and nothing of the store's
only "$theme" "theme: the shop is its only workload" Deployment daylight-shop
only "$theme" "theme: only the shop's secret" ExternalSecret daylight-shop
only "$theme" "theme: only the shop's route" HTTPRoute theme-demo-daylight-shop
only "$theme" "theme: no database" Cluster ""
only "$theme" "theme: no volume" PersistentVolumeClaim ""
H=("$theme" Deployment daylight-shop)
c() { check "${H[0]}" "theme: $1" "$2" "$3" "${H[1]}" "${H[2]}"; }
c "command" '.spec.template.spec.containers[0].command | join(" ")' 'node build'
c "image" '.spec.template.spec.containers[0].image' '517036156200.dkr.ecr.us-east-1.amazonaws.com/daylight:1.2.0'
c "port" '.spec.template.spec.containers[0].ports[0].containerPort' 3000
c "ADDRESS_HEADER" "$(env ADDRESS_HEADER) | .value" CF-Connecting-IP
c "SPREE_API_URL is the store's Spree in the cluster" "$(env SPREE_API_URL) | .value" http://store-spree
c "SPREE_PUBLIC_URL is the store's public address" "$(env SPREE_PUBLIC_URL) | .value" https://demo-spree.aypex.tech
c "ORIGIN" "$(env ORIGIN) | .value" https://daylight.aypex.tech
c "SPREE_PUBLISHABLE_KEY from the ExternalSecret" "$(env SPREE_PUBLISHABLE_KEY) | .valueFrom.secretKeyRef.name + \"/\" + .valueFrom.secretKeyRef.key" daylight-shop/SPREE_PUBLISHABLE_KEY
c "liveness is TCP" '.spec.template.spec.containers[0].livenessProbe | has("tcpSocket")' true
c "readiness is TCP" '.spec.template.spec.containers[0].readinessProbe | has("tcpSocket")' true
c "no writable .next/server" '[.spec.template.spec.volumes[]? | select(.name == "next-server")] | length' 0
c "memory request" '.spec.template.spec.containers[0].resources.requests.memory' 256Mi
c "memory limit" '.spec.template.spec.containers[0].resources.limits.memory' 512Mi
c "on applications nodes" '.spec.template.spec.nodeSelector.role' applications
check "$theme" "theme: its key is its own bundle entry" '.spec.target.template.data.SPREE_PUBLISHABLE_KEY' '{{ .daylight_spree_publishable_key }}' ExternalSecret daylight-shop
check "$theme" "theme: secrets come from the bundle" '.spec.dataFrom[0].extract.key' example/theme-demos ExternalSecret daylight-shop
check "$theme" "theme: the gateway may reach the shop, and only the shop" '[.spec.to[] | .kind + "/" + .name] | join(",")' Service/daylight-shop ReferenceGrant daylight-gateway-to-services

# The routes
for r in "$store":store-spree:demo-spree.aypex.tech "$theme":daylight-shop:daylight.aypex.tech; do
  IFS=: read -r file svc host <<< "$r"
  R=(HTTPRoute "theme-demo-$svc")
  check "$file" "$svc route in gateway" '.metadata.namespace' gateway "${R[@]}"
  check "$file" "$svc host" '.spec.hostnames[0]' "$host" "${R[@]}"
  check "$file" "$svc listener" '.spec.parentRefs[0].sectionName' wildcard-aypex-tech-https "${R[@]}"
  check "$file" "$svc backend" '.spec.rules[0].backendRefs[0].name + "." + .spec.rules[0].backendRefs[0].namespace' "$svc.theme-demos-prd" "${R[@]}"
  check "$file" "$svc noindex" '.spec.rules[0].filters[] | select(.type == "ResponseHeaderModifier") | .responseHeaderModifier.set[] | select(.name == "X-Robots-Tag") | .value' 'noindex, nofollow' "${R[@]}"
done

# What a release must say
refuses "a release is the store or a theme, not both" "spree.enabled or shop.enabled, not both" -f ci/theme-values.yaml --set spree.enabled=true
refuses "a release is the store or a theme, not neither" "spree.enabled or shop.enabled, not both" -f ci/theme-values.yaml --set shop.enabled=false
refuses "a theme names its key" "externalSecrets.keys.publishableKey" -f ci/theme-values.yaml --set externalSecrets.keys.publishableKey=
refuses "a theme names the store's public address" "global.hosts.spree is required" -f ci/theme-values.yaml --set global.hosts.spree=
refuses "a theme names its own address" "global.hosts.shop is required" -f ci/theme-values.yaml --set global.hosts.shop=
refuses "the store names its public address" "global.hosts.spree is required" -f ci/store-values.yaml --set global.hosts.spree=
refuses "every release names the bundle" "externalSecrets.bundle" -f ci/store-values.yaml --set externalSecrets.bundle=

exit $fail
