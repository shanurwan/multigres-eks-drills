#!/usr/bin/env bash
# Monthly: the real-cloud drills against the newest build the Kind scorecard has scored.
#
# Creates the EKS cluster from terraform/, installs that operator build, deploys the 3-zone
# Multigres cluster, runs a short campaign, saves the results to monthly/results/, and destroys
# everything. Teardown runs on any exit; reaper.sh is the backstop if this process dies.
#
#   SCORECARD=~/scorecard-repo monthly/run.sh
#   DRILLS="az-partition disk-full" monthly/run.sh
#
# Needs: AWS profile multigres-lab, terraform/terraform.tfvars, terraform, aws, kubectl, docker.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"
export AWS_PROFILE="${AWS_PROFILE:-multigres-lab}" AWS_REGION="${AWS_REGION:-ap-southeast-2}"
export KUBECONFIG="$repo/.monthly-kubeconfig"
SCORECARD="${SCORECARD:?path to a multigres-ha-scorecard checkout}"
DRILLS="${DRILLS:-az-partition node-isolate disk-full}"
tag="$(date -u +%Y%m)"
log() { echo "$(date -u +%FT%TZ) $*" | tee -a "$out/timeline.txt"; }
tf() { (cd "$repo/terraform" && terraform "$@"); }

# --- which build: the newest one the scorecard has a run for ------------------------------
install="$(ls -t "$SCORECARD"/results/runs/*/install.yaml | head -1)"
build="$(basename "$(dirname "$install")" | sed 's/.*_//')"
out="$here/results/${tag}_$build"
[ -e "$out/summary.txt" ] && { echo "already ran $tag for $build"; exit 0; }
mkdir -p "$out"; cp "$install" "$out/operator-install.yaml"
log "monthly run $tag, operator build $build"

teardown() {
  log "teardown"
  kubectl -n multigres-demo delete multigrescluster demo --wait=true --timeout=15m >/dev/null 2>&1 || true
  kubectl delete pvc -A --all --wait=true --timeout=10m >/dev/null 2>&1 || true
  bucket="$(tf output -raw backup_bucket 2>/dev/null || true)"
  [ -n "$bucket" ] && aws s3 rm "s3://$bucket" --recursive >/dev/null 2>&1 || true
  for i in 1 2 3; do tf destroy -auto-approve -input=false >> "$repo/.monthly-terraform.log" 2>&1 && break; sleep 60; done
  # Volumes whose PVC was deleted while the CSI driver was already going away stay behind,
  # detached. Only this lab cluster's volumes are touched.
  for v in $(aws ec2 describe-volumes --filters Name=tag-key,Values=kubernetes.io/cluster/multigres-lab Name=status,Values=available --query 'Volumes[].VolumeId' --output text 2>/dev/null); do
    aws ec2 delete-volume --volume-id "$v" >/dev/null 2>&1 && log "deleted leftover volume $v"
  done
  left="$(aws eks list-clusters --query 'length(clusters)' --output text 2>/dev/null || echo '?')"
  vols="$(aws ec2 describe-volumes --filters Name=tag-key,Values=kubernetes.io/created-for/pvc/name --query 'length(Volumes)' --output text 2>/dev/null || echo '?')"
  log "after teardown: eks clusters=$left, pvc volumes=$vols"
  rm -f "$KUBECONFIG"
  # The operator's webhook logs the caller's IAM ARN; the results are public.
  acct="$(aws sts get-caller-identity --query Account --output text 2>/dev/null || true)"
  [ -n "$acct" ] && grep -rlF "$acct" "$out" 2>/dev/null | xargs -r sed -i "s/$acct/<account>/g"
}
trap teardown EXIT

# The write checker; built in a container so the host needs no Go toolchain.
if [ ! -x "$repo/failure-drill/tools/ackcheck/ackcheck" ]; then
  docker run --rm -v "$repo/failure-drill/tools/ackcheck:/src" -w /src -e CGO_ENABLED=0 golang:1.27     sh -c 'go build -o ackcheck . && chown "$(stat -c %u:%g .)" ackcheck'
fi

# --- cluster ------------------------------------------------------------------------------
# The API endpoint only accepts this host's current public address.
ip="$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')"
tf init -input=false >/dev/null
tf apply -auto-approve -input=false -var "admin_cidrs=[\"$ip/32\"]" >> "$repo/.monthly-terraform.log" 2>&1
aws eks update-kubeconfig --name multigres-lab --kubeconfig "$KUBECONFIG" >/dev/null
kubectl wait --for=condition=Ready nodes --all --timeout=15m >/dev/null
log "EKS ready: $(kubectl get nodes --no-headers | wc -l) nodes"

kubectl apply --server-side -f "$out/operator-install.yaml" >/dev/null
kubectl -n multigres-operator rollout status deploy/multigres-operator-controller-manager --timeout=10m >/dev/null
WAIT=25m "$repo/failure-drill/scripts/deploy.sh" > "$out/deploy.txt" 2>&1
log "Multigres Healthy, primary: $("$repo/failure-drill/scripts/primary.sh" | awk '$4=="primary"{print $1}')"

# The writer goes to a zone that is not the primary's; campaign.sh moves it when needed.
pz="$("$repo/failure-drill/scripts/primary.sh" | awk '$4=="primary"{print $1}')"
wz="$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.labels.topology\.k8s\.aws/zone-id}{"\n"}{end}' | sort -u | grep -v "^$pz$" | head -1)"
"$repo/failure-drill/scripts/writer.sh" "$wz" >/dev/null

# --- drills -------------------------------------------------------------------------------
items=""; for d in $DRILLS; do items="$items $d:$tag"; done
export RESULTS_DIR="$out" WRITE_FOR="${WRITE_FOR:-6m}" FILL_LEAVE_MB="${FILL_LEAVE_MB:-1}" GROW_TO="${GROW_TO:-15Gi}"
"$repo/failure-drill/scripts/campaign.sh" "${items# }" 2>&1 | tee -a "$out/timeline.txt" || log "campaign stopped early"

# --- summary ------------------------------------------------------------------------------
python3 "$here/summary.py" "$out" "$build" > "$out/summary.txt" || true
cat "$out/summary.txt" | tee -a "$out/timeline.txt"
