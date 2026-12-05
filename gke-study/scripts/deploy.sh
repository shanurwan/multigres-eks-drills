#!/usr/bin/env bash
# Deploy the 3-cell Multigres cluster onto the GKE cluster from gke-study/terraform.
# Creates the admin password and the GCS HMAC Secret straight from their sources
# (never printed or written to disk), fills gke-study/manifests/cluster.yaml and applies.
#   gke-study/scripts/deploy.sh            # wait for Healthy (WAIT, default 15m)
#   NO_WAIT=1 gke-study/scripts/deploy.sh  # G1: apply and look, don't wait
set -euo pipefail
export MSYS_NO_PATHCONV=1   # Git Bash on Windows: do not rewrite /paths passed to kubectl

here="$(cd "$(dirname "$0")/.." && pwd)"
tf() { (cd "$here/terraform" && terraform output -raw "$1"); }
list() { (cd "$here/terraform" && terraform output -json "$1") | tr -d '[]" \r\n' | tr ',' '\n'; }

for bin in terraform kubectl openssl gcloud; do
  command -v "$bin" >/dev/null || { echo "missing: $bin" >&2; exit 1; }
done

ns=multigres-demo
mapfile -t zones < <(list zones)
[ "${#zones[@]}" -eq 3 ] || { echo "expected 3 zones, got ${#zones[@]}" >&2; exit 1; }
region="$(tf region)"
bucket="$(tf backup_bucket)"

labelled=0
for z in "${zones[@]}"; do
  n="$(kubectl get nodes -l "topology.k8s.aws/zone-id=$z" --no-headers 2>/dev/null | wc -l)"
  [ "$n" -ge 1 ] && labelled=$((labelled + 1))
done
echo "nodes labelled topology.k8s.aws/zone-id: $labelled of 3 zones"
if [ "$labelled" -lt 3 ] && [ -z "${NO_WAIT:-}" ]; then
  echo "cells pinned by zoneId cannot schedule without that label; run with NO_WAIT=1 to record it (G1)" >&2
  exit 1
fi

kubectl get ns "$ns" >/dev/null 2>&1 || kubectl create ns "$ns"
if ! kubectl -n "$ns" get secret multigres-admin-password >/dev/null 2>&1; then
  kubectl -n "$ns" create secret generic multigres-admin-password \
    --from-literal=password="$(openssl rand -hex 24)" >/dev/null
  echo "created secret $ns/multigres-admin-password"
fi
if ! kubectl -n "$ns" get secret multigres-backup-hmac >/dev/null 2>&1; then
  kubectl -n "$ns" create secret generic multigres-backup-hmac \
    --from-literal=AWS_ACCESS_KEY_ID="$(tf backup_access_id)" \
    --from-literal=AWS_SECRET_ACCESS_KEY="$(tf backup_secret)" >/dev/null
  echo "created secret $ns/multigres-backup-hmac"
fi

sed -e "s|ZONE_1|${zones[0]}|" -e "s|ZONE_2|${zones[1]}|" -e "s|ZONE_3|${zones[2]}|" \
    -e "s|BACKUP_BUCKET|$bucket|" -e "s|GCP_REGION|$region|" \
    "${CLUSTER_MANIFEST:-$here/manifests/cluster.yaml}" |
  kubectl apply --server-side -f - 2>&1 | tee "${APPLY_LOG:-/dev/null}"

if [ -n "${NO_WAIT:-}" ]; then
  echo "applied; not waiting (NO_WAIT)"; exit 0
fi
echo "waiting for the cluster to be Healthy (up to ${WAIT:-15m})"
kubectl -n "$ns" wait multigrescluster/demo --for=jsonpath='{.status.phase}'=Healthy --timeout="${WAIT:-15m}"
kubectl -n "$ns" get pods -o wide
