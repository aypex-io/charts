#!/usr/bin/env bash
# A restore reads from the backups cnpg.objectStore saves, or from cnpg.restoreStore when that's
# set. Either way the live database goes on saving to cnpg.objectStore.
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { printf 'FAIL: %b\n' "$*" >&2; exit 1; }
render() { helm template revue-ci . -f ci/restore-values.yaml "$@"; }
is() { # <manifests> <yq path> <expected> <what a difference means>
  local got; got=$(yq e "$2" <<<"$1" | { grep -v '^---$' || true; } | paste -sd, -)
  [ "$got" = "$3" ] || fail "$4\n  expected: $3\n  got:      $got"
}
read_from='select(.kind == "Cluster") | .metadata.name + ":" + .spec.externalClusters[0].plugin.parameters.barmanObjectName'
save_to='select(.kind == "Cluster" and .spec.plugins != null) | .metadata.name + ":" + .spec.plugins[0].parameters.barmanObjectName'
store='select(.kind == "ObjectStore" and .metadata.name == "aws-s3-restore")'

out=$(render)
is "$out" "$read_from" "revue-db-2:aws-s3,revue-db-2-restore-test:aws-s3" "restores must read from the usual store"
is "$out" "$store | .metadata.name" "" "no second store unless one is given"

second=(--set cnpg.restoreStore.bucket=example-copy --set cnpg.restoreStore.path=pg/revue/ci)
out=$(render "${second[@]}" --set cnpg.restoreStore.secret=example-reader)
is "$out" "$read_from" "revue-db-2:aws-s3-restore,revue-db-2-restore-test:aws-s3-restore" "restores must read from the second store"
is "$out" "$save_to" "revue-db-2:aws-s3" "the live database must keep saving to the usual store, and a test to none"
is "$out" "$store | .spec.configuration.destinationPath" "s3://example-copy/pg/revue/ci" "wrong place"
is "$out" "$store | .spec.configuration.s3Credentials[].name" "example-reader,example-reader" "wrong key"
is "$out" "$store | .spec.retentionPolicy" "null" "nothing may delete from the second store"

if render "${second[@]}" >/dev/null 2>&1; then fail "a second store without a key must not render"; fi
echo "restores read from the right store"
