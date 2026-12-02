#!/usr/bin/env bash
# Verifies a run on both sides and copies its records and the components' logs into results/RUN.
#   source: as the superuser, directly
#   target: through the gateway if it serves, otherwise directly on the primary pooler's Postgres
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"; root="$here/../.."
run="${1:?run}"; ns=migration-src; tns=multigres-demo; out="$here/results/$run"
since="$(head -1 "$out/timeline.txt" | cut -d' ' -f1)"
pod() { kubectl -n "$ns" exec app -- sh -c "$1"; }

pod ". /etc/migcheck/env && migcheck verify -dsn \"\$SRC_ADMIN\" -label source -run $run -out /out/$run/app" > "$out/verify-source.txt" 2>&1 || true
if ! pod ". /etc/migcheck/env && migcheck verify -dsn \"\$GW\" -label target -run $run -out /out/$run/app" > "$out/verify-target.txt" 2>&1; then
  p="$("$root/failure-drill/scripts/primary.sh" | awk '$4 == "primary" {print $2; exit}')"
  ip="$(kubectl -n "$tns" get pod "$p" -o jsonpath='{.status.podIP}')"
  echo "gateway did not serve; verified on the primary pooler $p directly" > "$out/verify-target.txt"
  pod ". /etc/migcheck/env && migcheck verify -dsn \"postgres://postgres:\$GW_PW@$ip:5432/postgres?sslmode=disable\" -label target -run $run -out /out/$run/app" >> "$out/verify-target.txt" 2>&1 || true
fi
kubectl -n "$ns" cp "app:/out/$run" "$out/records" >/dev/null
gzip -9 "$out"/records/app/events-*.jsonl "$out"/records/bystander/events-*.jsonl 2>/dev/null || true

mkdir -p "$out/logs"
for p in $(kubectl -n "$tns" get pods --no-headers -o custom-columns=N:.metadata.name | grep -E 'pool|multiorch|multigateway'); do
  for c in $(kubectl -n "$tns" get pod "$p" -o jsonpath='{.spec.containers[*].name} {.spec.initContainers[*].name}'); do
    kubectl -n "$tns" logs "$p" -c "$c" --since-time="$since" 2>/dev/null | grep -v '^$' > "$out/logs/$p.$c.log" || true
    [ -s "$out/logs/$p.$c.log" ] || rm -f "$out/logs/$p.$c.log"
  done
done
kubectl -n "$ns" logs pg-source-0 --since-time="$since" > "$out/logs/pg-source.log" 2>/dev/null || true
gzip -9 "$out"/logs/*.log 2>/dev/null || true
"$root/failure-drill/scripts/primary.sh" > "$out/poolers-after.txt"
kubectl -n "$tns" get pods -o wide > "$out/pods-after.txt"
kubectl -n "$tns" get multigrescluster demo -o jsonpath='{.status.phase}{"\n"}' > "$out/cluster-phase-after.txt" 2>/dev/null || true
echo "collected $out"
