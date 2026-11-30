#!/usr/bin/env bash
# A standby's volume is lost or bad and is replaced: delete its PVC and pod while the writer
# runs, as the usual runbook for a failed EBS volume would. Does the operator recreate the
# claim and the pod, and does the new pooler rebuild itself from the S3 backup and rejoin?
#
#   scripts/volume-loss.sh 1           # the first standby; ZONE=apse2-az3 to pick by zone
#
# Measures: time to a new Bound claim, to a Ready pod, to the new pooler streaming from the
# primary, and to the Shard Healthy; what the new pooler restored from (its logs); and every
# acknowledged write. WRITE_FOR (default 10m), FAULT_AT (default 60 s).
set -euo pipefail
export MSYS_NO_PATHCONV=1
here="$(cd "$(dirname "$0")/.." && pwd)"
n="${1:?run number}"
ns=multigres-demo
run="volume-loss-$n"
out="$here/results/$run"
write_for="${WRITE_FOR:-10m}"; fault_at="${FAULT_AT:-60}"
[ -e "$out" ] && { echo "$out exists" >&2; exit 1; }
mkdir -p "$out/logs"
k() { kubectl -n "$ns" "$@"; }
now() { date -u +%FT%T.%3NZ; }
log() { echo "$(now) $*" | tee -a "$out/timeline.txt"; }
pq() { timeout 15 kubectl -n "$ns" exec "$1" -c postgres -- sh -c "PGPASSWORD=\"\$(cat /etc/postgres-password/* | head -1)\" psql -h /var/lib/pooler/pg_sockets -U postgres -d postgres -Atc \"$2\"" 2>/dev/null || true; }

"$here/../failure-drill/scripts/primary.sh" > "$out/primary-before.txt"
primary="$(awk '$4=="primary"{print $2}' "$out/primary-before.txt")"
if [ -n "${ZONE:-}" ]; then victim="$(awk -v z="$ZONE" '$1==z && $4=="standby"{print $2}' "$out/primary-before.txt")"
else victim="$(awk '$4=="standby"{print $2; exit}' "$out/primary-before.txt")"; fi
[ -n "$victim" ] || { echo "no standby found" >&2; exit 1; }
pvc="$(k get pod "$victim" -o jsonpath='{.spec.volumes[?(@.persistentVolumeClaim)].persistentVolumeClaim.claimName}' | tr ' ' '\n' | grep '^data-')"
old_pv="$(k get pvc "$pvc" -o jsonpath='{.spec.volumeName}')"
old_ebs="$(kubectl get pv "$old_pv" -o jsonpath='{.spec.csi.volumeHandle}')"
{
  echo "primary=$primary victim=$victim pvc=$pvc pv=$old_pv ebs=$old_ebs"
  echo "pvc_uid=$(k get pvc "$pvc" -o jsonpath='{.metadata.uid}') pod_uid=$(k get pod "$victim" -o jsonpath='{.metadata.uid}')"
  echo "reclaim_policy=$(kubectl get pv "$old_pv" -o jsonpath='{.spec.persistentVolumeReclaimPolicy}')"
  echo "pvcDeletionPolicy=$(k get multigrescluster demo -o jsonpath='{.spec.pvcDeletionPolicy}')"
} > "$out/run.txt"
pq "$primary" "select application_name, state, sync_state, replay_lag from pg_stat_replication" > "$out/replication-before.txt"
k exec "$primary" -c postgres -- pgbackrest --config=/var/lib/pooler/pgbackrest/pgbackrest.conf --stanza=multigres info > "$out/pgbackrest-info-before.txt" 2>&1 || true

# ---- observer: claim, pod, primary's replication view, shard, every 5 s ---------------
(
  while :; do
    echo "== $(now) shard=$(k get shard -o jsonpath='{.items[0].status.phase}' 2>/dev/null)"
    k get pvc "$pvc" --no-headers -o custom-columns=S:.status.phase,V:.spec.volumeName,U:.metadata.uid,D:.metadata.deletionTimestamp 2>&1
    k get pod "$victim" --no-headers -o custom-columns=P:.status.phase,R:.status.containerStatuses[*].ready,U:.metadata.uid,N:.spec.nodeName 2>&1
    pq "$primary" "select application_name || ' ' || state || ' ' || sync_state || ' ' || coalesce(replay_lag::text,'') from pg_stat_replication"
    sleep 5
  done
) > "$out/observe.txt" 2>&1 &
obs=$!
trap 'kill $obs 2>/dev/null || true' EXIT

log "writer start ($write_for)"
k exec ackcheck -- sh -c "rm -rf /tmp/$run; mkdir -p /tmp/$run; /ackcheck run -run $run -workers 8 -rate 50 -timeout 2s -duration $write_for -out /tmp/$run > /tmp/$run/run.log 2>&1 &"
sleep "$fault_at"

# ---- the loss ---------------------------------------------------------------------------
log "fault: delete claim $pvc (EBS $old_ebs) and pod $victim"
k delete pvc "$pvc" --wait=false >> "$out/fault.txt" 2>&1
k delete pod "$victim" --wait=false >> "$out/fault.txt" 2>&1
t0=$(date +%s)

# ---- recovery milestones (up to 30 min) ------------------------------------------------
bound=""; ready=""; streaming=""; healthy=""
deadline=$(( t0 + 1800 ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  uid="$(k get pvc "$pvc" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)"
  if [ -z "$bound" ] && [ -n "$uid" ] && [ "$uid" != "$(sed -n 's/^pvc_uid=\([^ ]*\).*/\1/p' "$out/run.txt")" ] \
     && [ "$(k get pvc "$pvc" -o jsonpath='{.status.phase}' 2>/dev/null)" = Bound ]; then
    bound=$(( $(date +%s) - t0 )); log "new claim Bound after ${bound}s ($(k get pvc "$pvc" -o jsonpath='{.spec.volumeName}'))"
  fi
  if [ -z "$ready" ] && k get pod "$victim" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null | grep -q True \
     && [ "$(k get pod "$victim" -o jsonpath='{.metadata.uid}')" != "$(sed -n 's/.*pod_uid=\([^ ]*\).*/\1/p' "$out/run.txt")" ]; then
    ready=$(( $(date +%s) - t0 )); log "new pod Ready after ${ready}s on $(k get pod "$victim" -o jsonpath='{.spec.nodeName}')"
  fi
  if [ -z "$streaming" ] && [ -n "$ready" ] && [ "$(pq "$primary" "select count(*) from pg_stat_replication where state='streaming'")" = 2 ]; then
    streaming=$(( $(date +%s) - t0 )); log "primary streams to 2 standbys again after ${streaming}s"
  fi
  if [ -n "$streaming" ] && [ "$(k get shard -o jsonpath='{.items[0].status.phase}')" = Healthy ]; then
    healthy=$(( $(date +%s) - t0 )); log "shard Healthy after ${healthy}s"; break
  fi
  sleep 5
done
[ -n "$healthy" ] || log "NOT recovered within 30 min (bound=${bound:-no} ready=${ready:-no} streaming=${streaming:-no})"

# ---- after ------------------------------------------------------------------------------
log "waiting for the writer to finish"
while k exec ackcheck -- sh -c "pgrep -f 'ackcheck run -run $run ' >/dev/null"; do sleep 5; done
k exec ackcheck -- /ackcheck verify -run "$run" -out "/tmp/$run" > "$out/verify.json" 2> "$out/verify.err" || log "verify failed (see verify.err)"
(cd "$here/results" && k cp "ackcheck:/tmp/$run" "$run/ackcheck" >/dev/null)
new_pv="$(k get pvc "$pvc" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)"
{
  echo "new_pv=$new_pv new_ebs=$(kubectl get pv "$new_pv" -o jsonpath='{.spec.csi.volumeHandle}' 2>/dev/null)"
  echo "old_pv_still_exists=$(kubectl get pv "$old_pv" --no-headers 2>/dev/null | wc -l)"
  echo "old_ebs_state=$(aws ec2 describe-volumes --volume-ids "$old_ebs" --query 'Volumes[0].State' --output text 2>&1)"
  echo "bound_s=${bound:-} ready_s=${ready:-} streaming_s=${streaming:-} healthy_s=${healthy:-}"
} >> "$out/run.txt"
pq "$primary" "select application_name, state, sync_state, replay_lag from pg_stat_replication" > "$out/replication-after.txt"
"$here/../failure-drill/scripts/primary.sh" > "$out/primary-after.txt" || true
k get events --sort-by=.lastTimestamp > "$out/events.txt" 2>&1 || true
for c in $(k get pod "$victim" -o jsonpath='{.spec.initContainers[*].name} {.spec.containers[*].name}'); do
  k logs "$victim" -c "$c" > "$out/logs/$victim.$c.log" 2>/dev/null || true
done
kubectl -n multigres-operator logs deploy/multigres-operator-controller-manager --since=40m > "$out/logs/operator.log" 2>&1 || true
for p in $(k get pods --no-headers -o custom-columns=N:.metadata.name | grep multiorch); do k logs "$p" --since=40m > "$out/logs/$p.log" 2>/dev/null || true; done
log "done: $out"
grep -E '"(acked|failed|ambiguous|lost_acked)"' "$out/verify.json" || true
