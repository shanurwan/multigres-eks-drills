#!/usr/bin/env bash
# Replace the AWS account ID with <account-id> in every collected file (failure-drill/, day2-operations/, mesh-istio-ambient/,
# production-scenario/, restore-check/, storage/, durability/, alerts/ and fleet/ results), so results can be published.
#   AWS_PROFILE=... scripts/scrub.sh
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
acct="$(aws sts get-caller-identity --query Account --output text)"
[[ "$acct" =~ ^[0-9]{12}$ ]] || { echo "could not read the account ID" >&2; exit 1; }
files="$(grep -rl "$acct" "$here/results" "$here/findings" "$here/../production-scenario/results" "$here/../restore-check/results" "$here/../day2-operations/results" "$here/../mesh-istio-ambient/results" "$here/../storage/results" "$here/../durability/results" "$here/../alerts/results" "$here/../fleet/results" 2>/dev/null || true)"
[ -z "$files" ] && { echo "clean"; exit 0; }
echo "$files" | while read -r f; do sed -i "s/$acct/<account-id>/g" "$f"; echo "scrubbed $f"; done
