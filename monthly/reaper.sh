#!/usr/bin/env bash
# Backstop for run.sh: if the lab cluster still exists and no monthly run holds the lock,
# a run died without tearing down. Destroy everything. Run daily from cron.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
export AWS_PROFILE="${AWS_PROFILE:-multigres-lab}" AWS_REGION="${AWS_REGION:-ap-southeast-2}"
lock="${LOCK:-/tmp/eks-monthly.lock}"
exec 9>"$lock"
flock -n 9 || { echo "$(date -u +%FT%TZ) monthly run in progress"; exit 0; }
if aws eks list-clusters --query clusters --output text | grep -qw multigres-lab; then
  echo "$(date -u +%FT%TZ) leftover cluster found; destroying"
  (cd "$here/../terraform" && terraform init -input=false >/dev/null && terraform destroy -auto-approve -input=false)
else
  echo "$(date -u +%FT%TZ) nothing left over"
fi
