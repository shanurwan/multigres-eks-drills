#!/usr/bin/env bash
# The database grows until the pool volumes are full, then stays full for HOLD_FULL s.
# Which alerts fire, and when, relative to the first refused write: the operator's 11 shipped
# rules, and the three lab rules on kubelet volume statistics (alerts/manifests).
#
#   alerts/scripts/disk-fill.sh 1     # RATE_MB per FILL_EVERY s (default 150 / 30 = 18 GB/h), HOLD_FULL (default 900)
#
# Real data, not a file: rows inserted on the primary replicate to every standby, so all three
# pool volumes fill together. Needs the operator's monitoring stack (failure-drill/scripts/observability.sh).
set -euo pipefail
export MSYS_NO_PATHCONV=1
here="$(cd "$(dirname "$0")/.." && { pwd -W 2>/dev/null || pwd; })"; root="$here/.."
n="${1:?run number}"; ns=multigres-demo
rate="${RATE_MB:-150}"; every="${FILL_EVERY:-30}"; hold="${HOLD_FULL:-900}"
out="$here/results/disk-fill-$n"; [ -e "$out" ] && { echo "$out exists" >&2; exit 1; }; mkdir -p "$out"
log() { echo "$(date -u +%FT%T.%3NZ) $*" | tee -a "$out/timeline.txt"; }

# kubelet volume statistics and the lab rules (not shipped)
kubectl apply -f "$here/manifests/kubelet-scrape.yaml" -f "$here/manifests/disk-rules.yaml" >/dev/null
kubectl -n multigres-operator patch prometheus multigres --type=merge \
  -p '{"spec":{"additionalScrapeConfigs":{"name":"lab-kubelet-scrape","key":"kubelet.yaml"}}}' >/dev/null
kubectl -n multigres-operator get prometheusrule -o custom-columns=N:.metadata.name --no-headers > "$out/rules-loaded.txt"

primary="$("$root/failure-drill/scripts/primary.sh" | awk '/ primary$/{print $2}')"
pq() { timeout 600 kubectl -n "$ns" exec "$primary" -c postgres -- sh -c "PGPASSWORD=\"\$(cat /etc/postgres-password/* | head -1)\" psql -X -h /var/lib/pooler/pg_sockets -U postgres -d postgres -Atqc \"$1\""; }
log "start: primary $primary; fill $rate MB every $every s; hold $hold s once full"
# volume use every 15 s, from inside each pooler (df), independent of Prometheus
(
  while :; do
    for p in $(kubectl -n $ns get pods --no-headers -o custom-columns=N:.metadata.name | grep -- '-inf-pool-default-'); do
      echo "$(date -u +%FT%T.%3NZ) $p $(timeout 20 kubectl -n $ns exec "$p" -c postgres -- df -B1M /var/lib/pooler 2>/dev/null | awk 'NR==2{print "used_mib="$3, "avail_mib="$4}') phase=$(kubectl -n $ns get pod "$p" -o jsonpath='{.status.phase}/{.status.containerStatuses[?(@.name=="postgres")].ready}/{.status.containerStatuses[?(@.name=="postgres")].restartCount}' 2>/dev/null)"
    done
    echo "$(date -u +%FT%T.%3NZ) shard=$(kubectl -n $ns get shard -o jsonpath='{.items[0].status.phase} {.items[0].status.message}' 2>/dev/null)"
    sleep 15
  done
) > "$out/observer.txt" 2>&1 &
obs=$!; trap 'kill $obs 2>/dev/null || true' EXIT
sleep 180   # Prometheus picks up the kubelet job and has a few samples before the fill

pq "create table if not exists fill(pad text)" >/dev/null
t0=$(date +%s); full=""
while :; do
  if ! e=$(pq "insert into fill select repeat(md5(g::text), 30) from generate_series(1, $(( rate * 1000 ))) g" 2>&1); then
    if [ -z "$full" ]; then full="$(date -u +%FT%TZ)"; tf=$(date +%s); log "FULL: first refused write: $(echo "$e" | tr '\n' ' ' | cut -c1-200)"; fi
  fi
  [ -n "$full" ] && [ $(( $(date +%s) - tf )) -ge "$hold" ] && break
  [ $(( $(date +%s) - t0 )) -gt 5400 ] && { log "not full after 90 min"; break; }
  sleep "$every"
done
python "$here/scripts/alerts.py" --fault "${full:-$(date -u +%FT%TZ)}" --from -3600 --to "$hold" | tee "$out/alerts.txt"
kubectl -n $ns get events --sort-by=.lastTimestamp > "$out/events.txt" 2>&1 || true
kubectl -n $ns get shard -o yaml > "$out/shard-after.yaml"
log "done: $out (the volumes are left full; the next step grows them or deletes the cluster)"
