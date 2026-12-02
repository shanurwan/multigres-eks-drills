#!/usr/bin/env bash
# The migrator's cutover (PHASE EXPORT) needs two multipooler flags the operator has no field
# for: --migration-target-advertise-host/-port (where the source's reverse subscription reaches
# the target: a gateway) and --enable-slot-based-replication (the reverse slot must survive a
# target failover). The gateways need the second one too. Multigres's own migration demo
# (demo/k8s/k8s-multipooler-statefulset.yaml) sets all three.
#
# This scales the operator to 0, so it does not undo the change, adds the flags to the gateway
# Deployments, and recreates each pool pod from its own spec with the flags added, standbys
# first and the primary last. Every other setting stays the operator's. With the operator off,
# nothing replaces a pool pod that is deleted; scripts/drill.sh puts one back from the saved spec.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"; root="$here/../.."
tns=multigres-demo; gw=demo-multigateway.multigres-demo.svc
specs="$here/results/_pool-pod-specs"; mkdir -p "$specs"

kubectl -n multigres-operator scale deploy multigres-operator-controller-manager --replicas=0
kubectl -n multigres-operator rollout status deploy multigres-operator-controller-manager --timeout=2m

for d in $(kubectl -n "$tns" get deploy -o name | grep multigateway); do
  kubectl -n "$tns" get "$d" -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -q enable-slot-based-replication ||
    kubectl -n "$tns" patch "$d" --type=json -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--enable-slot-based-replication=true"}]'
done
for d in $(kubectl -n "$tns" get deploy -o name | grep multigateway); do kubectl -n "$tns" rollout status "$d" --timeout=3m; done

recreate() { # pod name
  local p="$1" f="$specs/$1.json"
  kubectl -n "$tns" get pod "$p" -o json | python3 -c '
import json, sys
pod = json.load(sys.stdin)
gw = sys.argv[1]
md = pod["metadata"]
pod["metadata"] = {k: md[k] for k in ("name", "namespace", "labels", "annotations") if k in md}
pod.pop("status", None)
# The operator sets the multigres.com/pooler-data-ready condition behind this gate;
# with the operator off nothing would, and the pod would never be Ready.
pod["spec"].pop("readinessGates", None)
for c in pod["spec"]["containers"]:
    if c["name"] == "multipooler":
        for a in ("--enable-slot-based-replication=true",
                  "--migration-target-advertise-host=" + gw,
                  "--migration-target-advertise-port=5432"):
            if a not in c["args"]:
                c["args"].append(a)
json.dump(pod, sys.stdout)' "$gw" > "$f"
  kubectl -n "$tns" delete pod "$p" --wait=true
  kubectl -n "$tns" create -f "$f"
  kubectl -n "$tns" wait pod "$p" --for=condition=Ready --timeout=10m
}
mapfile -t order < <("$root/failure-drill/scripts/primary.sh" | sort -k4,4r | awk '{print $2}')   # standbys, then the primary
for p in "${order[@]}"; do
  echo "recreating $p"; recreate "$p"; sleep 20
done
"$root/failure-drill/scripts/primary.sh"
