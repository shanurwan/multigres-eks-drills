# GCP versions of the cloud faults in ../../failure-drill/scripts/drill.sh.
# Sourced by drill.sh when CLOUD=gcp; uses its variables (ns, out, run, primary_node,
# target_zone, az_hold, here) and functions (log, now).
#
# Same intent as the AWS versions, different machinery:
#   node-terminate  delete the primary's VM; the node pool's instance group recreates it (EC2: ASG)
#   node-reset      hard reset of the primary's VM: no OS shutdown, so no SIGTERM reaches any
#                   container (a power loss or kernel panic); the same VM and disk come back
#   az-down         resize the zone's node pool to 0 through GKE, hold, back to 1
#   az-outage       resize the zone's managed instance group to 0 directly (no GKE drain), hold, back
#   az-partition    two VPC firewall deny rules (in and out) on the zone's network tag, for the
#                   node, pod and service ranges; the API server is reached over its public
#                   endpoint, so kubelet stays connected (as with the EKS NACL cut)
#   ng-upgrade      surge-replace the zone's node by switching its machine type (GKE recreates
#                   nodes one at a time, cordon and drain respecting PDBs), then switch back next run
# Environment: GCP_PROJECT (default: gcloud's), GKE_CLUSTER (multigres-lab), GKE_LOCATION
# (default: from terraform), NG_ALT_MACHINE (default n2d-standard-2).

gcp_project="${GCP_PROJECT:-$(gcloud config get-value project 2>/dev/null)}"
gke_cluster="${GKE_CLUSTER:-multigres-lab}"
gke_location="${GKE_LOCATION:-$(cd "$here/../gke-study/terraform" && terraform output -raw cluster_location)}"
# gcloud.cmd breaks under MSYS_NO_PATHCONV (Git Bash), which drill.sh sets for kubectl.
gc() { ( unset MSYS_NO_PATHCONV MSYS2_ARG_CONV_EXCL; gcloud --project "$gcp_project" --quiet "$@" ); }

pool_for_zone() { echo "z-${1: -1}"; }
mig_for_zone() {
  gc container node-pools describe "$(pool_for_zone "$1")" --cluster "$gke_cluster" --location "$gke_location" \
    --format='value(instanceGroupUrls[0])' | awk -F/ '{print $NF}'
}
nodes_in_zone() { kubectl get nodes -l "topology.kubernetes.io/zone=$1" --no-headers 2>/dev/null | wc -l; }
wait_zone_ready() {
  until kubectl get nodes -l "topology.kubernetes.io/zone=$1" --no-headers 2>/dev/null | grep -q ' Ready '; do sleep 5; done
}

gcp_node_terminate() {
  local z
  z="$(kubectl get node "$primary_node" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}')"
  log "fault: delete VM $primary_node ($z)"
  gc compute instances delete "$primary_node" --zone "$z" >> "$out/fault.txt" 2>&1
  log "VM $primary_node deleted"
}

gcp_node_reset() {
  local z before after
  z="$(kubectl get node "$primary_node" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}')"
  before="$(kubectl get node "$primary_node" -o jsonpath='{.status.nodeInfo.bootID}')"
  echo "boot_id_before=$before" >> "$out/fault.txt"
  log "fault: hard reset VM $primary_node ($z), no shutdown"
  gc compute instances reset "$primary_node" --zone "$z" >> "$out/fault.txt" 2>&1
  log "VM $primary_node reset"
  # Proof: the node reports a new boot ID once kubelet is back.
  local deadline=$(( $(date +%s) + 600 ))
  while :; do
    after="$(kubectl get node "$primary_node" -o jsonpath='{.status.nodeInfo.bootID}' 2>/dev/null)"
    { [ -n "$after" ] && [ "$after" != "$before" ]; } && break
    [ "$(date +%s)" -gt "$deadline" ] && { log "boot ID unchanged after 10 min"; break; }
    sleep 5
  done
  echo "boot_id_after=$after" >> "$out/fault.txt"
  log "node $primary_node back with boot ID ${after:0:8}"
}

gcp_az_down() {
  local pool; pool="$(pool_for_zone "$target_zone")"
  log "fault: resize node pool $pool ($target_zone) to 0"
  gc container clusters resize "$gke_cluster" --node-pool "$pool" --num-nodes 0 --location "$gke_location" >> "$out/fault.txt" 2>&1
  until [ "$(nodes_in_zone "$target_zone")" -eq 0 ]; do sleep 5; done
  log "zone $target_zone has 0 nodes"
  kubectl -n "$ns" get pods -o wide > "$out/pods-zone-down.txt"
  sleep "$az_hold"
  log "restore: resize node pool $pool back to 1"
  gc container clusters resize "$gke_cluster" --node-pool "$pool" --num-nodes 1 --location "$gke_location" >> "$out/fault.txt" 2>&1
  wait_zone_ready "$target_zone"
  log "zone $target_zone has a Ready node again"
}

gcp_az_outage() {
  local mig; mig="$(mig_for_zone "$target_zone")"
  log "fault: instance group $mig ($target_zone) to 0, nothing drained"
  gc compute instance-groups managed resize "$mig" --size 0 --zone "$target_zone" >> "$out/fault.txt" 2>&1
  until [ "$(gc compute instance-groups managed list-instances "$mig" --zone "$target_zone" --format='value(name)' | wc -l)" -eq 0 ]; do sleep 5; done
  log "instances in $target_zone deleted"
  kubectl -n "$ns" get pods -o wide > "$out/pods-zone-down.txt"
  sleep "$az_hold"
  log "restore: instance group $mig back to 1"
  gc compute instance-groups managed resize "$mig" --size 1 --zone "$target_zone" >> "$out/fault.txt" 2>&1
  wait_zone_ready "$target_zone"
  log "zone $target_zone has a Ready node again"
}

gcp_az_partition() {
  local ranges="10.20.0.0/20,10.24.0.0/14,10.28.0.0/20" tag="mg-$target_zone" rin="cut-in-$run" rout="cut-out-$run"
  local pnode; pnode="$(kubectl get nodes -l "topology.kubernetes.io/zone=$target_zone" -o jsonpath='{.items[0].metadata.name}')"
  echo "rules=$rin,$rout tag=$tag (undo: gcloud compute firewall-rules delete $rin $rout)" > "$out/partition-state.txt"
  heal_partition() { gc compute firewall-rules delete "$rin" "$rout" >> "$out/fault.txt" 2>&1 || true; rin=""; }
  trap 'kill $observer 2>/dev/null || true; [ -n "${rin:-}" ] && heal_partition' EXIT
  log "fault: partition $target_zone (tag $tag cut off from $ranges) for ${az_hold}s"
  gc compute firewall-rules create "$rin" --network mg-lab --direction INGRESS --action DENY --rules all \
    --priority 100 --target-tags "$tag" --source-ranges "$ranges" >> "$out/fault.txt" 2>&1
  gc compute firewall-rules create "$rout" --network mg-lab --direction EGRESS --action DENY --rules all \
    --priority 100 --target-tags "$tag" --destination-ranges "$ranges" >> "$out/fault.txt" 2>&1
  echo "partitioned tag=$tag at $(now)" >> "$out/fault.txt"
  local end=$(( $(date +%s) + az_hold ))
  while [ "$(date +%s)" -lt "$end" ]; do
    { echo "== $(now) node $pnode Ready=$(kubectl get node "$pnode" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')"
      "$here/scripts/primary.sh" 2>&1; } >> "$out/partition-observe.txt"
    sleep 10
  done
  log "heal: delete the deny rules"
  heal_partition
  echo "healed at $(now)" >> "$out/fault.txt"
}

gcp_ng_upgrade() {
  local pool cur alt
  pool="$(pool_for_zone "$target_zone")"
  cur="$(gc container node-pools describe "$pool" --cluster "$gke_cluster" --location "$gke_location" --format='value(config.machineType)')"
  alt="${NG_ALT_MACHINE:-n2d-standard-2}"; [ "$cur" = "$alt" ] && alt="e2-standard-2"
  log "fault: node pool $pool ($target_zone) surge replacement, machine type $cur -> $alt"
  echo "pool=$pool machine=$cur->$alt" >> "$out/fault.txt"
  gc container node-pools update "$pool" --cluster "$gke_cluster" --location "$gke_location" \
    --machine-type "$alt" --async --format='value(name)' >> "$out/fault.txt" 2>&1
  sleep 10
  while :; do
    local op
    op="$(gc container operations list --location "$gke_location" --filter="targetLink~$pool AND status!=DONE" --format='value(name)' | head -1)"
    echo "$(now) ${op:-done} $(kubectl get nodes -l "topology.kubernetes.io/zone=$target_zone" --no-headers 2>/dev/null | awk '{printf "%s:%s ", $1, $2}')" >> "$out/ng-update.txt"
    [ -n "$op" ] || break
    sleep 15
  done
  log "node pool $pool update finished"
}
