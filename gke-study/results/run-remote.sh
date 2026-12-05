#!/usr/bin/env bash
# G3b-G9, run from a Linux host: hard node reset x3 (confirms F5's crash path), zone outage x2,
# partition x2, node pool replacement x2, disk full, switchover x3, node terminate, then the
# NetworkPolicy probe.
# Before each drill the writer is moved out of the primary's zone if it is there, so the
# drill (which targets the primary's zone) never breaks the writer's own path.
export KUBECONFIG="$HOME/.kube/gke-lab.yaml" CLOUD=gcp RESULTS_DIR="$PWD/gke/results" GCP_PROJECT=mg-gke-lab-5e91 GKE_LOCATION=asia-southeast1-a
ns=multigres-demo
zones="asia-southeast1-a asia-southeast1-b asia-southeast1-c"

echo "=== start $(date -u +%T) on $(hostname)"

primary_zone() { bash failure-drill/scripts/primary.sh | awk '$4=="primary"{print $1; exit}'; }
writer_zone() {
  kubectl get node "$(kubectl -n $ns get pod ackcheck -o jsonpath='{.spec.nodeName}')" \
    -o jsonpath='{.metadata.labels.topology\.k8s\.aws/zone-id}' 2>/dev/null
}
place_writer() {
  local p w
  kubectl -n $ns wait shard --all --for=jsonpath='{.status.phase}'=Healthy --timeout=15m >/dev/null 2>&1 \
    || echo "shard not Healthy before the drill"
  p="$(primary_zone)"; w="$(writer_zone)"
  if [ -z "$w" ] || [ "$w" = "$p" ]; then
    for z in $zones; do [ "$z" != "$p" ] && break; done
    echo "moving the writer to $z (primary in $p)"
    bash failure-drill/scripts/writer.sh "$z"
  fi
  echo "primary=$p writer=$(writer_zone)"
}
drill() {
  echo "=== $1 $2 $(date -u +%T)"
  place_writer
  bash failure-drill/scripts/drill.sh "$1" "$2" || echo "$1 $2 exited $?"
  ( unset MSYS_NO_PATHCONV; gcloud compute firewall-rules list --project "${GCP_PROJECT:-mg-gke-lab-5e91}" \
      --filter='name~^cut-' --format='value(name)' 2>/dev/null ) | sed 's/^/LEFTOVER firewall rule: /'
}

# Wait for any writer left from an aborted run before the first drill.
busy() { kubectl -n $ns exec "$1" -- sh -c 'pgrep -f "[a]ckcheck run " >/dev/null && echo busy || echo idle' 2>/dev/null || echo unknown; }
until [ "$(busy ackcheck)" != busy ] && [ "$(busy ackcheck-iso)" != busy ]; do sleep 15; done
echo "=== leftover writers finished $(date -u +%T)"
drill az-outage 2
drill az-partition 1
drill az-partition 2
drill ng-upgrade 1
drill ng-upgrade 2
drill disk-full 1
drill switchover 1
drill switchover 2
drill switchover 3
drill node-terminate 1
drill node-reset 4

echo "=== netpol $(date -u +%T)"
out=gke/results/g9-netpol; mkdir -p "$out"
kubectl -n $ns get networkpolicy -o yaml > "$out/policies.yaml"
kubectl -n $ns get networkpolicy -o wide > "$out/policies.txt"
kubectl -n $ns get svc -o wide > "$out/services.txt"
targets="$(kubectl -n $ns get svc -o jsonpath='{range .items[*]}{.metadata.name}{" "}{range .spec.ports[*]}{.port}{" "}{end}{"\n"}{end}')"
script="$(echo "$targets" | awk -v ns=$ns 'NF>1{for(i=2;i<=NF;i++) printf "if nc -z -w3 %s.%s.svc.cluster.local %s; then echo \"open %s:%s\"; else echo \"blocked %s:%s\"; fi; ", $1, ns, $i, $1, $i, $1, $i}')"
kubectl create namespace netpol-probe --dry-run=client -o yaml | kubectl apply -f - >/dev/null
for where in $ns netpol-probe; do
  echo "== from namespace $where" >> "$out/probe.txt"
  kubectl -n "$where" run probe --rm -i --restart=Never --image=alpine:3.20 --command -- sh -c "$script" >> "$out/probe.txt" 2>&1
done
kubectl delete namespace netpol-probe --wait=false >/dev/null
cat "$out/probe.txt"
echo "=== done $(date -u +%T)"
