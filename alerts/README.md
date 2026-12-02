# alerts

Which alerts fire when a Multigres shard's volumes fill up: the 11 Prometheus rules the operator ships, and three rules added here on the kubelet's volume statistics. Run once ([`results/disk-fill-1`](results/disk-fill-1)) on the 3-zone cluster from [`../failure-drill`](../failure-drill/failure-drill.md) (`MULTI_CELL_AT_LEAST_2`, one pooler per zone, 10 GiB gp3), operator `8913fb8a`, 1 Dec 2026.

## Summary

| | Result |
|---|---|
| Shipped rules that fired, from 60 min before the primary's disk filled until 15 min after | **0 of 11** |
| Lab rule "volume full within 1 hour" | fired **19 min before** the first refused write, on all three volumes |
| Lab rule "volume full within 15 minutes" (critical) | fired **16.5–17 min before** |
| The shard's status while the disk was full, and for 85 minutes after | `Healthy` / `Ready` |
| What the full disk led to | a standby rebuilt from backup that then looped on `pg_rewind` for at least 85 minutes, never streaming. **Cause:** it was rebuilt from a backup older than the primary's WAL, and Multigres keeps it off the archive ([`ROOT-CAUSE.md`](results/disk-fill-1/ROOT-CAUSE.md)) |

Times are in [`results/disk-fill-1/alerts.txt`](results/disk-fill-1/alerts.txt), read back from Prometheus by [`scripts/alerts.py`](scripts/alerts.py).

## Why the shipped rules stay quiet

The operator's rules cover the operator and the cluster's objects: reconcile errors and slowness, controller saturation, webhook errors, degraded clusters and pools, an unavailable gateway, pool pods stuck, rolling updates and drains stuck, and stale backups. None is about free space. The bundled Prometheus scrapes the operator and `postgres_exporter`, not the kubelet, so `kubelet_volume_stats_*` is not there to alert on, although its ClusterRole already allows `nodes/metrics`. A full disk does not make a pod unready (the pooler keeps running and answers health checks), so the pod-level rules don't see it either.

The lab adds both pieces ([`manifests/`](manifests)):

- [`kubelet-scrape.yaml`](manifests/kubelet-scrape.yaml): an extra scrape job for the kubelets that keeps only `kubelet_volume_stats_*`
- [`disk-rules.yaml`](manifests/disk-rules.yaml): `predict_linear` over 15 min, full within 1 h (warning); over 10 min, full within 15 min (critical); below 10% free (critical)

## What happened at full

1. 16:59:46, the primary (`az2`) ran out of space and Postgres shut down. multiorch saw `LeaderQuorumWritesStalled` and `az3` became primary. `az3` and `az1` were only a few hundred MiB from full themselves, because the data had replicated to them.
2. The old primary's `pg_rewind` failed for lack of space, and left its data directory unusable. At 17:02:59 the operator's quarantine remediation replaced it: "pg_rewind modified the data directory and did not complete ... wiping data PVC to re-bootstrap from backup".
3. The new `az2` pooler restored from the S3 backup, then logged "servers diverged, running pg_rewind" / "pg_rewind completed" about 3 times a minute. It never streamed: at 17:22 and again at 18:28, the primary's `pg_stat_replication` listed only `az1`. In between, the volumes were grown online to 14 GiB ([`../storage`](../storage/README.md#ebs-modification-budget)); the loop continued. Its record is in [`STATE-AT-1722.txt`](results/disk-fill-1/STATE-AT-1722.txt), and why it never streamed in [`ROOT-CAUSE.md`](results/disk-fill-1/ROOT-CAUSE.md).
4. Throughout, the Shard said `Healthy` / `Ready` and commits were confirmed by `az1` alone.

The run had no drill writer (rows were inserted on the primary by the script), so it makes no claim about acknowledged writes.

## What it means

1. **Add disk alerts before running Multigres on EBS.** They are cheap: one scrape job and three rules gave 17–19 minutes of warning at this fill rate.
2. **A full disk is not over when the space is back.** Here it cost a pooler, and its replacement did not rejoin replication in the 85 minutes watched, with status `Healthy`. Count streaming standbys (`pg_stat_replication` on the primary) rather than trusting pod readiness.
3. **The operator's quarantine remediation works as described:** a pooler whose data directory `pg_rewind` broke was replaced from backup without anyone acting. What follows the rebuild is the problem: the backup it restored was taken before the fill, the primary no longer held the 7.8 GiB of WAL since then, and a cohort member is not allowed to read the archive, so it could never catch up. Multigres took "not streaming" for divergence and ran a `pg_rewind` that had nothing to do, every 22 s ([`ROOT-CAUSE.md`](results/disk-fill-1/ROOT-CAUSE.md), worked out from the logs; two links are inferred).

## Reproduce

Needs the operator's monitoring stack ([`../failure-drill/scripts/observability.sh`](../failure-drill/scripts/observability.sh)) and a fresh cluster (the run leaves the volumes full).

```sh
alerts/scripts/disk-fill.sh 1     # RATE_MB (150) every FILL_EVERY s (30), HOLD_FULL (900) once full
```

It applies the two lab manifests, patches the Prometheus resource to add the scrape job, fills the database until the primary refuses a write, holds, then writes `alerts.txt` for the window from 60 minutes before the first refused write to the end of the hold.
