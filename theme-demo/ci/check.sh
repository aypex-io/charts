#!/usr/bin/env bash
# Renders the chart as gitops-aypex demos/daylight would, then checks what the
# demo needs. Run from the chart folder: bash ci/check.sh
set -euo pipefail
cd "$(dirname "$0")/.."

out=$(mktemp)
trap 'rm -f "$out"' EXIT
helm template daylight . --namespace theme-demos-prd -f ci/default-values.yaml > "$out"

doc() { yq "select(.kind == \"$1\" and .metadata.name == \"$2\")" "$out"; }
fail=0
check() { # check <description> <yq expression over the doc> <expected> <kind> <name>
  local got
  got=$(doc "$4" "$5" | yq -r "$2")
  if [[ "$got" != "$3" ]]; then
    echo "FAIL $1: expected [$3], got [$got]"
    fail=1
  else
    echo "ok   $1"
  fi
}
env() { echo ".spec.template.spec.containers[0].env[] | select(.name == \"$1\")"; }

# The demo Spree
S=(Deployment daylight-spree)
check "spree runs one replica" '.spec.replicas' 1 "${S[@]}"
check "spree starts through the image's entrypoint, which migrates" '.spec.template.spec.containers[0].command | join(" ")' 'spree-entrypoint ./bin/rails server -b 0.0.0.0 -p 3000' "${S[@]}"
check "spree image" '.spec.template.spec.containers[0].image' '517036156200.dkr.ecr.us-east-1.amazonaws.com/theme-demos-spree:0.1.7' "${S[@]}"
check "SPREE_HOST" "$(env SPREE_HOST) | .value" daylight-spree.aypex.tech "${S[@]}"
check "DEMO_CLEAN_UP" "$(env DEMO_CLEAN_UP) | .value" yes "${S[@]}"
check "jobs run in Puma" "$(env SOLID_QUEUE_IN_PUMA) | .value" true "${S[@]}"
check "DATABASE_URL from CNPG" "$(env DATABASE_URL) | .valueFrom.secretKeyRef.name + \"/\" + .valueFrom.secretKeyRef.key" daylight-db-app/uri "${S[@]}"
for k in SECRET_KEY_BASE ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT MISSION_CONTROL_PASSWORD; do
  check "$k from the ExternalSecret" "$(env $k) | .valueFrom.secretKeyRef.name + \"/\" + .valueFrom.secretKeyRef.key" "daylight-spree/$k" "${S[@]}"
done
check "files on the volume" '.spec.template.spec.containers[0].volumeMounts[] | select(.mountPath == "/rails/storage") | .name' storage "${S[@]}"
check "the volume is the PVC" '.spec.template.spec.volumes[] | select(.name == "storage") | .persistentVolumeClaim.claimName' daylight-storage "${S[@]}"
check "read-only root" '.spec.template.spec.containers[0].securityContext.readOnlyRootFilesystem' true "${S[@]}"
check "spree memory request" '.spec.template.spec.containers[0].resources.requests.memory' 1Gi "${S[@]}"
check "spree memory limit" '.spec.template.spec.containers[0].resources.limits.memory' 2Gi "${S[@]}"
check "spree cpu request" '.spec.template.spec.containers[0].resources.requests.cpu' 250m "${S[@]}"
check "spree on applications nodes" '.spec.template.spec.nodeSelector.role' applications "${S[@]}"

# The shop
H=(Deployment daylight-shop)
check "shop command" '.spec.template.spec.containers[0].command | join(" ")' 'node build' "${H[@]}"
check "shop image" '.spec.template.spec.containers[0].image' '517036156200.dkr.ecr.us-east-1.amazonaws.com/daylight:1.2.0' "${H[@]}"
check "shop port" '.spec.template.spec.containers[0].ports[0].containerPort' 3000 "${H[@]}"
check "ADDRESS_HEADER" "$(env ADDRESS_HEADER) | .value" CF-Connecting-IP "${H[@]}"
check "SPREE_API_URL is Spree in the cluster" "$(env SPREE_API_URL) | .value" http://daylight-spree "${H[@]}"
check "SPREE_PUBLIC_URL" "$(env SPREE_PUBLIC_URL) | .value" https://daylight-spree.aypex.tech "${H[@]}"
check "ORIGIN" "$(env ORIGIN) | .value" https://daylight.aypex.tech "${H[@]}"
check "SPREE_PUBLISHABLE_KEY from the ExternalSecret" "$(env SPREE_PUBLISHABLE_KEY) | .valueFrom.secretKeyRef.name + \"/\" + .valueFrom.secretKeyRef.key" daylight-shop/SPREE_PUBLISHABLE_KEY "${H[@]}"
check "shop liveness is TCP" '.spec.template.spec.containers[0].livenessProbe | has("tcpSocket")' true "${H[@]}"
check "shop readiness is TCP" '.spec.template.spec.containers[0].readinessProbe | has("tcpSocket")' true "${H[@]}"
check "no writable .next/server" '[.spec.template.spec.volumes[]? | select(.name == "next-server")] | length' 0 "${H[@]}"
check "shop memory request" '.spec.template.spec.containers[0].resources.requests.memory' 256Mi "${H[@]}"
check "shop memory limit" '.spec.template.spec.containers[0].resources.limits.memory' 512Mi "${H[@]}"
check "shop on applications nodes" '.spec.template.spec.nodeSelector.role' applications "${H[@]}"

# The secrets
check "spree secrets come from the bundle" '.spec.dataFrom[0].extract.key' example/theme-demos ExternalSecret daylight-spree
check "the shop's key comes from the demo's own entry" '.spec.target.template.data.SPREE_PUBLISHABLE_KEY' '{{ .daylight_spree_publishable_key }}' ExternalSecret daylight-shop

# The database
check "one database instance" '.spec.instances' 1 Cluster daylight-db
check "database spree" '.spec.bootstrap.initdb.database' spree Cluster daylight-db
check "no backups" '.spec | has("backup") or has("plugins")' false Cluster daylight-db

# The volume
check "5Gi" '.spec.resources.requests.storage' 5Gi PersistentVolumeClaim daylight-storage
check "ceph-filesystem" '.spec.storageClassName' ceph-filesystem PersistentVolumeClaim daylight-storage
check "ReadWriteMany" '.spec.accessModes[0]' ReadWriteMany PersistentVolumeClaim daylight-storage

# The routes
for r in daylight-shop:daylight.aypex.tech:daylight-shop daylight-spree:daylight-spree.aypex.tech:daylight-spree; do
  IFS=: read -r name host svc <<< "$r"
  R=(HTTPRoute "theme-demo-$name")
  check "$name route in gateway" '.metadata.namespace' gateway "${R[@]}"
  check "$name host" '.spec.hostnames[0]' "$host" "${R[@]}"
  check "$name listener" '.spec.parentRefs[0].sectionName' wildcard-aypex-tech-https "${R[@]}"
  check "$name backend" '.spec.rules[0].backendRefs[0].name + "." + .spec.rules[0].backendRefs[0].namespace' "$svc.theme-demos-prd" "${R[@]}"
  check "$name noindex" '.spec.rules[0].filters[] | select(.type == "ResponseHeaderModifier") | .responseHeaderModifier.set[] | select(.name == "X-Robots-Tag") | .value' 'noindex, nofollow' "${R[@]}"
done
check "the gateway may reach the services" '.spec.from[0].namespace + "/" + .spec.to[0].kind' gateway/Service ReferenceGrant daylight-gateway-to-services

exit $fail
