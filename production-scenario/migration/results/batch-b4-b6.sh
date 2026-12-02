#!/usr/bin/env bash
set -uo pipefail
cd ~/up/mgx && . ./env.sh
s=production-scenario/migration/scripts
restore_pods() {  # with the operator off, put back any pool pod a drill deleted
  for f in production-scenario/migration/results/_pool-pod-specs/*.json; do
    p=$(basename "$f" .json)
    kubectl -n multigres-demo get pod "$p" >/dev/null 2>&1 || { echo "$(date -u +%T) recreating $p"; kubectl -n multigres-demo create -f "$f"; kubectl -n multigres-demo wait pod "$p" --for=condition=Ready --timeout=10m; }
  done
  failure-drill/scripts/primary.sh
}
$s/reset.sh b3-baseline-300k
$s/drill.sh b4-kill-switch kill-switch; restore_pods; sleep 60
$s/reset.sh b4-kill-switch
$s/drill.sh b5-rollback rollback; restore_pods; sleep 30
$s/reset.sh b5-rollback
$s/drill.sh b6-noquiesce noquiesce; restore_pods
echo BATCH DONE
