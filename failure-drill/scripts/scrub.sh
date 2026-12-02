#!/usr/bin/env bash
# Replace the AWS account ID with <account-id> in every collected file (failure-drill/, day2-operations/, mesh-istio-ambient/,
# production-scenario/ and its migration/, restore-check/, storage/, durability/, alerts/ and fleet/ results), gzipped logs
# included, so results can be published.
#   AWS_PROFILE=... scripts/scrub.sh
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
acct="$(aws sts get-caller-identity --query Account --output text)"
[[ "$acct" =~ ^[0-9]{12}$ ]] || { echo "could not read the account ID" >&2; exit 1; }
dirs=("$here/results" "$here/findings" "$here/../production-scenario/results" "$here/../production-scenario/migration/results"
  "$here/../restore-check/results" "$here/../day2-operations/results" "$here/../mesh-istio-ambient/results"
  "$here/../storage/results" "$here/../durability/results" "$here/../alerts/results" "$here/../fleet/results")
n=0
while read -r f; do
  [ -n "$f" ] || continue
  sed -i "s/$acct/<account-id>/g" "$f"; echo "scrubbed $f"; n=$((n + 1))
done < <(grep -rl "$acct" "${dirs[@]}" 2>/dev/null || true)
while read -r f; do
  [ -n "$f" ] || continue
  zcat "$f" | sed "s/$acct/<account-id>/g" | gzip -n > "$f.tmp" && mv "$f.tmp" "$f"; echo "scrubbed $f"; n=$((n + 1))
done < <(find "${dirs[@]}" -name '*.gz' -exec zgrep -l "$acct" {} + 2>/dev/null || true)
[ "$n" = 0 ] && echo "clean"
true
