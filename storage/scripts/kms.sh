#!/usr/bin/env bash
# Pool volumes encrypted with a customer-managed KMS key, and the key disabled under load.
#   1. deploy the cluster with storage/manifests/cluster-kms.yaml (needs an empty S3 prefix; see
#      restore-check/results/recreate-same-prefix-1) and check every pool volume is encrypted with the key
#   2. start the writer's run, disable the key, wait KEY_OFF_HOLD s (default 300): does the shard keep working?
#   3. with the key still disabled, replace one standby the way the operator does it (delete pod + PVC):
#      can a new volume be created and attached?
#   4. enable the key; time until the replaced standby is back and streaming
#
#   storage/scripts/kms.sh 1        # writer must already run (failure-drill/scripts/writer.sh <zone>)
set -euo pipefail
export MSYS_NO_PATHCONV=1
here="$(cd "$(dirname "$0")/.." && { pwd -W 2>/dev/null || pwd; })"; root="$here/.."
n="${1:?run number}"; ns=multigres-demo; hold="${KEY_OFF_HOLD:-300}"
run="kms-$n"; out="$here/results/$run"; [ -e "$out" ] && { echo "$out exists" >&2; exit 1; }; mkdir -p "$out"
now() { date -u +%FT%T.%3NZ; }
log() { echo "$(now) $*" | tee -a "$out/timeline.txt"; }
key="$(cd "$root/terraform" && terraform output -raw kms_key_arn)"
key_id="${key##*/}"

# ---- 1. deploy on encrypted volumes
sed "s|KMS_KEY_ARN|$key|" "$here/manifests/cluster-kms.yaml" > "$out/.cluster-kms.yaml"
CLUSTER_MANIFEST="$out/.cluster-kms.yaml" WAIT=20m bash "$root/failure-drill/scripts/deploy.sh" < /dev/null > "$out/deploy.txt" 2>&1
rm -f "$out/.cluster-kms.yaml"
for c in $(kubectl -n $ns get pvc --no-headers -o custom-columns=N:.metadata.name | grep -- '-inf-pool-default-'); do
  v="$(kubectl get pv "$(kubectl -n $ns get pvc "$c" -o jsonpath='{.spec.volumeName}')" -o jsonpath='{.spec.csi.volumeHandle}')"
  echo "$c $(aws ec2 describe-volumes --volume-ids "$v" --query 'Volumes[0].[Encrypted,KmsKeyId]' --output text | tr -d '\r' | sed "s|$key|<lab-key>|")"
done | tee "$out/encryption.txt"
log "deployed on multigres-gp3-kms; volumes: $(awk '{print $2}' "$out/encryption.txt" | sort | uniq -c | tr -s ' ' | tr '\n' ' ')"

# ---- observer
(
  while :; do
    echo "== $(now) key=$(aws kms describe-key --key-id "$key_id" --query KeyMetadata.KeyState --output text 2>/dev/null | tr -d '\r') shard=$(kubectl -n $ns get shard -o jsonpath='{.items[0].status.phase} {.items[0].status.message}' 2>/dev/null)"
    timeout 20 "$root/failure-drill/scripts/primary.sh" 2>/dev/null || echo "(primary.sh timed out)"
    kubectl -n $ns get pods --no-headers 2>/dev/null | awk '/-inf-pool-/{print $1, $2, $3}'
    kubectl -n $ns get pvc --no-headers 2>/dev/null | awk '/-inf-pool-/{print $1, $2}'
    sleep 15
  done
) > "$out/observer.txt" 2>&1 &
obs=$!
restore_key() { aws kms enable-key --key-id "$key_id" 2>/dev/null || true; }
trap 'kill $obs 2>/dev/null || true; restore_key' EXIT

kubectl -n $ns exec ackcheck -- sh -c "rm -rf /tmp/$run; mkdir -p /tmp/$run; nohup /ackcheck run -run $run -workers 4 -rate 25 -timeout 2s -duration 40m -out /tmp/$run > /tmp/$run/run.log 2>&1 &"
log "writer start (40m)"
sleep 60

# ---- 2. key off
aws kms disable-key --key-id "$key_id"
log "fault: KMS key disabled ($(aws kms describe-key --key-id "$key_id" --query KeyMetadata.KeyState --output text | tr -d '\r'))"
sleep "$hold"
log "key disabled for ${hold}s; shard $(kubectl -n $ns get shard -o jsonpath='{.items[0].status.phase}')"

# ---- 3. replace a standby while the key is off
victim="$("$root/failure-drill/scripts/primary.sh" | awk '/ standby$/{print $2; exit}')"
vpvc="data-$victim"
log "replace standby $victim: delete PVC $vpvc and pod (what the operator's quarantine remediation does)"
kubectl -n $ns delete pvc "$vpvc" --wait=false >/dev/null
kubectl -n $ns delete pod "$victim" --wait=false >/dev/null
sleep 240
kubectl -n $ns get pod "$victim" -o wide > "$out/victim-key-off.txt" 2>&1 || true
kubectl -n $ns describe pvc "$vpvc" > "$out/victim-pvc-key-off.txt" 2>&1 || true
kubectl -n $ns get events --sort-by=.lastTimestamp | grep -E "$victim|$vpvc" > "$out/victim-events-key-off.txt" 2>&1 || true
log "after 240 s with the key off: pod $(kubectl -n $ns get pod "$victim" -o jsonpath='{.status.phase}' 2>/dev/null), pvc $(kubectl -n $ns get pvc "$vpvc" -o jsonpath='{.status.phase}' 2>/dev/null)"

# ---- 4. key on, time to recovery
aws kms enable-key --key-id "$key_id"
t_on=$(date +%s); log "key enabled"
until [ "$(kubectl -n $ns get pod "$victim" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ] || [ $(( $(date +%s) - t_on )) -gt 1500 ]; do sleep 5; done
log "victim pod Ready $(( $(date +%s) - t_on )) s after the key was enabled"
kubectl -n $ns wait shard --all --for=jsonpath='{.status.phase}'=Healthy --timeout=15m >/dev/null 2>&1 || true
log "shard $(kubectl -n $ns get shard -o jsonpath='{.items[0].status.phase}') $(( $(date +%s) - t_on )) s after the key was enabled"

# ---- writer verify
while kubectl -n $ns exec ackcheck -- sh -c "pgrep -f 'ackcheck run -run $run ' >/dev/null"; do sleep 10; done
kubectl -n $ns exec ackcheck -- /ackcheck verify -run "$run" -out "/tmp/$run" > "$out/verify.json" 2> "$out/verify.err" || log "verify exit code non-zero (see verify.err)"
(cd "$here/results" && kubectl -n $ns cp "ackcheck:/tmp/$run" "$run/ackcheck" >/dev/null 2>&1) || true
kubectl -n $ns get events --sort-by=.lastTimestamp > "$out/events.txt" 2>&1 || true
kubectl -n kube-system logs deploy/ebs-csi-controller -c csi-provisioner --since=2h > "$out/csi-provisioner.txt" 2>&1 || true
kubectl -n kube-system logs deploy/ebs-csi-controller -c csi-attacher --since=2h > "$out/csi-attacher.txt" 2>&1 || true
log "done: $out"
