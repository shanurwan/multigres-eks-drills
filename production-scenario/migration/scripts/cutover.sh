#!/usr/bin/env bash
# Cuts over a migration that is already IMPORTING, through the gateway session its drill.sh run
# left open (the gateway refuses new sessions while a migration exists), under a fresh
# application run. Used when the drill's own cutover did not complete.
#
#   production-scenario/migration/scripts/cutover.sh RUN MIGRATION CTL_RUN     # GATE ('64 MiB')
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
run="${1:?run}"; m="${2:?migration}"; ctlrun="${3:?run whose ctl session is open}"; gate="${GATE:-64 MiB}"
ns=migration-src
out="$here/results/$run"; [ -e "$out" ] && { echo "$out exists" >&2; exit 1; }; mkdir -p "$out"
now() { date -u +%FT%T.%3NZ; }
log() { echo "$(now) $*" | tee -a "$out/timeline.txt"; }
pod() { kubectl -n "$ns" exec app -- sh -c "$1"; }
sql() { kubectl -n "$ns" exec app -- sh -c 'printf "%s\n" "$1" >> /tmp/ctl.sql' _ "$1"; }
ctl_lines() { pod "wc -l < /out/$ctlrun/ctl.log"; }
wait_ctl() {
  local from="$1" re="$2" end=$(( $(date +%s) + $3 )) hit
  while [ "$(date +%s)" -lt "$end" ]; do
    hit="$(pod "tail -n +$((from + 1)) /out/$ctlrun/ctl.log" | grep -E -m1 "$re" || true)"
    [ -n "$hit" ] && { echo "$hit"; return 0; }
    sleep 1
  done
  echo "TIMEOUT waiting for /$re/"; return 1
}

log "run $run: cut over $m (session of $ctlrun), gate lag_bytes < $gate"
pod "mkdir -p /out/$run && echo source > /tmp/endpoint"
pod ". /etc/migcheck/env && nohup migcheck run -source \"\$SRC\" -gateway \"\$GW\" -endpoint-file /tmp/endpoint -run $run -workers 8 -rate 25 -duration 60m -out /out/$run/app >/out/$run/app.log 2>&1 & echo \$! > /out/$run/app.pid"
pod ". /etc/migcheck/env && nohup migcheck run -bystander -source \"\$SRC\" -gateway \"\$GW\" -run $run-by -workers 2 -rate 10 -duration 60m -out /out/$run/bystander >/out/$run/bystander.log 2>&1 & echo \$! > /out/$run/bystander.pid"
log "application and bystander started"
sleep 60
n=$(ctl_lines)
sql "ALTER MIGRATION $m PHASE EXPORT WHEN (lag_bytes < '$gate') WITH (wait_timeout = '120s');"
log "PHASE EXPORT sent"
res="$(wait_ctl "$n" '< (ok ALTER MIGRATION|ERROR)|session lost' 900 | tail -1)"
log "PHASE EXPORT: $res"
if echo "$res" | grep -q '< ok'; then
  pod "echo gateway > /tmp/endpoint"; log "application flipped to the gateway"
  sleep 120
fi
n=$(ctl_lines); sql "SELECT * FROM multigres.stat_migration WHERE migration_name = '$m';"; wait_ctl "$n" '< (ok|ERROR)' 30 >/dev/null || true
pod 'kill $(cat /out/'"$run"'/app.pid) $(cat /out/'"$run"'/bystander.pid) 2>/dev/null; true'
log "application and bystander stopped"
sleep 30
pod "cp /out/$ctlrun/ctl.log /out/$run/ctl-of-$ctlrun.log"
"$here/scripts/collect.sh" "$run"
