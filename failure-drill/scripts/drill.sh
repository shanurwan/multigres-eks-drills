#!/usr/bin/env bash
# Run one failure drill and collect everything into results/<drill>-<run>/.
#
#   scripts/drill.sh pod-kill 1
#   scripts/drill.sh node-drain 1
#   scripts/drill.sh node-terminate 1
#   scripts/drill.sh az-down 1 apse2-az3      # zone to take down (default: the primary's zone)
#   scripts/drill.sh az-partition 1           # cut the zone off from the rest of the VPC (NACL), keep it running
#   scripts/drill.sh ng-upgrade 1             # rolling replacement of the zone's managed node group
#   scripts/drill.sh disk-full 1              # fill the primary's volume, then grow it through the MultigresCluster
#   MG_IMAGE=... PGCTLD_IMAGE=... MULTIADMIN_WEB_IMAGE=... scripts/drill.sh mg-upgrade 1   # newer Multigres images
#   scripts/drill.sh switchover 1             # a graceful switch-primary on its own
#   scripts/drill.sh op-upgrade 1             # apply a new operator build over the running one (OP_INSTALL)
#   scripts/drill.sh disk-stall 1             # freeze the primary's data filesystem for STALL_HOLD s (an EBS I/O stall)
#   scripts/drill.sh disk-slow 1              # throttle the primary's data volume to SLOW_IOPS / SLOW_BPS for SLOW_HOLD s
#   scripts/drill.sh node-isolate 1           # drop all network traffic on the primary's node for ISOLATE_HOLD s
#
# The three storage drills (../storage) act on the node through a privileged pod (nodeshell-*)
# that sees the host's root at /host. Each fault undoes itself on the node after its hold,
# without needing the network, and the script undoes it again on exit.
#
# The writer must already run in a zone the drill does not break (scripts/writer.sh).
# az-partition also starts a second writer inside the cut-off zone (pod ackcheck-iso), writing
# through that zone's own gateway, to see whether the isolated side acknowledges anything.
# Environment: WRITE_FOR (default 6m), FAULT_AT (default 60 s), AZ_HOLD (default 240 s),
# AWS_PROFILE / AWS_REGION for the node and zone drills (CLOUD=gcp: see ../gke-study/scripts/gcp-faults.sh), RESULTS_DIR (default results/;
# ../production-scenario uses its own).
set -euo pipefail
export MSYS_NO_PATHCONV=1   # Git Bash on Windows: do not rewrite /paths passed to kubectl

here="$(cd "$(dirname "$0")/.." && pwd)"
drill="${1:?drill: pod-kill | node-drain | node-terminate | az-down | az-outage}"
n="${2:?run number}"
target_zone="${3:-}"
ns=multigres-demo
run="${RUN_NAME:-$drill-$n}"   # RUN_NAME: ../production-scenario names its own runs
results_dir="${RESULTS_DIR:-$here/results}"
out="$results_dir/$run"
write_for="${WRITE_FOR:-6m}"
fault_at="${FAULT_AT:-60}"
az_hold="${AZ_HOLD:-240}"
cluster="multigres-lab"

[ -e "$out" ] && { echo "$out exists; use another run number" >&2; exit 1; }
mkdir -p "$out"
now() { date -u +%FT%T.%3NZ; }
log() { echo "$(now) $*" | tee -a "$out/timeline.txt"; }

# ---- before -----------------------------------------------------------------
writer_zone="$(kubectl get node "$(kubectl -n $ns get pod ackcheck -o jsonpath='{.spec.nodeName}')" \
  -o jsonpath='{.metadata.labels.topology\.k8s\.aws/zone-id}')"
"$here/scripts/primary.sh" > "$out/primary-before.txt"
primary_line="$(grep ' primary$' "$out/primary-before.txt" || true)"
[ -n "$primary_line" ] || { echo "no primary found" >&2; cat "$out/primary-before.txt" >&2; exit 1; }
read -r primary_zone primary_pod primary_node _ <<<"$primary_line"
[ -n "$target_zone" ] || target_zone="$primary_zone"
if [[ "$drill" == az-* ]] && [ "$target_zone" = "$writer_zone" ]; then
  echo "the writer runs in $writer_zone, the zone this drill breaks; move it first" >&2; exit 1
fi
# Only drills that take the primary's node away need the writer elsewhere.
if [[ "$drill" =~ ^(node-drain|node-terminate|node-reset|ng-upgrade|node-isolate)$ ]] && [ "${ISOLATE_TARGET:-primary}" != operator ] && [ "$primary_node" = "$(kubectl -n $ns get pod ackcheck -o jsonpath='{.spec.nodeName}')" ]; then
  echo "the writer shares the primary's node; move it to another zone first" >&2; exit 1
fi
kubectl -n $ns get pods -o wide > "$out/pods-before.txt"
{
  echo "drill=$drill run=$n writer_zone=$writer_zone target_zone=$target_zone"
  echo "primary_before=$primary_pod zone=$primary_zone node=$primary_node"
  echo "operator_image=$(kubectl -n multigres-operator get pods -l control-plane=controller-manager -o jsonpath='{.items[0].status.containerStatuses[0].imageID}')"
  kubectl -n $ns get pod "$primary_pod" -o jsonpath='{range .status.containerStatuses[*]}{.name}={.imageID}{"\n"}{end}{range .status.initContainerStatuses[*]}{.name}={.imageID}{"\n"}{end}'
  echo "kubernetes=$(kubectl version -o json 2>/dev/null | grep -m1 gitVersion | tr -d ' ",' | cut -d: -f2)"
  echo "write_for=$write_for fault_at=${fault_at}s az_hold=${az_hold}s"
} > "$out/run.txt"

# ---- observers --------------------------------------------------------------
start_epoch=$(date +%s)
(
  while :; do
    phase="$(kubectl -n $ns get shard -o jsonpath='{.items[0].status.phase}' 2>/dev/null || echo '?')"
    ready="$(kubectl -n $ns get pods --no-headers 2>/dev/null | awk '/-inf-pool-/{printf "%s ", $2}')"
    echo "$(now) shard=$phase pools_ready=[${ready% }]"
    sleep 2
  done
) > "$out/shard-timeline.txt" 2>&1 &
observer=$!
undo_fault() { :; }   # the storage drills replace this with their own undo
trap 'kill $observer 2>/dev/null || true; undo_fault' EXIT

if [ "$drill" = az-partition ]; then
  # A second writer inside the zone that will be cut off, through that zone's own gateway.
  cell_gw="$(kubectl -n $ns get svc --no-headers -o custom-columns=N:.metadata.name \
    | grep -E "^demo-$(kubectl -n $ns get multigrescluster demo -o jsonpath="{.spec.cells[?(@.zoneId=='$target_zone')].name}")-multigateway-")"
  kubectl -n $ns delete pod ackcheck-iso --ignore-not-found --wait=true >/dev/null
  sed -e "s|WRITER_ZONE|$target_zone|" -e "s|name: ackcheck$|name: ackcheck-iso|" -e "s|@demo-multigateway:|@$cell_gw:|" \
    "$here/manifests/writer.yaml" | kubectl apply -f - >/dev/null
  kubectl -n $ns wait pod/ackcheck-iso --for=condition=Ready --timeout=3m >/dev/null
  (cd "$here" && kubectl -n $ns cp tools/ackcheck/ackcheck ackcheck-iso:/ackcheck)
  kubectl -n $ns exec ackcheck-iso -- chmod +x /ackcheck
  echo "iso_writer=ackcheck-iso zone=$target_zone gateway=$cell_gw" >> "$out/run.txt"
fi

log "writer start ($write_for)"
kubectl -n $ns exec ackcheck -- sh -c "rm -rf /tmp/$run; mkdir -p /tmp/$run; /ackcheck run -run $run -workers 8 -rate 50 -timeout 2s -duration $write_for -out /tmp/$run > /tmp/$run/run.log 2>&1 &"
if [ "$drill" = az-partition ]; then
  log "isolated-zone writer start ($write_for, through $cell_gw)"
  kubectl -n $ns exec ackcheck-iso -- sh -c "rm -rf /tmp/$run-iso; mkdir -p /tmp/$run-iso; /ackcheck run -run $run-iso -workers 4 -rate 25 -timeout 2s -duration $write_for -out /tmp/$run-iso > /tmp/$run-iso/run.log 2>&1 &"
fi
sleep "$fault_at"

# ---- fault ------------------------------------------------------------------
nodegroup_for_zone() {
  kubectl get nodes -l "topology.k8s.aws/zone-id=$1" -o jsonpath='{.items[0].metadata.labels.eks\.amazonaws\.com/nodegroup}'
}
# A privileged pod on a node, with the host's root filesystem at /host (busybox only provides
# chroot; every tool used below is the node's own: fsfreeze, findmnt, lsblk, iptables).
nodeshell() {
  local node="$1" name="nodeshell-${1%%.*}"
  if ! kubectl -n $ns get pod "$name" >/dev/null 2>&1; then
    kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: $name, namespace: $ns, labels: {app: nodeshell}}
spec:
  nodeName: $node
  hostPID: true
  hostNetwork: true
  restartPolicy: Never
  tolerations: [{operator: Exists}]
  containers:
    - name: sh
      image: public.ecr.aws/docker/library/busybox:1.36
      command: ["sleep", "86400"]
      securityContext: {privileged: true}
      volumeMounts: [{name: host, mountPath: /host, mountPropagation: HostToContainer}]
  volumes: [{name: host, hostPath: {path: /}}]
EOF
    kubectl -n $ns wait pod/"$name" --for=condition=Ready --timeout=3m >/dev/null
  fi
  echo "$name"
}
hostsh() { kubectl -n $ns exec "$1" -- chroot /host sh -c "$2"; }
# The primary's data volume as the node sees it: mount path, block device, MAJ:MIN, pod cgroup.
primary_volume() {
  pvc="$(kubectl -n $ns get pod "$primary_pod" -o jsonpath='{.spec.volumes[?(@.persistentVolumeClaim)].persistentVolumeClaim.claimName}' | tr ' ' '\n' | grep '^data-')"
  pv="$(kubectl -n $ns get pvc "$pvc" -o jsonpath='{.spec.volumeName}')"
  puid="$(kubectl -n $ns get pod "$primary_pod" -o jsonpath='{.metadata.uid}')"
  nsp="$(nodeshell "$primary_node")"
  mnt="/var/lib/kubelet/pods/$puid/volumes/kubernetes.io~csi/$pv/mount"
  dev="$(hostsh "$nsp" "findmnt -no SOURCE $mnt" | tr -d '\r')"
  majmin="$(hostsh "$nsp" "lsblk -dno MAJ:MIN $dev" | tr -d ' \r')"
  cg="$(hostsh "$nsp" "find /sys/fs/cgroup/kubepods.slice -maxdepth 3 -type d -name '*pod${puid//-/_}.slice' | head -1" | tr -d '\r')"
  ebs="$(kubectl get pv "$pv" -o jsonpath='{.spec.csi.volumeHandle}')"
  echo "pvc=$pvc pv=$pv ebs=$ebs pod_uid=$puid mount=$mnt device=$dev majmin=$majmin cgroup=$cg" >> "$out/fault.txt"
}
# Every 10 s while a storage fault holds: the node, the primary pod, the volume attachment.
storage_observe() {
  local until_epoch="$1"
  while [ "$(date +%s)" -lt "$until_epoch" ]; do
    { echo "== $(now)"
      kubectl get nodes --no-headers -L topology.k8s.aws/zone-id 2>&1 | awk '{print $1, $2, $NF}'
      kubectl -n $ns get pods -o wide --no-headers 2>&1 | awk '/-inf-pool-/{print $1, $2, $3, $5, $7}'
      kubectl -n $ns get pods -o jsonpath='{range .items[*]}{.metadata.name} deleting={.metadata.deletionTimestamp}{"\n"}{end}' | grep -- '-inf-pool-.*deleting=.' || true
      kubectl get volumeattachment -o jsonpath='{range .items[*]}{.spec.source.persistentVolumeName} node={.spec.nodeName} attached={.status.attached} detachError={.status.detachError.message}{"\n"}{end}' 2>&1
      kubectl -n $ns get shard -o jsonpath='{range .items[*].status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}' 2>&1
      timeout 20 "$here/scripts/primary.sh" 2>&1
    } >> "$out/storage-observe.txt" 2>&1 || true   # an observer must never end the drill
    sleep 10
  done
}
# CLOUD=gcp: the five cloud faults come from ../gke-study/scripts/gcp-faults.sh; the rest are the same.
fault_case="$drill"
if [ "${CLOUD:-aws}" = gcp ] && [[ " node-terminate node-reset az-down az-outage az-partition ng-upgrade " == *" $drill "* ]]; then
  # shellcheck source=../../gke-study/scripts/gcp-faults.sh
  . "$here/../gke-study/scripts/gcp-faults.sh"
  "gcp_${drill//-/_}"
  fault_case=gcp-done
fi
case "$fault_case" in
  gcp-done) ;;
  pod-kill)
    uid="$(kubectl -n $ns get pod "$primary_pod" -o jsonpath='{.metadata.uid}')"
    log "fault: force-delete primary pod $primary_pod (uid $uid)"
    kubectl -n $ns delete pod "$primary_pod" --grace-period=0 --force --wait=false 2>&1 | tee -a "$out/fault.txt"
    echo "deleted uid=$uid" >> "$out/fault.txt"
    ;;
  node-drain)
    log "fault: drain $primary_node"
    kubectl drain "$primary_node" --ignore-daemonsets --delete-emptydir-data --timeout=10m >> "$out/fault.txt" 2>&1 || log "drain did not finish (see fault.txt)"
    log "drain returned; uncordon"
    kubectl uncordon "$primary_node" >> "$out/fault.txt" 2>&1
    ;;
  node-terminate)
    iid="$(kubectl get node "$primary_node" -o jsonpath='{.spec.providerID}' | awk -F/ '{print $NF}')"
    log "fault: terminate instance $iid ($primary_node)"
    aws ec2 terminate-instances --instance-ids "$iid" --query 'TerminatingInstances[0].CurrentState.Name' --output text >> "$out/fault.txt"
    aws ec2 wait instance-terminated --instance-ids "$iid"
    log "instance $iid terminated"
    echo "instance=$iid state=$(aws ec2 describe-instances --instance-ids "$iid" --query 'Reservations[0].Instances[0].State.Name' --output text)" >> "$out/fault.txt"
    ;;
  az-down)
    ng="$(nodegroup_for_zone "$target_zone")"
    log "fault: scale node group $ng ($target_zone) to 0"
    aws eks update-nodegroup-config --cluster-name "$cluster" --nodegroup-name "$ng" \
      --scaling-config minSize=0,maxSize=2,desiredSize=0 --query 'update.id' --output text >> "$out/fault.txt"
    until [ "$(kubectl get nodes -l "topology.k8s.aws/zone-id=$target_zone" --no-headers 2>/dev/null | wc -l)" -eq 0 ]; do sleep 5; done
    log "zone $target_zone has 0 nodes"
    echo "nodes_in_zone_after_scale_down=0 at $(now)" >> "$out/fault.txt"
    kubectl -n $ns get pods -o wide > "$out/pods-zone-down.txt"
    sleep "$az_hold"
    log "restore: scale node group $ng back to 1"
    aws eks update-nodegroup-config --cluster-name "$cluster" --nodegroup-name "$ng" \
      --scaling-config minSize=1,maxSize=2,desiredSize=1 --query 'update.id' --output text >> "$out/fault.txt"
    until kubectl get nodes -l "topology.k8s.aws/zone-id=$target_zone" --no-headers 2>/dev/null | grep -q ' Ready'; do sleep 5; done
    log "zone $target_zone has a Ready node again"
    ;;
  az-outage)
    # An abrupt zone outage: nothing is drained. The node group goes to 0 so nothing replaces
    # the instances, and every instance in the zone is terminated at once.
    ng="$(nodegroup_for_zone "$target_zone")"
    iids="$(kubectl get nodes -l "topology.k8s.aws/zone-id=$target_zone" -o jsonpath='{range .items[*]}{.spec.providerID}{"\n"}{end}' | awk -F/ 'NF{print $NF}' | tr '\n' ' ')"
    log "fault: node group $ng ($target_zone) to 0 and terminate $iids"
    aws eks update-nodegroup-config --cluster-name "$cluster" --nodegroup-name "$ng" \
      --scaling-config minSize=0,maxSize=2,desiredSize=0 --query 'update.id' --output text >> "$out/fault.txt"
    # shellcheck disable=SC2086
    aws ec2 terminate-instances --instance-ids $iids --query 'TerminatingInstances[].[InstanceId,CurrentState.Name]' --output text >> "$out/fault.txt"
    # shellcheck disable=SC2086
    aws ec2 wait instance-terminated --instance-ids $iids
    log "instances terminated: $iids"
    for i in $iids; do echo "instance=$i state=$(aws ec2 describe-instances --instance-ids "$i" --query 'Reservations[0].Instances[0].State.Name' --output text)" >> "$out/fault.txt"; done
    kubectl -n $ns get pods -o wide > "$out/pods-zone-down.txt"
    sleep "$az_hold"
    log "restore: scale node group $ng back to 1"
    aws eks update-nodegroup-config --cluster-name "$cluster" --nodegroup-name "$ng" \
      --scaling-config minSize=1,maxSize=2,desiredSize=1 --query 'update.id' --output text >> "$out/fault.txt"
    until kubectl get nodes -l "topology.k8s.aws/zone-id=$target_zone" --no-headers 2>/dev/null | grep -q ' Ready '; do sleep 5; done
    log "zone $target_zone has a Ready node again"
    ;;
  operator-down|topo-loss)
    # operator-down: the operator is scaled to 0, then the primary's pod is force-deleted. Pool
    # pods are managed by the operator directly (no StatefulSet), so the pod stays gone until the
    # operator returns after OP_DOWN_HOLD seconds; failover itself is multiorch's job.
    # topo-loss: with the operator at 0 (so it doesn't scale etcd back), the managed etcd
    # StatefulSet goes to 1 replica, losing quorum for OP_DOWN_HOLD seconds. With
    # TOPO_KILL_PRIMARY=1 the primary's pod is also force-deleted 60 s in, to see whether a
    # failover can happen without the topology store.
    hold="${OP_DOWN_HOLD:-300}"
    opdep=multigres-operator-controller-manager
    restore_operator() {
      [ "$drill" = topo-loss ] && kubectl -n $ns scale sts demo-global-topo --replicas=3 >> "$out/fault.txt" 2>&1
      kubectl -n multigres-operator scale deploy $opdep --replicas=1 >> "$out/fault.txt" 2>&1
      opdown=""
    }
    opdown=1
    trap 'kill $observer 2>/dev/null || true; [ -n "${opdown:-}" ] && restore_operator' EXIT
    kubectl -n multigres-operator scale deploy $opdep --replicas=0 >> "$out/fault.txt" 2>&1
    kubectl -n multigres-operator wait pod -l control-plane=controller-manager --for=delete --timeout=2m >/dev/null 2>&1
    log "operator scaled to 0"
    if [ "$drill" = operator-down ]; then
      log "fault: delete primary pod $primary_pod (operator down)"
      kubectl -n $ns delete pod "$primary_pod" --grace-period=0 --force --wait=false >> "$out/fault.txt" 2>&1
    else
      # The operator's StatefulSet has persistentVolumeClaimRetentionPolicy whenScaled: Delete, so
      # scaling down deletes the members' volumes and they can't rejoin (seen 2026-11-28). Keep the
      # volumes for this drill; the operator sets its own policy back when it returns.
      kubectl -n $ns patch sts demo-global-topo --type=merge \
        -p '{"spec":{"persistentVolumeClaimRetentionPolicy":{"whenScaled":"Retain"}}}' >> "$out/fault.txt" 2>&1
      log "fault: etcd StatefulSet to 1 replica (quorum lost) for ${hold}s"
      kubectl -n $ns scale sts demo-global-topo --replicas=1 >> "$out/fault.txt" 2>&1
    fi
    end=$(( $(date +%s) + hold )); killed=""
    while [ "$(date +%s)" -lt "$end" ]; do
      if [ "$drill" = topo-loss ] && [ "${TOPO_KILL_PRIMARY:-0}" = 1 ] && [ -z "$killed" ] && [ $(( end - $(date +%s) )) -le $(( hold - 60 )) ]; then
        log "fault: delete primary pod $primary_pod (no topology quorum)"
        kubectl -n $ns delete pod "$primary_pod" --grace-period=0 --force --wait=false >> "$out/fault.txt" 2>&1; killed=1
      fi
      { echo "== $(now)"; kubectl -n $ns get pods --no-headers | awk '/-inf-pool-|global-topo/{print $1, $2, $3}'
        "$here/scripts/primary.sh" 2>&1; } >> "$out/observe.txt"
      sleep 10
    done
    log "heal: operator back$([ "$drill" = topo-loss ] && echo ', etcd back to 3 replicas')"
    restore_operator
    kubectl -n multigres-operator rollout status deploy/$opdep --timeout=5m >> "$out/fault.txt" 2>&1
    if [ "$drill" = topo-loss ]; then
      kubectl -n $ns rollout status sts demo-global-topo --timeout=5m >> "$out/fault.txt" 2>&1 \
        && log "etcd 3 of 3 ready" || log "WARNING: etcd not 3 of 3 ready after 5 min"
    fi
    ;;
  zone-slow)
    # The zone is slow, not down: on the target zone's node, traffic to the other zones' addresses
    # gets netem delay or loss, one phase at a time (SLOW_PHASES, "netem args@seconds;..."),
    # while traffic inside the zone and to the internet is left alone. Egress only, so with the
    # primary in the zone every commit's round trip to a standby carries the delay once.
    pnode="$(kubectl get nodes -l "topology.k8s.aws/zone-id=$target_zone" -o jsonpath='{.items[0].metadata.name}')"
    iid="$(kubectl get node "$pnode" -o jsonpath='{.spec.providerID}' | awk -F/ '{print $NF}')"
    read -r subnet vpc <<<"$(aws ec2 describe-instances --instance-ids "$iid" --query 'Reservations[0].Instances[0].[SubnetId,VpcId]' --output text)"
    subnet_cidr="$(aws ec2 describe-subnets --subnet-ids "$subnet" --query 'Subnets[0].CidrBlock' --output text)"
    vpc_cidr="$(aws ec2 describe-vpcs --vpc-ids "$vpc" --query 'Vpcs[0].CidrBlock' --output text)"
    phases="${SLOW_PHASES:-delay 20ms@180;delay 100ms@180;loss 5%@180}"
    np="netem-$n"
    kubectl -n $ns delete pod "$np" --ignore-not-found --wait=true >/dev/null
    kubectl -n $ns apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $np, namespace: $ns}
spec:
  nodeName: $pnode
  hostNetwork: true
  restartPolicy: Never
  tolerations: [{operator: Exists}]
  containers:
    - name: tc
      image: alpine:3.20
      command: [sh, -c, "apk add --no-cache iproute2-tc >/dev/null && sleep 86400"]
      securityContext: {privileged: true}
YAML
    kubectl -n $ns wait pod/"$np" --for=condition=Ready --timeout=3m >/dev/null
    until kubectl -n $ns exec "$np" -- sh -c 'command -v tc' >/dev/null 2>&1; do sleep 2; done
    devs="$(kubectl -n $ns exec "$np" -- sh -c "ip -o link | awk -F': ' '\$2 ~ /^(eth|ens|enp)/{print \$2}' | cut -d@ -f1 | tr '\n' ' '")"
    [ -n "${devs// /}" ] || { log "no host network devices found on $pnode; not starting"; kubectl -n $ns delete pod "$np" --wait=false >/dev/null; exit 1; }
    tcx() { kubectl -n $ns exec "$np" -- sh -c "$1"; }
    heal_slow() {
      for d in $devs; do tcx "tc qdisc del dev $d root 2>/dev/null" || true; done
      kubectl -n $ns delete pod "$np" --wait=false >/dev/null 2>&1; np=""
    }
    trap 'kill $observer 2>/dev/null || true; [ -n "${np:-}" ] && heal_slow' EXIT
    # prio: band 1 for the zone's own subnet, band 3 (netem) for the rest of the VPC, the default
    # band for everything else (internet, the EKS API endpoint outside the VPC range).
    for d in $devs; do
      tcx "tc qdisc add dev $d root handle 1: prio bands 3 &&
           tc qdisc add dev $d parent 1:3 handle 30: netem delay 0ms &&
           tc filter add dev $d parent 1:0 protocol ip prio 1 u32 match ip dst $subnet_cidr flowid 1:1 &&
           tc filter add dev $d parent 1:0 protocol ip prio 2 u32 match ip dst $vpc_cidr flowid 1:3" >> "$out/fault.txt" 2>&1
    done
    echo "node=$pnode devices=$devs own=$subnet_cidr slowed=$vpc_cidr" >> "$out/fault.txt"
    for d in $devs; do tcx "tc qdisc show dev $d" | grep -q 'netem' || { log "netem not installed on $d; not starting"; exit 1; }; done
    IFS=';' read -ra plist <<<"$phases"
    for ph in "${plist[@]}"; do
      args="${ph%@*}"; secs="${ph##*@}"
      log "fault: $target_zone egress to other zones: netem $args for ${secs}s"
      for d in $devs; do tcx "tc qdisc change dev $d parent 1:3 handle 30: netem $args" >> "$out/fault.txt" 2>&1; done
      sleep "$secs"
    done
    log "heal: netem removed"
    heal_slow
    ;;
  az-partition)
    # The zone keeps running but can't reach the rest of the VPC: its subnet gets a network ACL
    # that allows its own subnet and the internet and denies the VPC's other addresses, both ways.
    # NACLs are stateless, so open connections across the cut stop too.
    pnode="$(kubectl get nodes -l "topology.k8s.aws/zone-id=$target_zone" -o jsonpath='{.items[0].metadata.name}')"
    iid="$(kubectl get node "$pnode" -o jsonpath='{.spec.providerID}' | awk -F/ '{print $NF}')"
    read -r subnet vpc <<<"$(aws ec2 describe-instances --instance-ids "$iid" --query 'Reservations[0].Instances[0].[SubnetId,VpcId]' --output text)"
    subnet_cidr="$(aws ec2 describe-subnets --subnet-ids "$subnet" --query 'Subnets[0].CidrBlock' --output text)"
    vpc_cidr="$(aws ec2 describe-vpcs --vpc-ids "$vpc" --query 'Vpcs[0].CidrBlock' --output text)"
    read -r orig_acl assoc <<<"$(aws ec2 describe-network-acls --filters Name=association.subnet-id,Values="$subnet" \
      --query "NetworkAcls[0].[NetworkAclId, Associations[?SubnetId=='$subnet'].NetworkAclAssociationId | [0]]" --output text)"
    acl="$(aws ec2 create-network-acl --vpc-id "$vpc" --query NetworkAcl.NetworkAclId --output text \
      --tag-specifications "ResourceType=network-acl,Tags=[{Key=Name,Value=$cluster-partition-$run}]")"
    for dir in --ingress --egress; do
      aws ec2 create-network-acl-entry --network-acl-id "$acl" $dir --rule-number 10 --protocol=-1 --cidr-block "$subnet_cidr" --rule-action allow
      aws ec2 create-network-acl-entry --network-acl-id "$acl" $dir --rule-number 20 --protocol=-1 --cidr-block "$vpc_cidr" --rule-action deny
      aws ec2 create-network-acl-entry --network-acl-id "$acl" $dir --rule-number 100 --protocol=-1 --cidr-block 0.0.0.0/0 --rule-action allow
    done
    # If this script dies mid-partition, this file says how to undo it by hand.
    echo "subnet=$subnet orig_acl=$orig_acl partition_acl=$acl (undo: replace the subnet's association back to orig_acl, delete partition_acl)" > "$out/partition-state.txt"
    heal_partition() {
      local a
      a="$(aws ec2 describe-network-acls --network-acl-ids "$acl" --query "NetworkAcls[0].Associations[?SubnetId=='$subnet'].NetworkAclAssociationId | [0]" --output text 2>/dev/null || true)"
      if [ -n "$a" ] && [ "$a" != None ]; then aws ec2 replace-network-acl-association --association-id "$a" --network-acl-id "$orig_acl" >/dev/null; fi
      aws ec2 delete-network-acl --network-acl-id "$acl" && acl=""
    }
    trap 'kill $observer 2>/dev/null || true; [ -n "${acl:-}" ] && heal_partition' EXIT
    log "fault: partition $target_zone (subnet $subnet_cidr cut off from $vpc_cidr) for ${az_hold}s"
    aws ec2 replace-network-acl-association --association-id "$assoc" --network-acl-id "$acl" --query NewAssociationId --output text >> "$out/fault.txt"
    echo "partitioned subnet=$subnet cidr=$subnet_cidr from=$vpc_cidr acl=$acl at $(now)" >> "$out/fault.txt"
    end=$(( $(date +%s) + az_hold ))
    while [ "$(date +%s)" -lt "$end" ]; do
      { echo "== $(now) node $pnode Ready=$(kubectl get node "$pnode" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')"
        "$here/scripts/primary.sh" 2>&1; } >> "$out/partition-observe.txt"
      sleep 10
    done
    log "heal: subnet back on $orig_acl"
    heal_partition
    echo "healed at $(now)" >> "$out/fault.txt"
    ;;
  ng-upgrade)
    # What an AMI or launch template rollout does: EKS starts a new node in the zone, cordons and
    # drains the old one (respecting PodDisruptionBudgets) and terminates it. The launch template
    # gets a new version with the same settings, so only the replacement itself is tested.
    ng="$(nodegroup_for_zone "$target_zone")"
    read -r lt_id lt_ver <<<"$(aws eks describe-nodegroup --cluster-name "$cluster" --nodegroup-name "$ng" --query 'nodegroup.launchTemplate.[id,version]' --output text)"
    new_ver="$(aws ec2 create-launch-template-version --launch-template-id "$lt_id" --source-version "$lt_ver" \
      --version-description "drill $run: unchanged settings" --launch-template-data '{}' --query LaunchTemplateVersion.VersionNumber --output text)"
    log "fault: node group $ng ($target_zone) rolling update, launch template version $lt_ver -> $new_ver (same settings)"
    uid="$(aws eks update-nodegroup-version --cluster-name "$cluster" --nodegroup-name "$ng" --launch-template "id=$lt_id,version=$new_ver" --query update.id --output text)"
    echo "nodegroup=$ng update=$uid launch_template=$lt_ver->$new_ver" >> "$out/fault.txt"
    while :; do
      st="$(aws eks describe-update --name "$cluster" --nodegroup-name "$ng" --update-id "$uid" --query update.status --output text)"
      echo "$(now) $st $(kubectl get nodes -l "topology.k8s.aws/zone-id=$target_zone" --no-headers 2>/dev/null | awk '{printf "%s:%s ", $1, $2}')" >> "$out/ng-update.txt"
      [ "$st" = InProgress ] || break
      sleep 15
    done
    log "node group update $uid: $st"
    aws eks describe-update --name "$cluster" --nodegroup-name "$ng" --update-id "$uid" --output json >> "$out/fault.txt"
    ;;
  disk-full)
    # The primary's data volume fills up (a file takes all but FILL_LEAVE_MB), stays full for
    # DISK_HOLD seconds, then gets the usual fix: a bigger volume through the MultigresCluster
    # (GROW_TO), which the EBS CSI driver expands online. The file is removed after the run.
    leave_mb="${FILL_LEAVE_MB:-64}"; hold="${DISK_HOLD:-180}"; grow_to="${GROW_TO:-15Gi}"
    size_path=/spec/databases/0/tablegroups/0/shards/0/spec/pools/${MG_GROW_POOL:-default}/storage/size
    pexec() { timeout 15 kubectl -n $ns exec "$primary_pod" -c multipooler -- "$@"; }
    avail_mb=$(( $(pexec df -k /var/lib/pooler | awk 'NR==2{print $4}') / 1024 ))
    fill_mb=$(( avail_mb - leave_mb ))
    log "fault: fill $primary_pod's data volume with $fill_mb MiB, leaving $leave_mb MiB"
    pexec fallocate -l "${fill_mb}M" /var/lib/pooler/drill-fill
    echo "filled pod=$primary_pod file=/var/lib/pooler/drill-fill mib=$fill_mb left_mib=$leave_mb at $(now)" >> "$out/fault.txt"
    disk_watch() {
      { echo "== $(now) $1"; { pexec df -m /var/lib/pooler 2>&1 || true; } | tail -1
        kubectl -n $ns get pod "$primary_pod" --no-headers 2>&1 || true
        "$here/scripts/primary.sh" 2>&1 || true; } >> "$out/disk-observe.txt"   # observation only: never end the drill
    }
    end=$(( $(date +%s) + hold ))
    while [ "$(date +%s)" -lt "$end" ]; do disk_watch full; sleep 10; done
    pvc="$(kubectl -n $ns get pod "$primary_pod" -o jsonpath='{.spec.volumes[?(@.persistentVolumeClaim)].persistentVolumeClaim.claimName}' | tr ' ' '\n' | grep '^data-')"
    log "fix: grow the pool volumes to $grow_to through the MultigresCluster"
    kubectl -n $ns patch multigrescluster demo --type=json -p "[{\"op\":\"replace\",\"path\":\"$size_path\",\"value\":\"$grow_to\"}]" >> "$out/fault.txt"
    grow_deadline=$(( $(date +%s) + 900 ))
    until [ "$(kubectl -n $ns get pvc "$pvc" -o jsonpath='{.status.capacity.storage}')" = "$grow_to" ] || [ "$(date +%s)" -gt "$grow_deadline" ]; do
      disk_watch growing; sleep 10
    done
    log "pvc $pvc capacity: $(kubectl -n $ns get pvc "$pvc" -o jsonpath='{.status.capacity.storage}')"
    for i in 1 2 3 4 5 6; do disk_watch grown; sleep 10; done
    kubectl -n $ns get pvc "$pvc" -o yaml > "$out/pvc-after.yaml"
    kubectl -n $ns get events --field-selector "involvedObject.name=$pvc" > "$out/pvc-events.txt" 2>&1 || true
    ;;
  mg-upgrade)
    # A Multigres version upgrade: every component gets newer images (MG_IMAGE, PGCTLD_IMAGE,
    # MULTIADMIN_WEB_IMAGE) through spec.images, and the operator rolls the cluster.
    : "${MG_IMAGE:?MG_IMAGE (ghcr.io/multigres/multigres@sha256:...)}" "${PGCTLD_IMAGE:?PGCTLD_IMAGE}" "${MULTIADMIN_WEB_IMAGE:?MULTIADMIN_WEB_IMAGE}"
    # With MG_GROW_TO, the pool volumes also grow in the same moment, so a filesystem resize
    # runs concurrently with the image rollout (multigres/multigres-operator#866).
    if [ -n "${MG_GROW_TO:-}" ]; then
      log "fault: grow the pool volumes to $MG_GROW_TO together with the image change"
      kubectl -n $ns patch multigrescluster demo --type=json \
        -p "[{\"op\":\"replace\",\"path\":\"/spec/databases/0/tablegroups/0/shards/0/spec/pools/${MG_GROW_POOL:-default}/storage/size\",\"value\":\"$MG_GROW_TO\"}]" >> "$out/fault.txt"
    fi
    log "fault: upgrade images to $MG_IMAGE and $PGCTLD_IMAGE"
    kubectl -n $ns patch multigrescluster demo --type=merge -p "{\"spec\":{\"images\":{\"multigateway\":\"$MG_IMAGE\",\"multiorch\":\"$MG_IMAGE\",\"multipooler\":\"$MG_IMAGE\",\"multiadmin\":\"$MG_IMAGE\",\"multiadminWeb\":\"$MULTIADMIN_WEB_IMAGE\",\"postgres\":\"$PGCTLD_IMAGE\"}}}" >> "$out/fault.txt"
    # Done when every pooler, gateway and orch pod runs the new image and the shard is Healthy.
    upg_deadline=$(( $(date +%s) + 1500 ))
    while [ "$(date +%s)" -lt "$upg_deadline" ]; do
      old="$(kubectl -n $ns get pods -o jsonpath='{range .items[*]}{.metadata.name} {.spec.containers[*].image} {.spec.initContainers[*].image}{"\n"}{end}' \
        | grep -E 'multigateway|multiorch|-inf-pool-' | grep -cvF "${MG_IMAGE#*@}" || true)"
      echo "$(now) pods_on_old_image=$old $(kubectl -n $ns get pods --no-headers | awk '/multigateway|multiorch|-inf-pool-/{printf "%s:%s ", $1, $2}')" >> "$out/rollout.txt"
      [ "$old" = 0 ] && kubectl -n $ns get shard -o jsonpath='{.items[0].status.phase}' | grep -q Healthy && break
      sleep 10
    done
    log "rollout: $(tail -1 "$out/rollout.txt" | cut -d' ' -f2)"
    ;;
  topo-migrate)
    # multigres/multigres-operator#868: move the global topology from the managed etcd to an
    # external one (TOPO_EXTERNAL, a client URL) under load, as storage.md describes. Watch the
    # Shard's RollingUpdate condition, the TopoServers, the pool pods and the primary every 10 s
    # (migrate-observe.txt). Without TOPO_ABORT_AFTER the run ends when the cluster is Healthy with
    # the managed TopoServer retired, or after MIGRATE_WAIT s. With TOPO_ABORT_AFTER=<s> the
    # previous globalTopoServer is restored after that many seconds and the run ends once the
    # cluster is Healthy again.
    : "${TOPO_EXTERNAL:?TOPO_EXTERNAL, e.g. http://ext-etcd.topo-ext.svc:2379}"
    etcd_before="$(kubectl -n $ns get multigrescluster demo -o jsonpath='{.spec.globalTopoServer.etcd}')"
    echo "globalTopoServer.etcd before: $etcd_before" >> "$out/fault.txt"
    log "fault: move the global topology to $TOPO_EXTERNAL"
    kubectl -n $ns patch multigrescluster demo --type=merge \
      -p "{\"spec\":{\"globalTopoServer\":{\"etcd\":null,\"external\":{\"endpoints\":[\"$TOPO_EXTERNAL\"]}}}}" >> "$out/fault.txt" 2>&1 \
      || { log "patch rejected: $(tail -1 "$out/fault.txt")"; }
    t0=$(date +%s); mig_deadline=$(( t0 + ${MIGRATE_WAIT:-1200} )); aborted=""; t_abort=0; last=""
    while [ "$(date +%s)" -lt "$mig_deadline" ]; do
      phase="$(kubectl -n $ns get multigrescluster demo -o jsonpath='{.status.phase}')"
      reason="$(kubectl -n $ns get shard -o jsonpath='{.items[0].status.conditions[?(@.type=="RollingUpdate")].reason}')"
      topos="$(kubectl -n $ns get toposerver --no-headers 2>/dev/null | awk '{print $1}' | tr '\n' ' ')"
      { echo "== $(now) phase=$phase rolling=$reason toposervers=[$topos]"
        kubectl -n $ns get shard -o jsonpath='{range .items[*].status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}' | grep -E '^(RollingUpdate|Available)' | cut -c1-400
        kubectl -n $ns get pods --no-headers | awk '/-inf-pool-|global-topo|multiorch/{print $1, $2, $3}'
        "$here/scripts/primary.sh" 2>&1
      } >> "$out/migrate-observe.txt"
      state="phase=$phase rolling=$reason toposervers=[$topos]"
      [ "$state" != "$last" ] && { log "state: $state"; last=$state; }
      elapsed=$(( $(date +%s) - t0 ))
      if [ -n "${TOPO_ABORT_AFTER:-}" ] && [ -z "$aborted" ] && [ "$elapsed" -ge "$TOPO_ABORT_AFTER" ]; then
        log "abort: restore the previous global topology (managed etcd)"
        kubectl -n $ns patch multigrescluster demo --type=merge \
          -p "{\"spec\":{\"globalTopoServer\":{\"external\":null,\"etcd\":$etcd_before}}}" >> "$out/fault.txt" 2>&1 \
          || log "abort patch rejected: $(tail -1 "$out/fault.txt")"
        aborted=1; t_abort=$(date +%s)
      fi
      if [ -z "${TOPO_ABORT_AFTER:-}" ] && [ "$elapsed" -ge 120 ] && [ "$phase" = Healthy ] && ! echo "$topos" | grep -q global-topo; then
        log "migration finished: Healthy, managed TopoServer retired, after ${elapsed}s"; break
      fi
      if [ -n "$aborted" ] && [ $(( $(date +%s) - t_abort )) -ge 120 ] && [ "$phase" = Healthy ] && [ "$reason" != TopologyMigrationBlocked ]; then
        log "abort finished: Healthy after $(( $(date +%s) - t_abort ))s"; break
      fi
      sleep 10
    done
    log "end: $last"
    kubectl -n $ns get events --sort-by=.lastTimestamp 2>/dev/null | grep -iE 'Topo|Migration|Retire|Drain' > "$out/migrate-events.txt" || true
    ;;
  disk-crash)
    # multigres/multigres-operator#869: the primary's data volume fills (all but FILL_LEAVE_MB),
    # then its postmaster is killed (SIGKILL, PID from postmaster.pid), so Postgres has to run
    # crash recovery on a full disk. If it keeps failing, the pooler quarantines itself after
    # --postgres-unrecoverable-timeout (5 min, 3 attempts). Every 10 s for QUARANTINE_HOLD s:
    # the old primary's pod and data PVC UIDs, the pooler roles, the Shard's conditions
    # (crash-observe.txt), and events naming quarantine. Nothing is repaired afterwards; the
    # cluster is replaced between runs.
    leave_mb="${FILL_LEAVE_MB:-1}"; hold="${QUARANTINE_HOLD:-900}"
    pexec() { timeout 15 kubectl -n $ns exec "$primary_pod" -c multipooler -- "$@"; }
    pvc="$(kubectl -n $ns get pod "$primary_pod" -o jsonpath='{.spec.volumes[?(@.persistentVolumeClaim)].persistentVolumeClaim.claimName}' | tr ' ' '\n' | grep '^data-')"
    echo "old primary pod=$primary_pod uid=$(kubectl -n $ns get pod "$primary_pod" -o jsonpath='{.metadata.uid}') pvc=$pvc uid=$(kubectl -n $ns get pvc "$pvc" -o jsonpath='{.metadata.uid}')" >> "$out/fault.txt"
    avail_mb=$(( $(pexec df -k /var/lib/pooler | awk 'NR==2{print $4}') / 1024 ))
    fill_mb=$(( avail_mb - leave_mb ))
    log "fault: fill $primary_pod's data volume with $fill_mb MiB, leaving $leave_mb MiB"
    pexec fallocate -l "${fill_mb}M" /var/lib/pooler/drill-fill
    sleep 10
    pm="$(timeout 15 kubectl -n $ns exec "$primary_pod" -c postgres -- sh -c 'head -1 /var/lib/pooler/pg_data/postmaster.pid' 2>/dev/null | tr -d '\r')"
    log "fault: SIGKILL the postmaster (pid $pm) on the full disk"
    # The exec stream can end with the process it just killed; that is not a failure here.
    timeout 15 kubectl -n $ns exec "$primary_pod" -c postgres -- sh -c "kill -9 $pm" >> "$out/fault.txt" 2>&1 || echo "kill exec exit $? (expected when the stream ends)" >> "$out/fault.txt"
    end=$(( $(date +%s) + hold )); last=""
    while [ "$(date +%s)" -lt "$end" ]; do
      puid="$(kubectl -n $ns get pod "$primary_pod" -o jsonpath='{.metadata.uid}' 2>/dev/null)"
      vuid="$(kubectl -n $ns get pvc "$pvc" -o jsonpath='{.metadata.uid}' 2>/dev/null)"
      quar="$(kubectl -n $ns get shard -o jsonpath='{.items[0].status}' 2>/dev/null | grep -oiE '"[a-z]*quarantin[a-z]*"[^]}]{0,200}' | head -3 | tr '\n' ' ')"
      { echo "== $(now) pod_uid=$puid pvc_uid=$vuid"
        echo "shard quarantine fields: $quar"
        kubectl -n $ns get shard -o jsonpath='{range .items[*].status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}' | cut -c1-300
        kubectl -n $ns get pods --no-headers | awk '/-inf-pool-/{print $1, $2, $3, $4}'
        "$here/scripts/primary.sh" 2>&1
      } >> "$out/crash-observe.txt"
      state="pod_uid=${puid:-gone} pvc_uid=${vuid:-gone}"
      [ "$state" != "$last" ] && { log "old primary: $state"; last=$state; }
      sleep 10
    done
    log "end: $last"
    kubectl -n $ns get events --sort-by=.lastTimestamp 2>/dev/null | grep -iE 'quarantin|wip|replac' > "$out/crash-events.txt" || true
    timeout 20 kubectl -n $ns logs "$primary_pod" -c multipooler --tail=3000 2>/dev/null | grep -iE 'quarantin|unrecoverable' | tail -20 > "$out/crash-pooler-quarantine.txt" || true
    ;;
  op-upgrade)
    # An operator upgrade: the new build's install.yaml (OP_INSTALL) applied over the running
    # operator with server-side apply, as the README's install command would be used. If the
    # apply hits multigres/multigres-operator#850, the issue's one-time patch is applied and
    # the apply repeated. Done when the operator runs the new image, the data plane has
    # stopped changing for a minute and the Shard is Healthy.
    : "${OP_INSTALL:?OP_INSTALL, the path to the new install.yaml}"
    want="$(grep -m1 -oE 'ghcr.io/multigres/multigres-operator[@:][^"[:space:]]+' "$OP_INSTALL")"
    log "fault: operator upgrade to $want"
    if ! kubectl apply --server-side -f "$OP_INSTALL" >> "$out/fault.txt" 2>&1; then
      if grep -q "rollingUpdate: Forbidden" "$out/fault.txt"; then
        log "apply failed as in #850; applying the one-time strategy patch"
        kubectl -n multigres-operator patch deploy multigres-operator-controller-manager --type=merge \
          -p '{"spec":{"strategy":{"type":"Recreate","rollingUpdate":null}}}' >> "$out/fault.txt" 2>&1
        kubectl apply --server-side -f "$OP_INSTALL" >> "$out/fault.txt" 2>&1 || log "apply failed again (see fault.txt)"
      else
        log "apply failed (see fault.txt)"
      fi
    fi
    kubectl -n multigres-operator rollout status deploy/multigres-operator-controller-manager --timeout=5m >> "$out/fault.txt" 2>&1
    log "operator: $(kubectl -n multigres-operator get deploy multigres-operator-controller-manager -o jsonpath='{.spec.template.spec.containers[0].image}')"
    upg_deadline=$(( $(date +%s) + 1500 )); last=""; same_since=$(date +%s)
    while [ "$(date +%s)" -lt "$upg_deadline" ]; do
      imgs="$(kubectl -n $ns get pods -o jsonpath='{range .items[*]}{.spec.containers[*].image}{"\n"}{end}' | tr ' ' '\n' | sort -u | md5sum | cut -c1-8)"
      [ "$imgs" != "$last" ] && { last=$imgs; same_since=$(date +%s); }
      echo "$(now) images=$imgs $(kubectl -n $ns get pods --no-headers | awk '/multigateway|multiorch|-inf-pool-/{printf "%s:%s ", $1, $2}')" >> "$out/rollout.txt"
      if [ $(( $(date +%s) - same_since )) -ge 60 ] && kubectl -n $ns get shard -o jsonpath='{.items[0].status.phase}' | grep -q Healthy \
         && ! kubectl -n $ns get pods --no-headers | awk '/multigateway|multiorch|-inf-pool-/{split($2,a,"/"); if (a[1]!=a[2]) bad=1} END{exit !bad}'; then
        break
      fi
      sleep 10
    done
    log "rollout settled: $(tail -1 "$out/rollout.txt" | cut -d' ' -f2)"
    ;;
  disk-stall)
    # An EBS volume that stops completing I/O (AWS "io-impaired"): the primary's data filesystem
    # is frozen with fsfreeze, so every write to it blocks while the Postgres processes, the
    # network and reads from cache keep working. The node thaws it after STALL_HOLD s.
    hold="${STALL_HOLD:-120}"
    primary_volume
    undo_fault() { hostsh "$nsp" "fsfreeze -u $mnt" >/dev/null 2>&1 || true; }
    log "fault: freeze $primary_pod's data filesystem ($dev) for ${hold}s"
    hostsh "$nsp" "nohup sh -c 'echo freeze \$(date -u +%T.%N); fsfreeze -f $mnt && echo frozen \$(date -u +%T.%N); sleep $hold; fsfreeze -u $mnt; echo thawed \$(date -u +%T.%N)' > /tmp/drill-$run.fault 2>&1 &"
    t_fault=$(date +%s)
    # Proof the freeze holds: a 4 KiB direct write to the volume, started on the node 5 s in.
    # A write blocked by a freeze cannot be killed, so it runs in the background and logs when
    # it completes: still pending 5 s later, and done at the thaw, if the freeze held.
    sleep 5
    hostsh "$nsp" "nohup sh -c 'echo probe_start \$(date -u +%T.%N); dd if=/dev/zero of=$mnt/.drill-probe bs=4k count=1 oflag=direct 2>/dev/null; echo probe_done \$(date -u +%T.%N)' > /tmp/drill-$run.probe 2>&1 &"
    sleep 5
    hostsh "$nsp" "cat /tmp/drill-$run.probe" | sed 's/^/5 s after start: /' | tee -a "$out/fault.txt"
    storage_observe $(( t_fault + hold + 5 ))
    hostsh "$nsp" "cat /tmp/drill-$run.probe; rm -f $mnt/.drill-probe" | tee -a "$out/fault.txt"
    hostsh "$nsp" "cat /tmp/drill-$run.fault" | tee -a "$out/fault.txt"
    log "thawed"
    storage_observe $(( $(date +%s) + 60 ))
    ;;
  disk-slow)
    # A degraded volume rather than a stopped one: the primary pod's cgroup is limited to
    # SLOW_IOPS reads and writes per second and SLOW_BPS bytes per second on its data device
    # (cgroup v2 io.max), for SLOW_HOLD s. Everything else on the node is untouched.
    hold="${SLOW_HOLD:-180}"; iops="${SLOW_IOPS:-50}"; bps="${SLOW_BPS:-1048576}"
    primary_volume
    hostsh "$nsp" "grep -qw io /sys/fs/cgroup/kubepods.slice/cgroup.subtree_control" \
      || { log "the io controller is not enabled under kubepods.slice; cannot throttle"; exit 1; }
    undo_fault() { hostsh "$nsp" "echo '$majmin riops=max wiops=max rbps=max wbps=max' > $cg/io.max" >/dev/null 2>&1 || true; }
    # Proof the limit holds: the node itself samples the cgroup's io.stat for the device 30 s
    # before the limit, as it is set, and just before it is removed, so the achieved rate with
    # and without the limit comes from exact timestamps. The steps run from a script on the node.
    log "fault: limit $primary_pod's data device ($dev, $majmin) to $iops IOPS and $bps B/s for ${hold}s (after a 30 s baseline)"
    kubectl -n $ns exec -i "$nsp" -- chroot /host sh -c "cat > /tmp/drill-$run.sh" <<EOF
st() { echo "io.stat \$1 \$(date -u +%s.%N) \$(grep '^$majmin ' $cg/io.stat)"; }
st pre; sleep 30; st start
echo '$majmin riops=$iops wiops=$iops rbps=$bps wbps=$bps' > $cg/io.max && echo "limited \$(date -u +%T.%N) \$(cat $cg/io.max)"
sleep $hold; st hold_end
echo '$majmin riops=max wiops=max rbps=max wbps=max' > $cg/io.max; echo "restored \$(date -u +%T.%N) \$(cat $cg/io.max)"
EOF
    hostsh "$nsp" "nohup sh /tmp/drill-$run.sh > /tmp/drill-$run.fault 2>&1 &"
    storage_observe $(( $(date +%s) + 30 + hold + 5 ))
    hostsh "$nsp" "cat /tmp/drill-$run.fault" | tee -a "$out/fault.txt"
    log "limit removed"
    storage_observe $(( $(date +%s) + 60 ))
    ;;
  node-isolate)
    # One node, not a zone, cut off: its own firewall drops everything but loopback, so the
    # kubelet stops reporting, nothing reaches the pods on it, and its EBS volumes stay attached
    # and writable (EBS is not on the node's network). A second node in the same zone gives the
    # pooler somewhere to move with its volume. Held ISOLATE_HOLD s (default 720), longer than
    # the 300 s NoExecute eviction and the 6 min the attach/detach controller waits before a
    # forced detach. The node restores its own rules after the hold.
    hold="${ISOLATE_HOLD:-720}"
    # ISOLATE_TARGET=operator cuts off the node running the operator instead (refused if the
    # primary is on it): the control plane fails while the data plane does not.
    target_node="$primary_node"
    if [ "${ISOLATE_TARGET:-primary}" = operator ]; then
      target_node="$(kubectl -n multigres-operator get pods -l control-plane=controller-manager -o jsonpath='{.items[0].spec.nodeName}')"
      [ "$target_node" != "$primary_node" ] || { log "the operator shares the primary's node; nothing to separate"; exit 1; }
    fi
    tzone="$(kubectl get node "$target_node" -o jsonpath='{.metadata.labels.topology\.k8s\.aws/zone-id}')"
    echo "isolate_target=${ISOLATE_TARGET:-primary}" >> "$out/fault.txt"
    ng="$(nodegroup_for_zone "$tzone")"
    if [ "$(kubectl get nodes -l "topology.k8s.aws/zone-id=$tzone" --no-headers | grep -c ' Ready')" -lt 2 ]; then
      log "setup: a second node in $tzone ($ng to 2)"
      aws eks update-nodegroup-config --cluster-name "$cluster" --nodegroup-name "$ng" \
        --scaling-config minSize=1,maxSize=2,desiredSize=2 --query 'update.id' --output text >> "$out/fault.txt"
      until [ "$(kubectl get nodes -l "topology.k8s.aws/zone-id=$tzone" --no-headers 2>/dev/null | grep -c ' Ready')" -ge 2 ]; do sleep 10; done
      log "setup: 2 Ready nodes in $tzone"
    fi
    kubectl get pods -A -o wide --field-selector spec.nodeName="$target_node" > "$out/pods-on-isolated-node.txt"
    if [ "$target_node" = "$primary_node" ]; then primary_volume; else nsp="$(nodeshell "$target_node")"; fi
    rules="iptables -w -I FORWARD 1 -j DROP; iptables -w -I OUTPUT 1 -j DROP; iptables -w -I OUTPUT 1 -o lo -j ACCEPT; iptables -w -I INPUT 1 -j DROP; iptables -w -I INPUT 1 -i lo -j ACCEPT"
    unrules="iptables -w -D INPUT -i lo -j ACCEPT; iptables -w -D INPUT -j DROP; iptables -w -D OUTPUT -o lo -j ACCEPT; iptables -w -D OUTPUT -j DROP; iptables -w -D FORWARD -j DROP"
    iid="$(kubectl get node "$target_node" -o jsonpath='{.spec.providerID}' | awk -F/ '{print $NF}')"
    echo "isolated_node=$target_node instance=$iid hold=${hold}s" >> "$out/fault.txt"
    log "fault: isolate node $target_node ($iid) for ${hold}s"
    # The exec cannot return once the rules are in, so it is started in the background and killed.
    hostsh "$nsp" "nohup sh -c 'echo isolate \$(date -u +%T.%N); $rules; echo rules_in \$(date -u +%T.%N); sleep $hold; for c in INPUT OUTPUT FORWARD; do iptables -w -nvx -L \$c | sed -n 3,4p | sed \"s/^/\$c /\"; done; $unrules; echo restored \$(date -u +%T.%N)' > /tmp/drill-$run.fault 2>&1 &" &
    ex=$!; sleep 5; kill $ex 2>/dev/null || true
    t_iso=$(date +%s)
    if [ -n "${ISOLATE_DELETE_STANDBY:-}" ]; then
      # A second, ordinary event while the node is cut off: a standby pooler pod is deleted 60 s
      # in. Pooler pods are created by the operator, so this shows how long the shard waits.
      sleep 60
      sb="$("$here/scripts/primary.sh" | awk -v n="$target_node" '$4=="standby" && $3!=n {print $2; exit}')"
      log "also: delete standby pod $sb"
      kubectl -n $ns delete pod "$sb" --wait=false >> "$out/fault.txt" 2>&1
    fi
    storage_observe $(( t_iso + hold + 10 ))
    log "hold over; waiting for $target_node to be Ready (up to 5 min)"
    kubectl wait node "$target_node" --for=condition=Ready --timeout=5m >/dev/null 2>&1 \
      && log "$target_node Ready again" \
      || { log "WARNING: $target_node not Ready after 5 min; terminating $iid"; aws ec2 terminate-instances --instance-ids "$iid" >/dev/null; }
    hostsh "$nsp" "cat /tmp/drill-$run.fault" >> "$out/fault.txt" 2>&1 || true
    storage_observe $(( $(date +%s) + 180 ))
    # The second node stays: scaling the group back down lets EKS pick which node to drain.
    ;;
  switchover)
    # A planned switchover on its own: what a node drain or rolling restart asks multiorch for.
    log "fault: multigres cluster switch-primary (graceful)"
    echo 0-inf | kubectl -n $ns exec -i deploy/demo-multiadmin -- /multigres/bin/multigres cluster switch-primary \
      --admin-server localhost:18070 --reason "drill $run" >> "$out/fault.txt" 2>&1
    log "switch-primary returned"
    ;;
  *) echo "unknown drill $drill" >&2; exit 2 ;;
esac

# ---- after --------------------------------------------------------------------
log "waiting for the writer to finish"
# "running"/"done" from inside the pod; an exec error (no output) means unknown, not done:
# during a node fault the API server can fail to reach even a healthy node for a while.
# [a]ckcheck keeps pgrep from matching the sh -c that runs it.
writer_state() { kubectl -n $ns exec "$1" -- sh -c "pgrep -f '[a]ckcheck run -run $2 ' >/dev/null && echo running || echo done" 2>/dev/null; }
wait_writer() {
  local deadline=$(( $(date +%s) + 1200 )) st
  while :; do
    st="$(writer_state "$1" "$2" || true)"   # set -e: a failed exec must not end the run
    [ "$st" = done ] && return 0
    [ "$(date +%s)" -gt "$deadline" ] && { log "writer $1 state unknown after 20 min"; return 1; }
    sleep 5
  done
}
wait_writer ackcheck "$run"
log "writer finished; waiting for the shard to be Healthy (up to 15 min)"
kubectl -n $ns wait shard --all --for=jsonpath='{.status.phase}'=Healthy --timeout=15m >/dev/null 2>&1 \
  && log "shard Healthy" || log "shard NOT Healthy after 15 min"
kubectl -n $ns exec ackcheck -- /ackcheck verify -run "$run" -out "/tmp/$run" > "$out/verify.json" 2> "$out/verify.err" || log "verify failed (see verify.err)"
# Relative path: kubectl cp reads "C:/..." as pod:path on Windows.
(cd "$results_dir" && kubectl -n $ns cp "ackcheck:/tmp/$run" "$run/ackcheck" >/dev/null)
if [ "$drill" = az-partition ]; then
  wait_writer ackcheck-iso "$run-iso"
  kubectl -n $ns exec ackcheck-iso -- /ackcheck verify -run "$run-iso" -out "/tmp/$run-iso" > "$out/verify-iso.json" 2> "$out/verify-iso.err" || log "isolated writer verify failed (see verify-iso.err)"
  (cd "$results_dir" && kubectl -n $ns cp "ackcheck-iso:/tmp/$run-iso" "$run/ackcheck-iso" >/dev/null)
fi
if [ "$drill" = disk-full ]; then
  kubectl -n $ns exec "$primary_pod" -c multipooler -- rm -f /var/lib/pooler/drill-fill && log "fill file removed"
fi
"$here/scripts/primary.sh" > "$out/primary-after.txt" || true
kubectl -n $ns get pods -o wide > "$out/pods-after.txt"
kubectl -n $ns get events --sort-by=.lastTimestamp > "$out/events.txt" 2>&1 || true
since="$(( $(date +%s) - start_epoch + 60 ))s"
mkdir -p "$out/logs"
kubectl -n multigres-operator logs deploy/multigres-operator-controller-manager --since="$since" > "$out/logs/operator.log" 2>&1 || true
for p in $(kubectl -n $ns get pods --no-headers -o custom-columns=N:.metadata.name | grep -E 'multiorch|multigateway|-inf-pool-'); do
  for c in $(kubectl -n $ns get pod "$p" -o jsonpath='{.spec.initContainers[*].name} {.spec.containers[*].name}'); do
    kubectl -n $ns logs "$p" -c "$c" --since="$since" > "$out/logs/$p.$c.log" 2>/dev/null || true
    kubectl -n $ns logs "$p" -c "$c" --previous > "$out/logs/$p.$c.previous.log" 2>/dev/null || rm -f "$out/logs/$p.$c.previous.log"
  done
done
log "done: $out"
grep -E '"(acked|failed|ambiguous|lost_acked)"' "$out/verify.json" || true
