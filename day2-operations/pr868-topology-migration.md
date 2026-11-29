# Global topology migration under load (multigres-operator#868)

Moving a cluster's global topology from the operator-managed etcd to a separate etcd, as the operator's `storage.md` describes, while an application writes through the gateways. Run on 29 Nov 2026 against the merge-base of [multigres-operator#868](https://github.com/multigres/multigres-operator/pull/868) and against the PR.

| Run | Operator | What the operator did | Write impact | Acknowledged (lost) |
|---|---|---|---|---|
| [`pr868main-1`](results/storm-topo-migrate-c500-pr868main-1/) | `2a8365eb` (merge-base) | drained az1, a replica, at 12:25:52, then az2, the primary, at 12:25:57, both as "stranded on a previous global topology" | no successful write from 12:25:59 until multiorch promoted on `LeaderQuorumWritesStalled` at 12:26:44 (47.3 s); 6,934 failed, 8 ambiguous | 507,731 (0) |
| [`pr868head-1`](results/storm-topo-migrate-c500-pr868head-1/) | PR head `05fc13d` | held the move as `TopologyMigrationBlocked`; nothing drained | no gap over 1 s, 0 failed | 525,790 (0) |
| [`pr868abort-1`](results/storm-topo-migrate-c500-pr868abort-1/) | PR head `05fc13d` | held, then the previous `globalTopoServer` was restored after 360 s (14:02:19) | no gap over 1 s, 0 failed; Healthy 130 s after the restore | 526,436 (0) |

Notes from the held state (`pr868head-1`, `migrate-observe.txt`):

- The Shard reported `Available=False` and `RollingUpdate=True`, both with reason `TopologyMigrationBlocked`, while it served writes normally. The MultigresCluster phase stayed `Healthy` throughout. The Warning event `TopologyMigrationBlocked` is in `migrate-events.txt`.
- The run ended with the move still held, so the final "shard NOT Healthy after 15 min" in its `timeline.txt` is the hold, not a failure.
- In `pr868main-1` the managed etcd was not retired within the 20-minute observation window (`toposervers=[demo-global-topo]` at the end). The cause is unknown.

## Setup

- EKS 1.35, three zones, one pool across three cells, `m7i-flex.large` nodes, built with [`terraform`](../terraform/).
- Data plane: the images pinned by operator `2a8365eb`. The PR's operator image was built from `05fc13d` and loaded onto the nodes. `2a8365eb..05fc13d` changes nothing under `config/`, so the PR runs used the `2a8365eb` install manifest with only the image swapped.
- Load: 500 client connections through the gateways and the write checker (every write recorded as acknowledged, failed or ambiguous; every acknowledged insert re-read afterwards, `verify.json`).
- The separate etcd: [`manifests/external-etcd.yaml`](manifests/external-etcd.yaml), three members in their own namespace. Test only (emptyDir, no TLS).
- Each run starts from a fresh cluster on the managed etcd.

## Rerun

```sh
kubectl apply -f day2-operations/manifests/external-etcd.yaml
cd day2-operations
TAG=pr868main WRITE_FOR=22m FAULT_AT=120 TOPO_EXTERNAL=http://ext-etcd.topo-ext.svc:2379 MIGRATE_WAIT=1200 \
  scripts/day2.sh topo-migrate 1
# the abort case: add TOPO_ABORT_AFTER=360
```

The case is `topo-migrate` in [`failure-drill/scripts/drill.sh`](../failure-drill/scripts/drill.sh). One run per case.
