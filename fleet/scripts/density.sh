#!/usr/bin/env bash
# Many small databases: one MultigresCluster per tenant, each in its own namespace, one cell
# (zone apse2-az1 unless ZONE is set), otherwise the operator's defaults (its "minimal" sample:
# managed global etcd with 3 members, multiadmin, a gateway, multiorch and the default pool),
# plus fsGroup 999 on the pool (finding F1) and 3 poolers: the default 2 never bootstraps (multigres-operator#684).
# Tenants are added one at a time, each waited on until Healthy (or TENANT_WAIT runs out), to
# see what one tenant costs in pods, volumes and requested CPU/memory, and what stops the next one.
#
#   fleet/scripts/density.sh 1        # TENANTS (default 8), ZONE (default apse2-az1), TENANT_WAIT (default 12m)
#   SHARED_ETCD=1 fleet/scripts/density.sh 3   # every tenant's global topology in one shared etcd
#                                              # (apply fleet/manifests/shared-etcd.yaml first)
#
# Run it with the demo cluster deleted, so the nodes hold nothing but the tenants and system pods.
set -euo pipefail
export MSYS_NO_PATHCONV=1
here="$(cd "$(dirname "$0")/.." && { pwd -W 2>/dev/null || pwd; })"; root="$here/.."
n="${1:?run number}"; tenants="${TENANTS:-8}"; zone="${ZONE:-apse2-az1}"; wait_for="${TENANT_WAIT:-12m}"
out="$here/results/density-$n"; [ -e "$out" ] && { echo "$out exists" >&2; exit 1; }; mkdir -p "$out"
now() { date -u +%FT%T.%3NZ; }
log() { echo "$(now) $*" | tee -a "$out/timeline.txt"; }
node_state() { # per node in the zone: pods / pod capacity, attached EBS volumes, requested cpu and memory
  for nd in $(kubectl get nodes -l "topology.k8s.aws/zone-id=$zone" -o jsonpath='{.items[*].metadata.name}'); do
    pods=$(kubectl get pods -A --field-selector "spec.nodeName=$nd,status.phase!=Succeeded,status.phase!=Failed" --no-headers 2>/dev/null | wc -l)
    cap=$(kubectl get node "$nd" -o jsonpath='{.status.allocatable.pods}')
    vols=$(kubectl get volumeattachments -o jsonpath="{range .items[?(@.spec.nodeName=='$nd')]}{.metadata.name}{'\n'}{end}" | grep -c . || true)
    req=$(kubectl describe node "$nd" | awk '/Allocated resources/{f=1} f&&/^  cpu/{c=$2" "$3} f&&/^  memory/{m=$2" "$3; print "cpu="c" mem="m; exit}')
    echo "$nd pods=$pods/$cap ebs_attached=$vols $req"
  done
}
log "start: $tenants tenants in $zone; nodes there:"; node_state | tee -a "$out/timeline.txt"
pw="$(openssl rand -hex 16)"
topo=""   # empty: the operator creates a 3-member etcd per tenant
[ -n "${SHARED_ETCD:-}" ] && topo="  globalTopoServer: {external: {endpoints: [http://etcd-0.etcd.fleet-etcd.svc:2379, http://etcd-1.etcd.fleet-etcd.svc:2379, http://etcd-2.etcd.fleet-etcd.svc:2379]}}"
[ -n "$topo" ] && log "global topology: shared etcd in namespace fleet-etcd"
for i in $(seq 1 "$tenants"); do
  t="tenant-$i"
  kubectl create namespace "$t" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl -n "$t" create secret generic multigres-admin-password --from-literal=password="$pw" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: multigres.com/v1alpha1
kind: MultigresCluster
metadata: {name: db, namespace: $t}
spec:
  postgresPasswordSecretRef: {name: multigres-admin-password, key: password}
  pvcDeletionPolicy: {whenDeleted: Delete, whenScaled: Delete}
$topo
  cells:
    - {name: z1, zoneId: $zone}
  databases:
    - name: postgres
      default: true
      tablegroups:
        - name: default
          default: true
          shards:
            - name: "0-inf"
              spec:
                pools:
                  default: {type: readWrite, cells: [z1], replicasPerCell: 3, fsGroup: 999}   # F1; 3 so multiorch can bootstrap (operator#684)
YAML
  t0=$(date +%s)
  if kubectl -n "$t" wait multigrescluster/db --for=jsonpath='{.status.phase}'=Healthy --timeout="$wait_for" >/dev/null 2>&1; then
    log "$t Healthy after $(( $(date +%s) - t0 )) s; $(kubectl -n "$t" get pods --no-headers | wc -l) pods, $(kubectl -n "$t" get pvc --no-headers | wc -l) PVCs"
  else
    log "$t NOT Healthy after $wait_for: phase $(kubectl -n "$t" get multigrescluster db -o jsonpath='{.status.phase}')"
    kubectl -n "$t" get pods -o wide > "$out/$t-pods.txt" 2>&1
    kubectl -n "$t" get events --sort-by=.lastTimestamp | grep -E "FailedScheduling|FailedAttach|Insufficient|Too many|max volume" > "$out/$t-scheduling.txt" 2>&1 || true
    log "$t pending pods: $(kubectl -n "$t" get pods --field-selector status.phase=Pending --no-headers 2>/dev/null | awk '{print $1}' | tr '\n' ' ')"
    log "$t first scheduling message: $(head -1 "$out/$t-scheduling.txt" | cut -c1-220)"
    node_state | tee -a "$out/timeline.txt"
    break
  fi
  node_state >> "$out/nodes-after-$t.txt"
done
log "per-tenant pods (tenant-1): $(kubectl -n tenant-1 get pods --no-headers -o custom-columns=N:.metadata.name | sed 's/-[a-z0-9]\{5,10\}\(-[a-z0-9]\{5\}\)\?$//' | sort | uniq -c | tr -s ' ' | tr '\n' ';')"
# every container with its requests, including native sidecars (the pool's postgres container is an init container)
kubectl -n tenant-1 get pods -o jsonpath='{range .items[*]}{range .spec.initContainers[*]}{"init/"}{.name}{" "}{.resources.requests.cpu}{" "}{.resources.requests.memory}{"
"}{end}{range .spec.containers[*]}{.name}{" "}{.resources.requests.cpu}{" "}{.resources.requests.memory}{"
"}{end}{end}' > "$out/tenant-1-requests.txt"
node_state > "$out/nodes-final.txt"
log "done: $out (tenants left running; delete with: kubectl delete ns tenant-1 ... after deleting each MultigresCluster)"
