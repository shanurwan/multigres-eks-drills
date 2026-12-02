#!/usr/bin/env bash
set -uo pipefail
cd ~/up/mgx && . ./env.sh
s=production-scenario/migration/scripts
$s/reset.sh b8-kill-copy
$s/drill.sh b9-kill-switch-reseed kill-switch-reseed
for f in production-scenario/migration/results/_pool-pod-specs/*.json; do p=$(basename "$f" .json); kubectl -n multigres-demo get pod "$p" >/dev/null 2>&1 || { kubectl -n multigres-demo create -f "$f"; kubectl -n multigres-demo wait pod "$p" --for=condition=Ready --timeout=10m; }; done
failure-drill/scripts/primary.sh
echo BATCH DONE
