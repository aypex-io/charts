#!/usr/bin/env bash
# Renders the chart as gitops-aypex products/theme-store does for prd and checks
# what the store depends on: Spree, the shop, the database and its backups, the
# two routes and the grant. Then the ways to restore the database from those
# backups, and the restores it refuses. Run from the chart folder: bash ci/check.sh
set -euo pipefail
cd "$(dirname "$0")/.."

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
prd=$tmp/prd open=$tmp/open err=$tmp/err
helm template t . --namespace theme-store-prd -f ci/prd-values.yaml > "$prd"
# Opening day: the same release with robotsTag turned off.
helm template t . --namespace theme-store-prd -f ci/prd-values.yaml --set robotsTag= > "$open"
# The restores below are rendered as gitops-aypex names the release, so their
# names are the real ones: the database is theme-store-db.
render() { helm template theme-store . --namespace theme-store-prd -f ci/prd-values.yaml "$@"; }

fail=0
pass() { echo "ok   $1"; }
miss() { echo "FAIL $1"; fail=1; }
is() { # is <description> <got> <expected>
  if [[ "$2" == "$3" ]]; then pass "$1"; else miss "$1: expected [$3], got [$2]"; fi
}
q() { # q <rendered file> <kind> <name> <yq expression over the doc>
  yq "select(.kind == \"$2\" and .metadata.name == \"$3\")" "$1" | yq -r "$4"
}
on=$prd # the render that check and only read
check() { # check <description> <kind> <name> <expression> <expected>
  is "$1" "$(q "$on" "$2" "$3" "$4")" "$5"
}
only() { # only <kind> <expected names, comma-separated>
  is "${1}s are exactly [$2]" "$(yq -r "select(.kind == \"$1\") | .metadata.name" "$on" | grep -v -- '^---$' | sort | paste -sd, -)" "$2"
}
fails() { # fails <description> <what the error must say> <render args>...
  local what=$1 says=$2; shift 2
  if render "$@" > /dev/null 2> "$err"; then
    miss "$what: rendered"
  elif grep -qF -- "$says" "$err"; then
    pass "$what"
  else
    miss "$what: failed without [$says]: $(tail -1 "$err")"
  fi
}
refuses() { # refuses <value>: with it emptied, the render fails and names it
  fails "refuses an empty $1" "$1 is required" --set "$1="
}
c=".spec.template.spec.containers[0]"
env() { echo "$c.env[] | select(.name == \"$1\")"; }
spree() { check "spree: $1" Deployment t-spree "$2" "$3"; }
shop() { check "shop: $1" Deployment t-shop "$2" "$3"; }
spree_env() { spree "$1" "$(env "$1") | .value" "$2"; }
shop_env() { shop "$1" "$(env "$1") | .value" "$2"; }
ref() { echo "$(env "$1") | .valueFrom.secretKeyRef.name + \"/\" + .valueFrom.secretKeyRef.key"; }

only Deployment t-shop,t-spree
only Service t-shop,t-spree
only ExternalSecret t-cnpg-backup,t-s3,t-shop,t-spree
only Cluster t-db
only ObjectStore aws-s3
only ScheduledBackup t-db-backup
only HTTPRoute theme-store-t-shop,theme-store-t-spree
only ReferenceGrant t-gateway-to-services
only PersistentVolumeClaim ""

for d in t-spree t-shop; do
  check "$d: one replica" Deployment $d '.spec.replicas' 1
  check "$d: surge rollout" Deployment $d '.spec.strategy | .type + " " + (.rollingUpdate.maxUnavailable | tostring) + " " + (.rollingUpdate.maxSurge | tostring)' 'RollingUpdate 0 1'
  check "$d: on applications nodes" Deployment $d '.spec.template.spec.nodeSelector.role' applications
  check "$d: uid 1000" Deployment $d "$c.securityContext.runAsUser" 1000
  check "$d: non-root" Deployment $d "$c.securityContext.runAsNonRoot" true
  check "$d: read-only root" Deployment $d "$c.securityContext.readOnlyRootFilesystem" true
  check "$d: every env value is a string" Deployment $d "[$c.env[] | select(has(\"value\")) | .value | select(tag != \"!!str\")] | length" 0
  check "$d: no PVC volume" Deployment $d '[.spec.template.spec.volumes[] | select(has("persistentVolumeClaim"))] | length' 0
  check "$d: no STORAGE_ROOT, no DEMO_CLEAN_UP" Deployment $d "[$c.env[] | select(.name == \"STORAGE_ROOT\" or .name == \"DEMO_CLEAN_UP\")] | length" 0
done

# Spree
spree "image" "$c.image" 517036156200.dkr.ecr.us-east-1.amazonaws.com/theme-store-spree:0.1.7
spree "starts through the image's entrypoint, which migrates" "$c.command | join(\" \")" 'spree-entrypoint ./bin/rails server -b 0.0.0.0 -p 3000'
spree_env SPREE_HOST themes-spree.aypex.tech
spree_env SOLID_QUEUE_IN_PUMA true
spree_env MISSION_CONTROL_USER admin
spree "DATABASE_URL from CNPG" "$(ref DATABASE_URL)" t-db-app/uri
for k in SECRET_KEY_BASE ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT MISSION_CONTROL_PASSWORD SMTP_PASSWORD; do
  spree "$k from the ExternalSecret" "$(ref $k)" "t-spree/$k"
done
spree_env SMTP_HOST smtp.resend.com
spree_env SMTP_PORT 587
spree_env SMTP_USERNAME resend
spree_env SMTP_FROM_ADDRESS themes@aypex.tech
spree_env AWS_REGION eu-west-2
spree_env AWS_BUCKET theme-store-media-eu-west-2-533158516642
for k in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY; do
  spree "$k from the store's IAM user" "$(ref $k)" "t-s3/$k"
done
spree "memory request" "$c.resources.requests.memory" 1Gi
spree "memory limit" "$c.resources.limits.memory" 2Gi
spree "cpu request" "$c.resources.requests.cpu" 250m
spree "port" "$c.ports[0].containerPort" 3000
for m in /tmp /rails/tmp; do
  spree "$m is writable" "$c.volumeMounts[] | select(.mountPath == \"$m\") | .name as \$n | \$n" "$([[ $m == /tmp ]] && echo tmp || echo rails-tmp)"
done
spree "tmp volumes are emptyDirs" '[.spec.template.spec.volumes[] | select(has("emptyDir")) | .name] | sort | join(",")' rails-tmp,tmp
spree "ruby's tmpdir is prepared" '.spec.template.spec.initContainers[0].image' 517036156200.dkr.ecr.us-east-1.amazonaws.com/theme-store-spree:0.1.7
spree "5 minutes to migrate" "$c.startupProbe | (.failureThreshold * .periodSeconds)" 300

# The shop
shop "image" "$c.image" 517036156200.dkr.ecr.us-east-1.amazonaws.com/theme-store-shop:0.1.9
shop "command" "$c.command | join(\" \")" 'node build'
shop "port" "$c.ports[0].containerPort" 3000
shop_env ORIGIN https://themes.aypex.tech
shop_env ADDRESS_HEADER CF-Connecting-IP
shop_env SPREE_API_URL http://t-spree
shop_env SPREE_PUBLIC_URL https://themes-spree.aypex.tech
shop "SPREE_PUBLISHABLE_KEY from the ExternalSecret" "$(ref SPREE_PUBLISHABLE_KEY)" t-shop/SPREE_PUBLISHABLE_KEY
for p in livenessProbe readinessProbe; do
  shop "$p is TCP" "$c.$p | (has(\"tcpSocket\") | tostring) + \" \" + (has(\"httpGet\") | tostring)" 'true false'
done
shop "no startup HTTP probe" "$c.startupProbe.httpGet // \"none\"" none
shop "memory request" "$c.resources.requests.memory" 256Mi
shop "memory limit" "$c.resources.limits.memory" 512Mi
shop "restart marker reaches the pod" '.spec.template.metadata.annotations."aypex.tech/restarted"' example
shop "/tmp is writable" "$c.volumeMounts[] | select(.mountPath == \"/tmp\") | .name" tmp

# Secrets
for e in t-spree t-shop t-s3 t-cnpg-backup; do
  check "$e: the cluster's secret store" ExternalSecret $e '.spec.secretStoreRef | .kind + "/" + .name' ClusterSecretStore/cluster-secret-store
  check "$e: before the workloads" ExternalSecret $e '.metadata.annotations."argocd.argoproj.io/sync-wave"' -10
done
check "spree: secrets from the store's bundle" ExternalSecret t-spree '.spec.dataFrom[0].extract.key' N27a/theme-store
for p in SECRET_KEY_BASE:spree_secret_key_base \
  ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY:spree_active_record_encryption_primary_key \
  ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY:spree_active_record_encryption_deterministic_key \
  ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT:spree_active_record_encryption_key_derivation_salt \
  MISSION_CONTROL_PASSWORD:spree_mission_control_password \
  SMTP_PASSWORD:smtp_password; do
  check "spree: ${p%:*} is ${p#*:}" ExternalSecret t-spree ".spec.target.template.data.${p%:*}" "{{ .${p#*:} }}"
done
check "shop: secrets from the store's bundle" ExternalSecret t-shop '.spec.dataFrom[0].extract.key' N27a/theme-store
shop "no Turnstile unless asked for" "[$c.env[].name | select(test(\"TURNSTILE\"))] | length" 0
check "shop: only its publishable key" ExternalSecret t-shop '.spec.target.template.data | to_entries | map(.key + "=" + .value) | join(",")' 'SPREE_PUBLISHABLE_KEY={{ .shop_spree_publishable_key }}'
for e in t-s3:IAM/theme-store t-cnpg-backup:IAM/cnpg; do
  for k in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY; do
    check "${e%:*}: $k from ${e#*:}" ExternalSecret "${e%:*}" ".spec.data[] | select(.secretKey == \"$k\") | .remoteRef.key + \" \" + .remoteRef.property" "${e#*:} $k"
  done
done

# The database and its backups
check "db: two instances" Cluster t-db '.spec.instances' 2
check "db: ceph-block-r1" Cluster t-db '.spec.storage.storageClass + " " + .spec.walStorage.storageClass' 'ceph-block-r1 ceph-block-r1'
check "db: never both on one node" Cluster t-db '.spec.affinity | (.enablePodAntiAffinity | tostring) + " " + .topologyKey + " " + .podAntiAffinityType' 'true kubernetes.io/hostname required'
check "db: postgres 18.7 by digest" Cluster t-db '.spec.imageName' ghcr.io/cloudnative-pg/postgresql:18.7-202611201711-standard-trixie@sha256:5827829071060876c4029650c04183e4ee562da3ebb9e88c914d67c8dc8669d6
check "db: database spree, owned by spree" Cluster t-db '.spec.bootstrap.initdb | .database + " " + .owner' 'spree spree'
check "db: made new, not from a backup" Cluster t-db '(.spec.bootstrap | keys | join(",")) + " " + (.spec | has("externalClusters") | tostring)' 'initdb false'
check "db: barman-cloud archives the WAL" Cluster t-db '.spec.plugins[] | .name + " " + (.isWALArchiver | tostring) + " " + .parameters.barmanObjectName' 'barman-cloud.cloudnative-pg.io true aws-s3'
check "db: before Spree, after its backup target" Cluster t-db '.metadata.annotations."argocd.argoproj.io/sync-wave"' -8
check "db: never pruned" Cluster t-db '.metadata.annotations."argocd.argoproj.io/sync-options"' Prune=false
check "backups: before the database" ObjectStore aws-s3 '.metadata.annotations."argocd.argoproj.io/sync-wave"' -9
check "backups: path" ObjectStore aws-s3 '.spec.configuration.destinationPath' s3://data-backups-eu-west-2-533158516642/pg/theme-store/prd
check "backups: credentials" ObjectStore aws-s3 '.spec.configuration.s3Credentials | .accessKeyId.name + "/" + .accessKeyId.key + " " + .secretAccessKey.name + "/" + .secretAccessKey.key' 't-cnpg-backup/AWS_ACCESS_KEY_ID t-cnpg-backup/AWS_SECRET_ACCESS_KEY'
check "backups: kept 14 days" ObjectStore aws-s3 '.spec.retentionPolicy' 14d
check "backups: WAL gzipped" ObjectStore aws-s3 '.spec.configuration.wal.compression' gzip
check "backups: hourly" ScheduledBackup t-db-backup '.spec.schedule' '0 0 * * * *'
check "backups: through the plugin" ScheduledBackup t-db-backup '.spec.method + " " + .spec.pluginConfiguration.name' 'plugin barman-cloud.cloudnative-pg.io'
check "backups: of this database" ScheduledBackup t-db-backup '.spec.cluster.name' t-db

# The routes
for r in t-spree:themes-spree.aypex.tech t-shop:themes.aypex.tech; do
  IFS=: read -r svc host <<< "$r"
  R=(HTTPRoute "theme-store-$svc")
  check "$svc route in gateway" "${R[@]}" '.metadata.namespace' gateway
  check "$svc host" "${R[@]}" '.spec.hostnames | join(",")' "$host"
  check "$svc listener" "${R[@]}" '.spec.parentRefs[0] | .name + " " + .sectionName' 'main wildcard-aypex-tech-https'
  check "$svc backend" "${R[@]}" '.spec.rules[0].backendRefs[0] | .name + "." + .namespace + ":" + (.port | tostring)' "$svc.theme-store-prd:80"
  check "$svc noindex while robotsTag is set" "${R[@]}" '.spec.rules[0].filters[] | select(.type == "ResponseHeaderModifier") | .responseHeaderModifier.set[] | select(.name == "X-Robots-Tag") | .value' 'noindex, nofollow'
  is "$svc no filter once robotsTag is empty" "$(q "$open" "${R[@]}" '.spec.rules[0] | has("filters")')" false
done
check "the gateway may reach the two Services, and only those" ReferenceGrant t-gateway-to-services '[.spec.to[] | .kind + "/" + .name] | sort | join(",")' Service/t-shop,Service/t-spree
check "only routes in gateway may" ReferenceGrant t-gateway-to-services '[.spec.from[] | .kind + "@" + .namespace] | join(",")' HTTPRoute@gateway

# What a release must say
for v in global.hosts.shop global.hosts.spree global.media.bucket spree.image.tag shop.image.tag; do
  refuses "$v"
done

# Restoring the database. A real recovery: the database gets a new name and is
# made from the old one's backups, and everything that named it follows.
recover=(--set global.database.name=theme-store-db-2 --set database.restoredFrom=theme-store-db)
on=$tmp/recovered; render "${recover[@]}" > "$on"
db=(Cluster theme-store-db-2)
only Cluster theme-store-db-2
check "recovery: from a backup, not initdb" "${db[@]}" '.spec.bootstrap | keys | join(",")' recovery
check "recovery: theme-store-db's backups in aws-s3" "${db[@]}" '.spec.bootstrap.recovery.source as $s | .spec.externalClusters[] | select(.name == $s) | .plugin.name + " " + .plugin.parameters.barmanObjectName + " " + .plugin.parameters.serverName' 'barman-cloud.cloudnative-pg.io aws-s3 theme-store-db'
check "recovery: database spree, owned by spree" "${db[@]}" '.spec.bootstrap.recovery | .database + " " + .owner' 'spree spree'
check "recovery: up to the newest change saved" "${db[@]}" '.spec.bootstrap.recovery | .source + " " + (has("recoveryTarget") | tostring)' 'backup false'
check "recovery: archives its WAL to aws-s3, in a folder of its own name" "${db[@]}" '.spec.plugins[] | .name + " " + (.isWALArchiver | tostring) + " " + .parameters.barmanObjectName + " " + (.parameters.serverName // "own")' 'barman-cloud.cloudnative-pg.io true aws-s3 own'
check "recovery: never pruned" "${db[@]}" '.metadata.annotations."argocd.argoproj.io/sync-options"' Prune=false
check "recovery: Spree's DATABASE_URL follows the name" Deployment theme-store-spree "$(ref DATABASE_URL)" theme-store-db-2-app/uri
only ScheduledBackup theme-store-db-2-backup
check "recovery: backups of the new database" ScheduledBackup theme-store-db-2-backup '.spec.cluster.name' theme-store-db-2
only ObjectStore aws-s3
on=$tmp/recovered-up-to; render "${recover[@]}" --set database.restoredUpTo=2026-12-28T14:30:00Z > "$on"
check "recovery: up to restoredUpTo" "${db[@]}" '.spec.bootstrap.recovery.recoveryTarget.targetTime' 2026-12-28T14:30:00Z

# A restore test: a temporary copy beside the live database, which it never touches.
base=$tmp/base; render > "$base"
on=$tmp/restore-test; render --set database.restoreTest.enabled=true > "$on"
t=(Cluster theme-store-db-restore-test)
from='.spec.bootstrap.recovery.source as $s | .spec.externalClusters[] | select(.name == $s) | .plugin.name + " " + .plugin.parameters.barmanObjectName + " " + .plugin.parameters.serverName'
only Cluster theme-store-db,theme-store-db-restore-test
check "restore test: one instance, no PDB" "${t[@]}" '(.spec.instances | tostring) + " " + (.spec.enablePDB | tostring)' '1 false'
check "restore test: theme-store-db's backups in aws-s3" "${t[@]}" "$from" 'barman-cloud.cloudnative-pg.io aws-s3 theme-store-db'
check "restore test: database spree, owned by spree" "${t[@]}" '.spec.bootstrap.recovery | .database + " " + .owner' 'spree spree'
check "restore test: up to the newest change saved" "${t[@]}" '.spec.bootstrap.recovery | .source + " " + (has("recoveryTarget") | tostring)' 'backup false'
check "restore test: archives nothing" "${t[@]}" '.metadata.name + " " + (.spec | has("plugins") | tostring)' 'theme-store-db-restore-test false'
only ScheduledBackup theme-store-db-backup
check "restore test: with the live database" "${t[@]}" '.metadata.annotations."argocd.argoproj.io/sync-wave"' -8
check "restore test: deleted when turned off" "${t[@]}" '.metadata.name + " " + (.metadata.annotations."argocd.argoproj.io/sync-options" // "prunable")' 'theme-store-db-restore-test prunable'
others='select(.metadata.name != "theme-store-db-restore-test")'
is "restore test: the rest is as without it" "$(diff <(yq "$others" "$base") <(yq "$others" "$on") | head -5)" ""
on=$tmp/restore-test-older; render --set database.restoreTest.enabled=true --set database.restoreTest.from=theme-store-db-0 --set database.restoreTest.upTo=2026-12-28T14:30:00Z > "$on"
check "restore test: restoreTest.from's backups, up to restoreTest.upTo" "${t[@]}" '.spec.externalClusters[0].plugin.parameters.serverName + " " + .spec.bootstrap.recovery.recoveryTarget.targetTime' 'theme-store-db-0 2026-12-28T14:30:00Z'

# Restoring from the second copy of the backups. The live database goes on saving to aws-s3.
second=(--set database.restoreStore.bucket=data-backups-copy-eu-west-2-517036156200 --set database.restoreStore.path=pg/theme-store/prd --set database.restoreStore.secret=backup-copy-reader)
store=(ObjectStore restore-store)
on=$tmp/restore-test-from-copy; render "${second[@]}" --set database.restoreTest.enabled=true > "$on"
only ObjectStore aws-s3,restore-store
check "second copy: where it is" "${store[@]}" '.spec.configuration.destinationPath' s3://data-backups-copy-eu-west-2-517036156200/pg/theme-store/prd
check "second copy: its reader's key" "${store[@]}" '.spec.configuration.s3Credentials | .accessKeyId.name + "/" + .accessKeyId.key + " " + .secretAccessKey.name + "/" + .secretAccessKey.key' 'backup-copy-reader/AWS_ACCESS_KEY_ID backup-copy-reader/AWS_SECRET_ACCESS_KEY'
check "second copy: nothing deletes from it" "${store[@]}" '.metadata.name + " " + (.spec | has("retentionPolicy") | tostring)' 'restore-store false'
check "second copy: before the databases that read it" "${store[@]}" '.metadata.annotations."argocd.argoproj.io/sync-wave"' -9
check "second copy: the restore test reads from it" "${t[@]}" "$from" 'barman-cloud.cloudnative-pg.io restore-store theme-store-db'
check "second copy: the live database goes on saving to aws-s3" Cluster theme-store-db '.spec.plugins[] | .parameters.barmanObjectName' aws-s3
on=$tmp/recovered-from-copy; render "${recover[@]}" "${second[@]}" > "$on"
check "second copy: a recovery reads from it" "${db[@]}" "$from" 'barman-cloud.cloudnative-pg.io restore-store theme-store-db'
check "second copy: the recovered database saves to aws-s3" "${db[@]}" '.spec.plugins[] | .parameters.barmanObjectName' aws-s3

# What a restore can't do
same="database.restoredFrom must be another database"
fails "refuses to recover a database from its own backups" "$same" --set database.restoredFrom=theme-store-db
fails "refuses to recover a database from its own backups, name given" "$same" --set global.database.name=theme-store-db-2 --set database.restoredFrom=theme-store-db-2
for some in bucket path secret bucket,path bucket,secret path,secret; do
  IFS=, read -ra keys <<< "$some"
  args=(); for k in "${keys[@]}"; do args+=(--set "database.restoreStore.$k=x"); done
  fails "refuses a restoreStore with only $some" "database.restoreStore needs all of bucket, path and secret, or none" "${args[@]}"
done
fails "refuses a Spree that reads another database" "Spree's DATABASE_URL must come from theme-store-db-2-app/uri" \
  --set global.database.name=theme-store-db-2 --set-json 'spree.extraEnvVars=[{"name":"DATABASE_URL","valueFrom":{"secretKeyRef":{"name":"theme-store-db-app","key":"uri"}}}]'
fails "refuses a Spree with no DATABASE_URL" "Spree's DATABASE_URL must come from theme-store-db-app/uri" \
  --set-json 'spree.extraEnvVars=[{"name":"TMPDIR","value":"/rails/tmp/work"}]'
# A restore test left on through a recovery would read the new database's
# backups, which don't exist until after ArgoCD has waited on the test for ever.
# The render can't tell that from a recovery long finished, so while restoredFrom
# is set, restoreTest.from must say which database to test.
fails "refuses a restore test with no restoreTest.from while restoredFrom is set" \
  "While database.restoredFrom is set, name the database to test in database.restoreTest.from: the live one, theme-store-db-2, once it has its first backup, or theme-store-db to test the old backups" \
  "${recover[@]}" --set database.restoreTest.enabled=true
on=$tmp/recovered-test-live
if render "${recover[@]}" --set database.restoreTest.enabled=true --set database.restoreTest.from=theme-store-db-2 > "$on" 2> "$err"; then
  pass "renders a restore test of the live database after a recovery"
else
  miss "renders a restore test of the live database after a recovery: $(grep -m1 '^Error' "$err")"
fi
check "recovery: the restore test reads the live database's backups" Cluster theme-store-db-2-restore-test "$from" 'barman-cloud.cloudnative-pg.io aws-s3 theme-store-db-2'
on=$tmp/recovered-with-test
if render "${recover[@]}" --set database.restoreTest.enabled=true --set database.restoreTest.from=theme-store-db > "$on" 2> "$err"; then
  pass "renders a restore test of the old database during a recovery"
else
  miss "renders a restore test of the old database during a recovery: $(grep -m1 '^Error' "$err")"
fi
check "recovery: the restore test reads the old database's backups" Cluster theme-store-db-2-restore-test "$from" 'barman-cloud.cloudnative-pg.io aws-s3 theme-store-db'

exit $fail
