#!/usr/bin/env bash
# The whole cluster is lost and rebuilt from its S3 repository: the MultigresCluster is
# deleted under load (pvcDeletionPolicy Delete, so every pooler and etcd volume goes with it),
# then the same manifest is applied again, pointing at the same bucket and keyPrefix.
#
#   scripts/dr-rebuild.sh 1            # WRITE_FOR (default 8m), LOSS_AT (default 240 s)
#
# Questions: does the new cluster restore the old data from S3, or start empty? How long from
# the loss until it takes writes again (RTO)? Which acknowledged writes are missing (RPO), and
# why? Before the loss, the repository is copied to evidence/<run>/ in the same bucket, so the
# original backups survive whatever the new cluster does to them.
set -euo pipefail
export MSYS_NO_PATHCONV=1
here="$(cd "$(dirname "$0")/.." && pwd)"
n="${1:?run number}"
ns=multigres-demo
run="dr-rebuild-$n"
out="$here/results/$run"
write_for="${WRITE_FOR:-8m}"; loss_at="${LOSS_AT:-240}"
[ -e "$out" ] && { echo "$out exists" >&2; exit 1; }
mkdir -p "$out/logs"
k() { kubectl -n "$ns" "$@"; }
now() { date -u +%FT%T.%3NZ; }
log() { echo "$(now) $*" | tee -a "$out/timeline.txt"; }
tf() { (cd "$here/../terraform" && terraform output -raw "$1"); }
bucket="$(tf backup_bucket)"
prefix="$(k get multigrescluster demo -o jsonpath='{.spec.databases[0].backup.s3.keyPrefix}')"
lg() { k exec loadgen -- sh -c "$1"; }

# ---- before -------------------------------------------------------------------------------
primary="$("$here/../failure-drill/scripts/primary.sh" | awk '$4=="primary"{print $2}')"
{
  echo "cluster_uid=$(k get multigrescluster demo -o jsonpath='{.metadata.uid}') keyPrefix=$prefix"
  echo "pvcDeletionPolicy=$(k get multigrescluster demo -o jsonpath='{.spec.pvcDeletionPolicy}')"
  echo "default_backup_key_prefix_annotation=$(k get multigrescluster demo -o jsonpath='{.metadata.annotations.multigres\.com/default-backup-key-prefix}')"
} > "$out/run.txt"
k exec "$primary" -c postgres -- pgbackrest --config=/var/lib/pooler/pgbackrest/pgbackrest.conf --stanza=multigres info > "$out/pgbackrest-info-before.txt" 2>&1 || true
k get multigrescluster demo -o yaml > "$out/cluster-before.yaml"
log "copy the repository to evidence/$run/ before the loss"
aws s3 sync "s3://$bucket/$prefix" "s3://$bucket/evidence/$run/" --only-show-errors
echo "evidence_objects=$(aws s3 ls "s3://$bucket/evidence/$run/" --recursive | wc -l)" >> "$out/run.txt"

# ---- load, then the loss --------------------------------------------------------------------
log "writer start ($write_for)"
k exec ackcheck -- sh -c "rm -rf /tmp/$run; mkdir -p /tmp/$run; /ackcheck run -run $run -workers 8 -rate 50 -timeout 2s -duration $write_for -out /tmp/$run > /tmp/$run/run.log 2>&1 &"
sleep "$loss_at"
# What the live cluster holds the moment before: every drill run's rows, through the gateway.
(cd "$here" && k cp sql/snapshot.sql loadgen:/tmp/snapshot.sql)
lg "psql -q -v target=\"'$(date -u +%F' '%T)+00'\" -f /tmp/snapshot.sql" > "$out/live-before-loss.txt" 2>&1
k exec "$primary" -c postgres -- sh -c 'PGPASSWORD="$(cat /etc/postgres-password/* | head -1)" psql -h /var/lib/pooler/pg_sockets -U postgres -d postgres -Atc "
  select now(), pg_walfile_name(pg_current_wal_lsn()), pg_current_wal_lsn(), last_archived_wal, last_archived_time, failed_count from pg_stat_archiver"' > "$out/archiver-at-loss.txt" 2>&1 || true
t_loss=$(date +%s)
log "fault: delete MultigresCluster demo (its volumes go with it)"
k delete multigrescluster demo --wait=false >> "$out/fault.txt" 2>&1
until [ "$(k get pods --no-headers 2>/dev/null | grep -cE 'demo-')" = 0 ] && [ "$(k get pvc --no-headers 2>/dev/null | grep -cE 'demo-')" = 0 ]; do sleep 5; done
log "all cluster pods and claims gone after $(( $(date +%s) - t_loss ))s"
k get pvc,pods > "$out/after-loss.txt" 2>&1 || true

# ---- rebuild with the same manifest ------------------------------------------------------------
log "rebuild: apply the same cluster manifest (same bucket and keyPrefix)"
WAIT=30m "$here/../failure-drill/scripts/deploy.sh" > "$out/deploy.log" 2>&1 && log "MultigresCluster Healthy after $(( $(date +%s) - t_loss ))s from the loss" \
  || log "MultigresCluster NOT Healthy within 30 min (see deploy.log)"
echo "new_cluster_uid=$(k get multigrescluster demo -o jsonpath='{.metadata.uid}') keyPrefix=$(k get multigrescluster demo -o jsonpath='{.spec.databases[0].backup.s3.keyPrefix}')" >> "$out/run.txt"
# First write accepted through the gateway after the loss.
until lg "psql -Atc 'create table if not exists dr_probe (at timestamptz)' >/dev/null 2>&1 && psql -Atc 'insert into dr_probe values (now())' >/dev/null 2>&1"; do sleep 5; done
log "first write through the gateway after $(( $(date +%s) - t_loss ))s from the loss"

# ---- what came back ------------------------------------------------------------------------------
lg "psql -q -v target=\"'$(sed -n 's/^newest_ackcheck_row //p' "$out/live-before-loss.txt" | head -1)'\" -f /tmp/snapshot.sql" > "$out/rebuilt.txt" 2>&1 || true
while k exec ackcheck -- sh -c "pgrep -f 'ackcheck run -run $run ' >/dev/null"; do sleep 5; done
k exec ackcheck -- /ackcheck verify -run "$run" -out "/tmp/$run" > "$out/verify.json" 2> "$out/verify.err" || log "verify failed"
(cd "$here/results" && k cp "ackcheck:/tmp/$run" "$run/ackcheck" >/dev/null)
"$here/../failure-drill/scripts/primary.sh" > "$out/primary-after.txt" || true
for p in $(k get pods --no-headers -o custom-columns=N:.metadata.name | grep -E -- '-inf-pool-|multiorch'); do
  for c in $(k get pod "$p" -o jsonpath='{.spec.initContainers[*].name} {.spec.containers[*].name}'); do
    k logs "$p" -c "$c" > "$out/logs/$p.$c.log" 2>/dev/null || true
  done
done
kubectl -n multigres-operator logs deploy/multigres-operator-controller-manager --since=60m > "$out/logs/operator.log" 2>&1 || true
k get events --sort-by=.lastTimestamp > "$out/events.txt" 2>&1 || true
p0="$(k get pods --no-headers -o custom-columns=N:.metadata.name | grep -- '-inf-pool-' | head -1)"
k exec "$p0" -c postgres -- pgbackrest --config=/var/lib/pooler/pgbackrest/pgbackrest.conf --stanza=multigres info > "$out/pgbackrest-info-after.txt" 2>&1 || true
log "done: $out"
grep -E '"(acked|failed|ambiguous|lost_acked)"' "$out/verify.json" || true
