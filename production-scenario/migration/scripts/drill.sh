#!/usr/bin/env bash
# One live migration of a running application's tables from the source Postgres into
# Multigres, under load, with every write checked afterwards on both sides.
#
#   production-scenario/migration/scripts/drill.sh RUN VARIANT
#
# VARIANT:
#   baseline     import, stream 60 s, cut over (PHASE EXPORT, quiesce_roles = 'app'), the
#                application flips to the gateway as soon as the cutover returns
#   kill-copy    as baseline, and the target's primary pod is force-deleted during the initial copy
#   kill-switch  as baseline, and the target's primary pod is force-deleted as the cutover is sent
#   kill-switch-reseed  as kill-switch, then the documented repair for the lost reverse link
#                (multigres reseed-reverse-link) 60 s after the cutover
#   rollback     as baseline, then PHASE IMPORT after 90 s on Multigres; the application flips back
#   noquiesce    as baseline without quiesce_roles, and the application flips 5 s after the cutover
#                returns (a config rollout that is not instant)
#
# The application (8 workers, 25 operations/s each; every 4th a transfer between accounts)
# and a bystander (an application already on the target, 2 workers at 10/s) run in the
# pod migration-src/app. Every statement that drives the migration goes through one gateway
# session held open by "migcheck ctl" (results/RUN/ctl.log).
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"; root="$here/../.."
run="${1:?run}"; variant="${2:?variant}"
# Readiness gate for the cutover. The docs' example is 1 MiB; under this load lag_bytes read
# 5-6 MB throughout IMPORTING (b1-baseline), so 64 MiB is used.
gate="${GATE:-64 MiB}"
ns=migration-src; tns=multigres-demo
out="$here/results/$run"; [ -e "$out" ] && { echo "$out exists" >&2; exit 1; }; mkdir -p "$out"
now() { date -u +%FT%T.%3NZ; }
log() { echo "$(now) $*" | tee -a "$out/timeline.txt"; }
pod() { kubectl -n "$ns" exec app -- sh -c "$1"; }
# kubectl exec does not pass stdin through here, so the statement goes in as an argument.
sql() { kubectl -n "$ns" exec app -- sh -c 'printf "%s\n" "$1" >> /tmp/ctl.sql' _ "$1"; }
ctl_lines() { pod "wc -l < /out/$run/ctl.log" 2>/dev/null || echo 0; }
# wait_ctl FROM_LINE REGEX TIMEOUT_S: wait for a ctl.log line after FROM_LINE matching REGEX; prints it
wait_ctl() {
  local from="$1" re="$2" t="$3" end=$(( $(date +%s) + $3 )) hit
  while [ "$(date +%s)" -lt "$end" ]; do
    hit="$(pod "tail -n +$((from + 1)) /out/$run/ctl.log" | grep -E -m1 "$re" || true)"
    [ -n "$hit" ] && { echo "$hit"; return 0; }
    sleep 1
  done
  echo "TIMEOUT waiting for /$re/"; return 1
}
primary() { "$root/failure-drill/scripts/primary.sh" | awk '$4 == "primary" {print $2; exit}'; }
kill_primary() { # reason [pod]
  local p="${2:-}"; [ -n "$p" ] || p="$(primary)"
  log "force-deleting the target's primary pod $p ($1)"
  kubectl -n "$tns" delete pod "$p" --grace-period=0 --force >/dev/null 2>&1 || true
}
m="m_${run//-/_}"; c="src_${run//-/_}"

log "run $run variant $variant"
"$root/failure-drill/scripts/primary.sh" > "$out/poolers-before.txt"
kubectl -n "$tns" get multigrescluster demo -o jsonpath='{.status.phase}{"\n"}' > "$out/cluster-phase-before.txt"
pod "mkdir -p /out/$run && rm -f /tmp/ctl.sql && touch /tmp/ctl.sql && echo source > /tmp/endpoint"
pod ". /etc/migcheck/env && nohup migcheck ctl -dsn \"\$GW\" -script /tmp/ctl.sql -log /out/$run/ctl.log >/dev/null 2>&1 & echo \$! > /out/$run/ctl.pid"
sleep 2
sql "CREATE TABLE IF NOT EXISTS bystander (run text, worker int, seq bigint, at timestamptz DEFAULT now(), PRIMARY KEY (run, worker, seq));"
pod ". /etc/migcheck/env && nohup migcheck run -source \"\$SRC\" -gateway \"\$GW\" -endpoint-file /tmp/endpoint -run $run -workers 8 -rate 25 -duration 60m -out /out/$run/app >/out/$run/app.log 2>&1 & echo \$! > /out/$run/app.pid"
pod ". /etc/migcheck/env && nohup migcheck run -bystander -source \"\$SRC\" -gateway \"\$GW\" -run $run-by -workers 2 -rate 10 -duration 60m -out /out/$run/bystander >/out/$run/bystander.log 2>&1 & echo \$! > /out/$run/bystander.pid"
log "application and bystander started"
sleep 30

pw="$(kubectl -n "$ns" get secret pg-source -o jsonpath='{.data.postgres}' | base64 -d)"
quiesce="WITH (quiesce_roles = 'app')"; [ "$variant" = noquiesce ] && quiesce=""
n=$(ctl_lines)
sql "CREATE CONNECTION $c OPTIONS (host 'pg-source.migration-src.svc', port '5432', dbname 'app', user 'postgres', password '$pw', sslmode 'disable');"
sql "CREATE MIGRATION $m CONNECTION $c FOR TABLE public.accounts, public.orders, public.transfers $quiesce;"
log "CREATE MIGRATION: $(wait_ctl "$n" '< (ok CREATE MIGRATION|ERROR)' 120 | tail -1)"
victim="$(primary)"   # resolved before the trigger: primary.sh takes ~15 s, which made a kill late
n=$(ctl_lines)
sql "ALTER MIGRATION $m PHASE IMPORT;"
log "PHASE IMPORT sent"
if [ "$variant" = kill-copy ]; then
  sleep 3; kill_primary "during the initial copy" "$victim"
fi
log "PHASE IMPORT: $(wait_ctl "$n" '< (ok ALTER MIGRATION|ERROR)' 2400 | tail -1)"
n=$(ctl_lines)
sql "\\wait $m IMPORTING 40m"
log "IMPORTING: $(wait_ctl "$n" 'wait (done|timed out)|session lost' 2500 | tail -1)"
sleep 60

victim="$(primary)"
n=$(ctl_lines)
sql "ALTER MIGRATION $m PHASE EXPORT WHEN (lag_bytes < '$gate') WITH (wait_timeout = '120s');"
log "PHASE EXPORT sent"
case "$variant" in kill-switch*) kill_primary "as the cutover is sent" "$victim";; esac
res="$(wait_ctl "$n" '< (ok ALTER MIGRATION|ERROR)|session lost' 900 | tail -1)"
log "PHASE EXPORT: $res"
if echo "$res" | grep -q '< ok'; then
  [ "$variant" = noquiesce ] && sleep 5
  pod "echo gateway > /tmp/endpoint"; log "application flipped to the gateway"
  if [ "$variant" = kill-switch-reseed ]; then
    sleep 60
    adm() { kubectl -n "$tns" exec deploy/demo-multiadmin -- /multigres/bin/multigres "$@" --admin-server localhost:18070 2>&1; }
    adm get-migration --id "$m" > "$out/migration-before-reseed.json" || true
    log "reverse link before reseed: $(grep -o '"reverse_link_error": *"[^"]*"' "$out/migration-before-reseed.json" || echo none)"
    log "reseed-reverse-link sent"
    adm reseed-reverse-link --id "$m" > "$out/reseed.json" || true
    log "reseed-reverse-link returned: $(head -c 300 "$out/reseed.json" | tr '\n' ' ')"
    sleep 60
    adm get-migration --id "$m" > "$out/migration-after-reseed.json" || true
    log "reverse link after reseed: $(grep -o '"reverse_link_error": *"[^"]*"' "$out/migration-after-reseed.json" || echo none)"
  fi
  sleep 90
  if [ "$variant" = rollback ]; then
    n=$(ctl_lines)
    sql "ALTER MIGRATION $m PHASE IMPORT;"
    res="$(wait_ctl "$n" '< (ok ALTER MIGRATION|ERROR)|session lost' 900 | tail -1)"
    log "rollback PHASE IMPORT: $res"
    echo "$res" | grep -q '< ok' && { pod "echo source > /tmp/endpoint"; log "application flipped back to the source"; }
    # quiesce_roles revoked the application's CONNECT on the source at cutover.
    log "source app CONNECT after rollback: $(kubectl -n $ns exec pg-source-0 -- psql -U postgres -Atc "select has_database_privilege('app','app','CONNECT')")"
    sleep 90
  else
    sleep 30
  fi
fi
n=$(ctl_lines); sql "SELECT * FROM multigres.stat_migration WHERE migration_name = '$m';"; wait_ctl "$n" '< (ok|ERROR)' 30 >/dev/null || true
pod 'kill $(cat /out/'"$run"'/app.pid) $(cat /out/'"$run"'/bystander.pid) 2>/dev/null; true'
log "application and bystander stopped"
sleep 30
"$here/scripts/collect.sh" "$run"
