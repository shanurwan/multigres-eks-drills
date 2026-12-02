# storage

What a Multigres shard on EKS does when the primary's EBS volume, or a node, misbehaves without going away. The earlier rounds covered volumes that disappear cleanly (a terminated node, a lost zone) and a volume that fills up. These are the failures in between, the ones that look healthy from most places.

Same cluster, load and write checker as [`../production-scenario`](../production-scenario): three zones, one pooler per zone on a gp3 volume, `MULTI_CELL_AT_LEAST_2`, supafirehose holding 500 connections (2,000 reads/s, 200 writes/s), and the drill writer checking every acknowledged write. EKS 1.35.9, EBS CSI driver v1.68.1, the operator's `current` build of 30 Nov (`8913fb8a`, manifest digest in [`results/_versions`](results/_versions)).

## Summary

**0 of 1,400,594 acknowledged writes lost** across 5 runs.

![Writes per second through each fault, with the fault window and the Shard's phase](results/charts/timelines.png)

| Run | Fault | Write outage | Detected as | What status said |
|---|---|---|---|---|
| [disk-stall 1](results/storm-disk-stall-c500-1), [2](results/storm-disk-stall-c500-2) | primary's data filesystem frozen for 120 s | **19.1 s, 18.1 s** | `LeaderUnhealthy` after 12.5–14 s, new primary 17–19 s after the freeze | `Progressing` from 25 s in; `Healthy` again 23 s after the thaw (run 2) |
| [disk-slow 1](results/storm-disk-slow-c500-1) | primary's volume limited to 50 IOPS and 1 MiB/s for 180 s | **none for 2.5 min, then 19.9 s** | `LeaderQuorumWritesStalled` 167 s in | **`Healthy` throughout**, while throughput fell 75% and p50 write latency went from 6 ms to 95 ms |
| [node-isolate 1](results/storm-node-isolate-c500-1) | primary's node cut off from the network for 12 min | **22.0 s** | `LeaderQuorumWritesStalled` 19.7 s in, new primary at 20.5 s | **`Healthy` / `AllPodsReady` for the first 6.4 min** (the operator was on that node) |
| [node-isolate opnode 2](results/storm-node-isolate-c500-opnode-2) | the operator's node cut off for 12 min; a standby deleted 60 s in | **none** | – | **`Healthy` / `AllPodsReady` for 4.6 min with a pooler missing**; it was recreated 4.9 min after the deletion, once the operator moved |

### What to do about it

| Priority | Action | Why |
|---|---|---|
| 1 | **Alert on what clients see: commit latency and errors, per shard.** Shard phase stays `Healthy` through a slow disk and while the operator is away | disk-slow: 2.5 min at 16x latency, status `Healthy`; opnode: 4.6 min short a pooler, status `Healthy` |
| 2 | **Run the operator with 2 replicas, a PodDisruptionBudget and short `not-ready`/`unreachable` tolerations** (for example 30 s), and keep it off the nodes that hold primaries where possible | the shipped manifest runs 1 replica with the default 300 s; losing its node froze reconciliation for about 6 minutes |
| 3 | **Treat Shard conditions as stale when the operator has not reconciled recently** (for example from `controller_runtime_reconcile_total` or the lease's renew time) | conditions are only as fresh as the last reconcile, and carry no heartbeat |
| 4 | **Have a runbook for a node that is unreachable but not terminated**: confirm the instance is down (stop or terminate it), then apply `node.kubernetes.io/out-of-service` so its pooler pod and EBS volume can move (the Kubernetes procedure; not exercised in these runs) | node-isolate: the pooler stayed bound to the unreachable node for the whole 12 minutes |

## What it means for running Multigres on EKS

1. **A stalled disk is handled, and quickly.** A volume that stops completing I/O while Postgres stays up is the classic gray failure: the process is alive, reads from cache work, health checks that only connect still pass. multiorch noticed in 12.5–14 s and promoted a standby by 17–19 s, both runs, with nothing acknowledged lost. The old primary could not be demoted until its disk came back (`SetPrimary` retries every 6 s), and that did no harm: it could not commit anything either.

2. **A slow disk is invisible until it becomes a stalled one.** At 50 IOPS the primary kept committing, slowly, and nothing in the cluster changed: Shard `Healthy`, `Available=True`, no event. For 2.5 minutes the writer got about 100 acknowledged writes a second instead of 400, and the median write took 95 ms instead of 6 ms. multiorch replaces a leader only when quorum commits stop advancing (`QuorumCommitStaleAfter`, by design: a slow primary that still commits is better than a failover), so the failover came only when the backlog stopped commits outright, after 167 s. During that failover clients saw `57P03` (expected) and 3 × `53300 sorry, too many clients already`. **Alert on commit latency or `pg_stat_io` wait times, not on Shard phase.** It is the same lesson as the slow zone in [`../day2-operations`](../day2-operations): degraded is not detected, only stopped is.

3. **A node that drops off the network is handled by the data plane in about 20 s, but not by the control plane.** The operator runs as **one replica** (leader election is on, there is no second replica to take over), with Kubernetes' default 300 s `not-ready`/`unreachable` tolerations and no PodDisruptionBudget. When its node goes, nothing reconciles until Kubernetes evicts it and it starts elsewhere, about 6 minutes. Meanwhile the Shard's conditions are the last ones written, and they say `Healthy`. In the opnode run a standby was deleted during that window: the shard ran on 2 of 3 poolers for 4.9 minutes and status showed all pods ready. Most Kubernetes operators behave this way. For a hosted fleet it means: **run the operator with 2 replicas, a short toleration and a PDB, and treat a Shard status older than the operator's last reconcile as unknown.**

4. **A cut-off node keeps its pooler and its volume until it comes back.** After the 300 s eviction the old pooler pod sat in `Terminating` for the rest of the 12 minutes, its gp3 volume still attached to the unreachable node, even with a second Ready node in the same zone. Kubernetes cannot confirm the pod is gone, so neither the operator nor the attach/detach controller moves it. The shard ran on 2 of 3 poolers for the whole hold. If a node is known to be dead (its instance stopped or terminated), the `node.kubernetes.io/out-of-service` taint is what releases the pod and the volume; on a node that may still be running it is unsafe, which is why nothing applies it automatically.

5. **After the node came back, the cell took another ~6 minutes to rejoin.** The kubelet restarted the evicted pod's containers before deleting it (startup probe failures), the operator completed the drain at about 17:08 and recreated the pooler on the same node, which rejoined as a standby. The Shard showed `Degraded` from 16:57 until after 17:07 ([`events.txt`](results/storm-node-isolate-c500-1/events.txt)). Not explained further here.

![Latency of acknowledged writes before, during and after the slow disk](results/charts/slow-disk-latency.png)

![When each fault held, when writes stopped, when the shard was short of a pooler, and when status said so](results/charts/status-vs-reality.png)

The second chart is the operational point of this round: in three of the four runs, the Shard's status changed late, briefly, or not at all.

## Failure modes

| Failure | Expected | Observed | Run |
|---|---|---|---|
| Primary's EBS volume stops completing I/O | failover within the leader health window; no acknowledged write lost | as expected: 18–19 s, 0 lost | disk-stall 1, 2 |
| Primary's volume degraded but working | ideally a signal that the primary is slow; failover only if commits stop | no signal for 167 s; failover once commits stopped; 0 lost | disk-slow 1 |
| Primary's node partitioned (instance and volume still running) | failover; the old primary can't commit; it rejoins after the partition | failover in 20.5 s; 0 lost; rejoined as standby ~6 min after the heal | node-isolate 1 |
| Operator's node partitioned | the data plane keeps running; status reflects reality | data plane unaffected; status frozen at `Healthy` until the operator moved (~6 min) | node-isolate opnode 2 |
| A pooler pod deleted while the operator is away | recreated promptly | recreated only after the operator moved: 4.9 min on 2 of 3 | node-isolate opnode 2 |
| A partitioned node's pooler and volume | moved to another node in the zone | stayed on the unreachable node until the partition healed | node-isolate 1 |

## Validation

Every fault is proven on the node itself, not assumed from the command that started it.

- **disk-stall.** The node's own log records `freeze`, `frozen` and `thawed` with nanosecond timestamps (in each run's `fault.txt`). Run 2 adds a probe: a 4 KiB direct write to the frozen volume started 9 s into the freeze, was still pending 5 s later, and completed at 16:22:38.579, **0.8 ms after the thaw**. In run 1 the first probe (a `timeout`-bounded write) could not be killed while blocked, which held the script until the thaw and cut the observer short; the drill writer, `shard-timeline.txt` and logs are complete, and the results were collected by hand (noted in its `timeline.txt`).
- **disk-slow.** The node records `limited … riops=50 wiops=50 rbps=1048576 wbps=1048576`, read back from `io.max` after setting it, and `restored` 180 s later. The effect shows in the writer (p95 9–12 ms before, 97 ms during) and in multiorch's stall detection. The cgroup's `io.stat` gives ~342 write IOs/s in the 30 s before the limit, but this run's last sample during the limit was taken 25 s after it was lifted, so it gives no clean rate under the limit. The script now samples `io.stat` on the node itself at the exact start and end of the limit.
- **node-isolate.** The node's `iptables` counters at the end of the hold show the drops: 17,813 outbound and 15,014 forwarded packets dropped in run 1. The Node went `NotReady` within a minute, recorded every 10–50 s in `storage-observe.txt`.
- **Writes.** Every run's `verify.json` re-reads every acknowledged key from the cluster after it recovers. The charts are rebuilt from each write's own record (`ackcheck/<run>.events.jsonl`) by [`analysis/plot.py`](analysis/plot.py), and its `results/charts/numbers.csv` reproduces each run's longest write gap to the 0.1 s from those records (18.1, 19.9, 22.0, 19.1 s), matching `verify.json`.

## Limits

- One run of disk-slow and one of each node-isolate variant. The disk-stall numbers repeat closely across two runs; the others are single observations.
- `fsfreeze` and `io.max` stand in for AWS Fault Injection Service's `aws:ebs:pause-volume-io`, which service control policies block on free-plan accounts. A frozen filesystem also blocks reads that miss the page cache; a real EBS stall may not look identical.
- The node partition is made by the node's own firewall. EBS traffic does not go through it, so the old primary kept its disk, as it would in a real network partition of an instance.
- In run 1 my laptop's public IP changed during the run, which cut its access to the EKS API near the end. The drill writer runs in the cluster and is unaffected; logs and the verification were collected after access was restored.

## How it works

The three drills are in [`../failure-drill/scripts/drill.sh`](../failure-drill/scripts/drill.sh) (`disk-stall`, `disk-slow`, `node-isolate`), run under load by [`scripts/storage.sh`](scripts/storage.sh). They act on the node through a privileged pod (`nodeshell-*`) that sees the host's root at `/host`, using the node's own `fsfreeze`, cgroup v2 `io.max` and `iptables`. Each fault undoes itself on the node after its hold, without needing the network, and the script undoes it again on exit.

| Drill | Real-world event | Injection | Settings |
|---|---|---|---|
| `disk-stall` | EBS volume stops completing I/O (`io-impaired`, a stuck NVMe queue) | `fsfreeze -f` on the primary's data mount | `STALL_HOLD` (120 s) |
| `disk-slow` | degraded or throttled volume | cgroup v2 `io.max` on the primary pod for its data device, after a 30 s baseline | `SLOW_IOPS` (50), `SLOW_BPS` (1 MiB/s), `SLOW_HOLD` (180 s) |
| `node-isolate` | one node drops off the network; its instance and volumes keep running | the node's `iptables` drop all but loopback. A second node in the zone gives the pooler somewhere to move | `ISOLATE_HOLD` (720 s), `ISOLATE_TARGET=operator` for the operator's node, `ISOLATE_DELETE_STANDBY=1` |

Each run writes `results/storm-<drill>-c500[-tag]-<n>/`: the usual drill files (`timeline.txt`, `shard-timeline.txt`, `verify.json`, `load/`, `logs/`, `events.txt`) plus `fault.txt` (the node's own record of the fault) and `storage-observe.txt` (nodes, pool pods, deletion timestamps, VolumeAttachments, Shard conditions and roles while the fault holds).

## Reproduce

After [`../production-scenario`](../production-scenario) setup (writer and loadgen in a zone other than the primary's):

```sh
storage/scripts/storage.sh disk-stall 1
storage/scripts/storage.sh disk-slow 1
storage/scripts/storage.sh node-isolate 1                                       # scales the primary's zone to 2 nodes first
ISOLATE_TARGET=operator ISOLATE_DELETE_STANDBY=1 TAG=opnode storage/scripts/storage.sh node-isolate 1
```

`node-isolate` leaves the second node in that zone running (scaling back down would let EKS choose which node to drain); scale it down by hand before the next drill, or at teardown.

## EBS modification budget

*1 Dec 2026, same cluster with one pooler per zone (`MULTI_CELL_AT_LEAST_2`), 10 GiB gp3, the drill writer running. Run: [`results/ebs-budget-1`](results/ebs-budget-1).*

EBS allows 4 modifications per volume in a rolling 24 hours. A database that is grown in small steps, by a person or an autoscaler, uses that budget up and then cannot grow at all for up to a day. [`scripts/ebs-budget.sh`](scripts/ebs-budget.sh) grows the default pool through the `MultigresCluster` 5 times by 1 GiB, each step after the previous modification has finished optimizing.

| Grow | Size | All three PVCs resized after |
|---|---|---|
| 1 | 10 → 11 GiB | 69 s |
| 2 | → 12 GiB | 30 s |
| 3 | → 13 GiB | 68 s |
| 4 | → 14 GiB | 68 s |
| 5 | → 15 GiB | **refused** for all three volumes: `VolumeModificationRateExceeded ... Wait until 2026-12-02T17:19:50Z` (24 h after grow 1) |

- **The writer saw nothing:** 410,718 writes acknowledged, 0 failed, 0 lost, no gap; p99 10 ms over the 68 minutes.
- **After the refusal, nothing above the PVC said so.** The `MultigresCluster` asked for 15 GiB, the volumes stayed at 14 GiB, and the Shard and `MultigresCluster` stayed `Healthy`. The only signal is a `VolumeResizeFailed` event on each PVC, repeated by the CSI resizer. The operator's `StorageSpecIgnored` condition is for changes the operator itself declines to make, not for a resize the cloud refuses.
- For each grow the operator restarted one pooler (`az2`, the standby rebuilt in the [disk-fill run](../alerts/README.md) and not streaming) "to expand filesystem on PVC"; the other two were not restarted. Why only that one was not investigated.

**What it means:** grow in few, large steps, and treat the fifth resize of a volume in a day as impossible. If anything grows volumes automatically, it needs to know the budget and alert on `VolumeResizeFailed`, because the cluster's status will not change.

## Volumes encrypted with a customer-managed KMS key

*1 Dec 2026, same cluster on StorageClass `multigres-gp3-kms` ([`manifests/cluster-kms.yaml`](manifests/cluster-kms.yaml)), whose key Terraform creates (`aws_kms_key.ebs`, granted to the EBS CSI driver). Run: [`results/kms-1`](results/kms-1).*

[`scripts/kms.sh`](scripts/kms.sh) deploys on the encrypted class, checks every pool volume is encrypted with the key ([`encryption.txt`](results/kms-1/encryption.txt)), then disables the key under load for 5 minutes, replaces one standby the way the operator's quarantine remediation does (pod and PVC deleted) while the key is still off, and enables the key again.

| Step | Observed |
|---|---|
| Key disabled, 300 s | Shard `Healthy`; writes unaffected. Attached volumes keep working: the key is needed when a volume is created or attached, not for I/O |
| Standby replaced with the key off | new PVC `Pending` for the whole 4 minutes: `ProvisioningFailed`, first `InvalidVolume.NotFound` (EC2 accepts the create, then the volume vanishes), then `AlreadyExists ... parameters on this idempotent request are inconsistent` on every retry. Shard `Progressing`, `PoolsReady: false` |
| Key enabled | volume created and the pod scheduled after 10 s, attached after 13 s, **pod Ready after 49 s**, streaming as a quorum standby by 19:00 |
| Writer, 40 min | **240,000 acknowledged, 0 failed, 0 lost**, no gap |

The provisioning errors are the ones in [aws-ebs-csi-driver#3010](https://github.com/kubernetes-sigs/aws-ebs-csi-driver/issues/3010): a volume whose key is unusable fails asynchronously, and the driver's retry then collides with its own first request. Here the PVC recovered on its own once the key was back.

**What it means:** a disabled or revoked key does not stop a running shard, which is exactly why it can go unnoticed. It stops the first replacement: a node that fails, a pooler the operator rebuilds, a scale-up. Alert on the key's state (CloudTrail `DisableKey`, `ScheduleKeyDeletion`, key policy changes) and on PVCs `Pending` with `ProvisioningFailed`, not on the shard.

The run's own timeline has two wrong lines (a readiness check on a container that does not exist); [`results/kms-1/CORRECTION.txt`](results/kms-1/CORRECTION.txt) gives the real times from the pod's conditions and events, and the script is fixed.

### Reproduce

```sh
storage/scripts/ebs-budget.sh 1    # GROWS (5), STEP_GI (1), RUN_FOR after the last grow (600 s); the writer must be running
storage/scripts/kms.sh 1           # deploys the encrypted cluster itself; needs an empty S3 backup prefix (below)
```

Recreating a cluster with the same name against a non-empty backup prefix does not come up cleanly (see [`../restore-check/results/recreate-same-prefix-1`](../restore-check/results/recreate-same-prefix-1/NOTE.txt)); empty the prefix first: `aws s3 rm s3://<bucket>/multigres-demo --recursive`.
