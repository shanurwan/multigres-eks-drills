#!/usr/bin/env bash
# EBS allows 4 modifications per volume in a rolling 24 h, and each must wait until the previous
# one has finished optimizing. This grows the default pool through the MultigresCluster storage
# size GROWS times (default 5), each step after every pool volume's previous modification has
# completed, with the drill writer running. It records what AWS, the PVCs, the CSI resizer, the
# operator and the Shard status say when AWS refuses the fifth.
#
#   storage/scripts/ebs-budget.sh 1          # GROWS (5), STEP_GI (1), RUN_FOR after the last grow (10 min)
#
# The writer must be running (failure-drill/scripts/writer.sh <zone>). Needs AWS_PROFILE/AWS_REGION.
set -euo pipefail
export MSYS_NO_PATHCONV=1
here="$(cd "$(dirname "$0")/.." && { pwd -W 2>/dev/null || pwd; })"; root="$here/.."
n="${1:?run number}"; ns=multigres-demo
grows="${GROWS:-5}"; step="${STEP_GI:-1}"; run_for="${RUN_FOR:-600}"
run="ebs-budget-$n"; out="$here/results/$run"
[ -e "$out" ] && { echo "$out exists" >&2; exit 1; }
mkdir -p "$out"
now() { date -u +%FT%T.%3NZ; }
log() { echo "$(now) $*" | tee -a "$out/timeline.txt"; }
size_path=/spec/databases/0/tablegroups/0/shards/0/spec/pools/default/storage/size

pvcs() { kubectl -n $ns get pvc --no-headers -o custom-columns=N:.metadata.name | grep -- '-inf-pool-default-'; }
vol_of() { kubectl get pv "$(kubectl -n $ns get pvc "$1" -o jsonpath='{.spec.volumeName}')" -o jsonpath='{.spec.csi.volumeHandle}'; }
mapfile -t claims < <(pvcs)
vols=(); for c in "${claims[@]}"; do vols+=("$(vol_of "$c")"); done
printf '%s\n' "${claims[@]}" > "$out/pvcs.txt"
cur_gi="$(kubectl -n $ns get multigrescluster demo -o jsonpath='{.spec.databases[0].tablegroups[0].shards[0].spec.pools.default.storage.size}' | tr -dc 0-9)"
log "start: ${#claims[@]} pool volumes at ${cur_gi}Gi; $grows grows of ${step}Gi"

# ---- observer: every 15 s, the Shard, each PVC's request/capacity/conditions, each volume's AWS modification
(
  while :; do
    echo "== $(now) shard=$(kubectl -n $ns get shard -o jsonpath='{.items[0].status.phase}' 2>/dev/null) mgc=$(kubectl -n $ns get multigrescluster demo -o jsonpath='{.status.phase}' 2>/dev/null)"
    for c in "${claims[@]}"; do
      kubectl -n $ns get pvc "$c" -o jsonpath='{.metadata.name} req={.spec.resources.requests.storage} cap={.status.capacity.storage} cond={.status.conditions[*].type} resize={.status.allocatedResourceStatuses}{"\n"}' 2>/dev/null
    done
    aws ec2 describe-volumes-modifications --volume-ids "${vols[@]}" \
      --query 'VolumesModifications[].[VolumeId,ModificationState,OriginalSize,TargetSize,Progress,StartTime]' --output text 2>&1 | tr -d '\r'
    sleep 15
  done
) > "$out/observer.txt" 2>&1 &
obs=$!
trap 'kill $obs 2>/dev/null || true' EXIT

settled() { # every volume's latest modification completed (or none yet)
  local s; s="$(aws ec2 describe-volumes-modifications --volume-ids "${vols[@]}" --query 'VolumesModifications[].ModificationState' --output text 2>/dev/null | tr -d '\r')"
  ! grep -qE 'modifying|optimizing' <<<"$s"
}

for i in $(seq 1 "$grows"); do
  until settled; do sleep 20; done
  to=$(( cur_gi + step )); cur_gi=$to
  log "grow $i: MultigresCluster pool size -> ${to}Gi"
  kubectl -n $ns patch multigrescluster demo --type=json -p "[{\"op\":\"replace\",\"path\":\"$size_path\",\"value\":\"${to}Gi\"}]" >/dev/null
  deadline=$(( $(date +%s) + 900 ))
  while :; do
    done_n=0; for c in "${claims[@]}"; do [ "$(kubectl -n $ns get pvc "$c" -o jsonpath='{.status.capacity.storage}')" = "${to}Gi" ] && done_n=$((done_n+1)); done
    [ "$done_n" = "${#claims[@]}" ] && { log "grow $i: all ${#claims[@]} PVCs at ${to}Gi"; break; }
    [ "$(date +%s)" -gt "$deadline" ] && { log "grow $i: $done_n of ${#claims[@]} PVCs at ${to}Gi after 15 min"; break; }
    sleep 10
  done
done

log "holding $run_for s after the last grow"
sleep "$run_for"

# ---- collect
kubectl -n $ns get events --sort-by=.lastTimestamp > "$out/events.txt" 2>&1 || true
for c in "${claims[@]}"; do kubectl -n $ns describe pvc "$c"; done > "$out/pvc-describe.txt" 2>&1
kubectl -n kube-system logs deploy/ebs-csi-controller -c csi-resizer --since=3h > "$out/csi-resizer.txt" 2>&1 || true
kubectl -n kube-system logs deploy/ebs-csi-controller -c ebs-plugin --since=3h | grep -iE 'modif|resize|error' > "$out/csi-ebs-plugin.txt" 2>&1 || true
kubectl -n multigres-operator logs deploy/multigres-operator-controller-manager --since=3h | grep -iE 'storage|pvc|resize|expand|error' > "$out/operator-lines.txt" 2>&1 || true
kubectl -n $ns get shard -o yaml > "$out/shard-after.yaml"
kubectl -n $ns get multigrescluster demo -o yaml > "$out/multigrescluster-after.yaml"
aws ec2 describe-volumes-modifications --volume-ids "${vols[@]}" --output json | tr -d '\r' > "$out/modifications.json"
log "done: $out"
