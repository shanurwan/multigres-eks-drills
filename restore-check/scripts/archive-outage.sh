#!/usr/bin/env bash
# WAL archiving to S3 breaks for a while under load, the way an IAM change, an expired
# credential or a bucket policy would break it, and is then fixed. An explicit Deny on
# s3:PutObject for the backup bucket is added to the backup role (IRSA) for OUTAGE, then
# removed. Then the latest state is restored from S3 and checked against the live cluster.
#
#   scripts/archive-outage.sh 1        # OUTAGE (default 600 s), POLL (default 15 s)
#
# Questions: when does the first archive attempt fail, and what reports it (Shard
# conditions, events, pg_stat_archiver)? How much WAL piles up on the primary's volume?
# After the fix, how long until the backlog is archived, and does a restore have every
# acknowledged write, with no hole in the WAL?
set -euo pipefail
export MSYS_NO_PATHCONV=1
here="$(cd "$(dirname "$0")/.." && pwd)"
n="${1:?run number}"
ns=multigres-demo
run="archive-outage-$n"
out="$here/results/$run"
outage="${OUTAGE:-600}"; poll="${POLL:-15}"
[ -e "$out" ] && { echo "$out exists" >&2; exit 1; }
mkdir -p "$out"
k() { kubectl -n "$ns" "$@"; }
now() { date -u +%FT%T.%3NZ; }
log() { echo "$(now) $*" | tee -a "$out/timeline.txt"; }
tf() { (cd "$here/../terraform" && terraform output -raw "$1"); }
bucket="$(tf backup_bucket)"
role="$(tf backup_role_arn)"; role="${role##*/}"
policy=drill-deny-archive
primary="$("$here/../failure-drill/scripts/primary.sh" | awk '$4=="primary"{print $2}')"
pq() { timeout 20 kubectl -n "$ns" exec "$primary" -c postgres -- sh -c "PGPASSWORD=\"\$(cat /etc/postgres-password/* | head -1)\" psql -h /var/lib/pooler/pg_sockets -U postgres -d postgres -Atc \"$1\"" 2>/dev/null || echo "?"; }
echo "primary=$primary bucket=<bucket> role=$role outage=${outage}s" > "$out/run.txt"

undo() { aws iam delete-role-policy --role-name "$role" --policy-name "$policy" >/dev/null 2>&1 || true; }
obs=""
trap 'undo; [ -n "$obs" ] && kill $obs 2>/dev/null || true' EXIT

# ---- load: supafirehose writes for WAL volume, plus the drill writer ---------------------
secs=$(( outage + 900 ))
k exec loadgen -- sh -c "pkill -x supafirehose; sleep 1; nohup supafirehose > /tmp/$run-supafirehose.log 2>&1 &
  sleep 2
  post() { wget -qO- --header 'Content-Type: application/json' --post-data \"\$2\" http://localhost:8080/api/\$1 >/dev/null; }
  post config '{\"connections\":100,\"read_qps\":200,\"write_qps\":200,\"churn_rate\":0}'
  post start '{}'
  nohup sh -c 'sleep $secs; wget -qO- --post-data {} http://localhost:8080/api/stop' >/dev/null 2>&1 &"
k exec ackcheck -- sh -c "rm -rf /tmp/$run; mkdir -p /tmp/$run; /ackcheck run -run $run -workers 8 -rate 50 -timeout 2s -duration $((secs / 60))m -out /tmp/$run > /tmp/$run/run.log 2>&1 &"
log "load started (supafirehose 200 writes/s, drill writer 50/s, $((secs / 60)) min)"

# ---- observer ------------------------------------------------------------------------------
q="select now()::time(3), archived_count, last_archived_wal, failed_count, coalesce(last_failed_wal,''), coalesce(last_failed_time::time(0)::text,''),
     (select count(*) from pg_ls_archive_statusdir() where name like '%.ready'),
     (select pg_size_pretty(sum(size)) from pg_ls_waldir()), pg_walfile_name(pg_current_wal_lsn()) from pg_stat_archiver"
(
  echo "# time | archived | last archived | failed | last failed wal | last failed at | .ready files | pg_wal size | current wal || shard BackupHealthy"
  while :; do
    echo "$(pq "$q" | tr '|' ' ') || $(k get shard -o jsonpath='{.items[0].status.conditions[?(@.type=="BackupHealthy")].status} {.items[0].status.conditions[?(@.type=="BackupHealthy")].reason}' 2>/dev/null)"
    sleep "$poll"
  done
) > "$out/archiver.txt" 2>&1 &
obs=$!
sleep 120

# ---- outage ----------------------------------------------------------------------------------
# Passed inline: the Windows AWS CLI cannot read a Git Bash /c/... path.
deny='{"Version":"2012-10-17","Statement":[{"Sid":"DrillDenyArchive","Effect":"Deny","Action":"s3:PutObject","Resource":"arn:aws:s3:::BUCKET/*"}]}'
aws iam put-role-policy --role-name "$role" --policy-name "$policy" --policy-document "${deny/BUCKET/$bucket}"
echo "$deny" > "$out/deny-policy.json"   # as applied, without the bucket name
echo "applied_policy=$(aws iam get-role-policy --role-name "$role" --policy-name "$policy" --query PolicyName --output text)" >> "$out/run.txt"
log "fault: Deny s3:PutObject on the backup bucket added to role $role for ${outage}s"
sleep "$outage"
undo
log "fixed: Deny removed"

# ---- drain ------------------------------------------------------------------------------------
t_fix=$(date +%s)
while :; do
  ready="$(pq "select count(*) from pg_ls_archive_statusdir() where name like '%.ready'")"
  [ "$ready" = 0 ] && { log "backlog archived $(( $(date +%s) - t_fix ))s after the fix"; break; }
  [ $(( $(date +%s) - t_fix )) -gt 1800 ] && { log "backlog NOT archived 30 min after the fix ($ready .ready files)"; break; }
  sleep 10
done
k get events --sort-by=.lastTimestamp > "$out/events.txt" 2>&1 || true
k get shard -o jsonpath='{range .items[0].status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}' > "$out/shard-conditions-after.txt"
kubectl -n multigres-operator logs deploy/multigres-operator-controller-manager --since=40m 2>/dev/null | grep -iE 'backup|archiv' | tail -200 > "$out/operator-backup-lines.txt" || true
k logs "$primary" -c multipooler --since=40m 2>/dev/null | grep -iE 'archiv|pgbackrest|s3|AccessDenied|403' | tail -300 > "$out/pooler-archive-lines.txt" || true

# ---- wait for the writer, then restore the latest state and compare --------------------------
log "waiting for the writer to finish"
while k exec ackcheck -- sh -c "pgrep -f 'ackcheck run -run $run ' >/dev/null"; do sleep 10; done
k exec ackcheck -- /ackcheck verify -run "$run" -out "/tmp/$run" > "$out/verify.json" 2> "$out/verify.err" || log "verify failed"
pq "select pg_switch_wal()" > /dev/null   # so the restore includes the last writes
sleep 30
log "restore of the latest archived state"
"$here/scripts/restore.sh" "$run-restore" | sed 's/^/  /'
log "done: $out"
