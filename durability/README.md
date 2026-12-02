# durability

What the operator's default durability policy, `AT_LEAST_2`, does when the primary's zone is lost or cut off, compared with `MULTI_CELL_AT_LEAST_2`, which every other drill in this repository uses.

Same EKS cluster and drill writer as [`../failure-drill`](../failure-drill/failure-drill.md): three zones, gp3 volumes, S3 backups. The cluster ([`manifests/cluster-at-least-2.yaml`](manifests/cluster-at-least-2.yaml)) sets `durabilityPolicy: AT_LEAST_2` and **2 poolers per cell**, 6 in total. Operator `8913fb8a`, data plane `b73d9f40`, 1 Dec 2026.

## Summary

**0 of 404,531 acknowledged writes lost** across 3 runs (5 writers, including the one inside the cut-off zone).

| Run | Fault | Writes from the other two zones | Writes inside the cut-off zone | Failover |
|---|---|---|---|---|
| [az-partition 1](results/az-partition-at-least-2-1) | primary's zone (`apse2-az1`) cut off from the VPC for 300 s; it also held 2 of 3 etcd members | **no writable primary for 379.8 s**, until the partition healed | 60,000 of 60,000 acknowledged, 0 failed | none |
| [az-partition 2](results/az-partition-at-least-2-2) | primary's zone (`apse2-az3`) cut off for 300 s; etcd quorum on the majority side | **no writable primary for 385.5 s** | 60,000 of 60,000 acknowledged, 0 failed | none; multiorch: `ShardAtRisk` 16 s in, `ShardStuck` 23 s in |
| [az-outage 1](results/az-outage-at-least-2-1) | primary's zone lost: node group scaled to 0, instance terminated, back after 6 min | **no writable primary for 442.4 s** (121,259 × `57P03`), until the zone's node was back | – | none |

With `MULTI_CELL_AT_LEAST_2` and one pooler per zone, the same partition gave a new primary on the majority side in 20.0 s and 20.4 s, and the cut-off side acknowledged nothing after the writes already in flight ([D3](../day2-operations/blog.md#d3-a-zone-cut-off-from-the-network)).

## What happened

`AT_LEAST_2` means a commit needs any 2 nodes of the shard, in any cell. With 2 poolers per cell the primary's own cell meets it alone: the primary and its same-zone standby.

multiorch only fails over when it can be sure the old primary can no longer commit. Its feasibility gate ([`recruitmentFeasible`](https://github.com/multigres/multigres/blob/main/go/services/multiorch/recovery/analysis/leader_needs_replacement_analyzer.go)) requires a majority of the cohort to be reachable **and** the unreachable rest to be unable to satisfy the policy. When the primary's zone is unreachable, the majority side reaches 4 of 6 poolers, but the 2 it cannot reach still satisfy `AT_LEAST_2` between themselves. The gate is not met, multiorch reports `ShardStuck` ("needs a new leader ... but cannot reach a sufficient recruitment quorum"; in its code, "a human must intervene") and does nothing.

In the partition runs that was the right call: the cut-off zone really was still committing. Its own writer, through its own gateway, got every one of its 60,000 writes acknowledged while the other zones got `57P03`. Promoting on the majority side would have given two primaries both acknowledging writes. Nothing was lost on either side, and after the heal both writers' data was all there.

In the outage run the zone was really gone, and multiorch cannot tell that apart from a partition. Writes stopped for 7.4 minutes and came back only when the zone did. Had the zone stayed down, they would not have come back without someone acting.

Throughout the outage, the Shard's phase went between `Healthy` and `Progressing`; it never showed `Degraded`.

## What it means

1. **With `AT_LEAST_2`, a cell that can meet the policy alone is a cell whose loss stops writes.** That happens as soon as a cell holds 2 or more poolers. It is safe (no split brain, no lost write) and it is unavailable, for as long as the zone is gone.
2. **For zone-level availability use `MULTI_CELL_AT_LEAST_2`,** or keep at most one pooler per cell under `AT_LEAST_2`. Two poolers per cell is the natural way to add read capacity or survive a single node in a zone, so the combination is easy to arrive at.
3. **Alert on `ShardStuck` from multiorch.** It fired 23 s into the fault and is the only signal that named the problem. The Shard's phase did not.
4. **Have a runbook for a confirmed zone loss** under `AT_LEAST_2`: once the zone is known to be down (instances terminated), someone has to decide to appoint a leader. That decision is the one multiorch refuses to make, correctly, without knowing the zone is dead.

## Limits

- One run of the outage and two of the partition. The partition runs repeat closely (379.8 s and 385.5 s, both ending at the heal).
- The partition is a network ACL on the zone's subnet (the same as D3), with the instances and their EBS volumes still running.
- The ambiguous writes (8 per main writer, the writes in flight at the cut) are counted as not acknowledged; `verify.json` checks whether each is present.

## Reproduce

Deploy with `CLUSTER_MANIFEST=durability/manifests/cluster-at-least-2.yaml failure-drill/scripts/deploy.sh`, start the writer in a zone other than the primary's (`failure-drill/scripts/writer.sh <zone>`), then:

```sh
export RESULTS_DIR=durability/results AZ_HOLD=300 WRITE_FOR=10m
RUN_NAME=az-partition-at-least-2-1 failure-drill/scripts/drill.sh az-partition 1 <primary zone>   # also starts a writer inside the cut zone
RUN_NAME=az-outage-at-least-2-1 WRITE_FOR=12m failure-drill/scripts/drill.sh az-outage 1 <primary zone>
```

Each run folder has `timeline.txt`, `shard-timeline.txt`, `verify.json` (and `verify-iso.json` for the writer inside the cut-off zone), `partition-observe.txt`, multiorch and pooler logs, and events.
