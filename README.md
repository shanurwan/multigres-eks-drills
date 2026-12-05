# multigres-eks-drills

Failure drills for [Multigres](https://github.com/multigres/multigres), the Vitess-style sharding and high-availability layer for Postgres, on Amazon EKS across three availability zones. Each drill breaks something on purpose while an application writes through the gateway, and measures what the application sees: how long writes pause, which errors come back, and whether every acknowledged write survives.

This is an independent test lab, not an official Multigres or Supabase project, and not a production reference architecture.

## Results at a glance

- **0 of 13,701,178 acknowledged writes lost** across 68 recorded runs: pod and node kills, a whole zone down or cut off from the network, node group and operator upgrades, rolling image upgrades, switchovers, full disks, the operator switched off and the topology store without quorum, stalled and slow EBS volumes, a node partitioned from the network, a replica's volume replaced, WAL archiving to S3 broken, EBS resizes refused and the volumes' KMS key disabled.
- **A live migration into Multigres with its own migrator lost nothing when run as documented, and lost acknowledged writes in three other ways.** The cutover under 200 writes/s took 0.85 s and a rollback worked, with every write on both sides. But the operator as released cannot cut over at all, the only way out (`DROP MIGRATION`) lost 4,917 writes when it met a failover, a cutover without `quiesce_roles` lost 1,760, and a target failover in the minute after the cutover silently ended the way back, which the documented repair could not restore. While a migration exists, every other application on the target database is down ([migration](production-scenario/migration/README.md)).
- **With the operator's default durability policy (`AT_LEAST_2`) and 2 poolers per zone, losing the primary's zone stops writes until the zone returns.** multiorch correctly refuses to fail over, because the lost zone could still be committing on its own (in the partition runs it was: 60,000 of 60,000 writes there acknowledged, none lost). A real zone outage looked the same: 442 s without a writable primary, Shard never `Degraded`. `MULTI_CELL_AT_LEAST_2` failed over in 20 s ([durability](durability/README.md)).
- **Rebuilding a lost cluster from its own S3 repository lost 93% of its rows.** The new poolers restored the base backup, then stopped replaying the archived WAL within seconds and a leader was appointed (reproduced twice): 2,243,779 of 2,401,881 rows missing, with the cluster reporting Healthy after 192 s. The same repository restored every row with `pgbackrest restore` ([restore check, R3](restore-check/README.md#r3-whole-cluster-lost-and-rebuilt-from-s3)).
- **WAL archiving can fail silently.** With `s3:PutObject` denied for 10 minutes, the Shard reported `BackupHealthy=True` throughout and no shipped alert covers archiving; it caught up with no gap afterwards ([R2](restore-check/README.md#r2-wal-archiving-to-s3-broken-for-10-minutes)).
- **A stalled EBS volume is handled in under 20 s; a slow one is invisible.** With the primary's filesystem frozen, multiorch failed over in 17–19 s. With it throttled to 50 IOPS, writes ran 16 times slower for 2.5 minutes with the shard Healthy, until commits stalled outright ([storage](storage/README.md)).
- **The operator is a single replica.** When its node dropped off the network, the Shard's status stayed Healthy for about 6 minutes, including 4.6 minutes with a pooler missing ([storage](storage/README.md)).
- **Failover after an unplanned primary loss takes 1–4 s or about 20 s**, depending on which of multiorch's two detection paths fires. With the gateway's default buffer limits the slow path becomes an error and reconnect storm ([multigres#1734](https://github.com/multigres/multigres/issues/1734)); longer limits remove it ([production scenario](production-scenario/scenario.md)).
- **A slow zone hurt more than a dead one.** 100 ms of extra delay on the primary's zone took writes from 6 ms to 205 ms and cut throughput by 88%. Nothing failed over and the shard reported Healthy in all 116 checks ([day-2 weekend runs](day2-operations/weekend-2026-11-28.md)).
- **A full disk.** Writes failed until a standby took over, and the old primary could not step down for 13–18 minutes, because stepping down writes to the full disk ([day-2 operations](day2-operations/blog.md), [weekend runs](day2-operations/weekend-2026-11-28.md)).
- **None of the operator's 11 alerts fired with a full disk;** two kubelet-based rules fired 17–19 minutes before it filled. The full disk then cost a pooler: rebuilt from backup, it looped on `pg_rewind` for at least 85 minutes without streaming, while the Shard said `Healthy` ([alerts](alerts/README.md)). The cause, from the logs and source: the backup it restored predated the primary's oldest WAL, and Multigres keeps a cohort member off the archive ([root cause](alerts/results/disk-fill-1/ROOT-CAUSE.md)).
- **A disabled KMS key, or an exhausted EBS resize budget, changes nothing in the cluster's status.** Running volumes kept working with the key off, but a replaced standby could not get a volume until it was back; the fifth resize in 24 hours was refused by AWS with the shard `Healthy` ([storage](storage/README.md#ebs-modification-budget)).
- **One small database is 10 pods, 7 volumes and 1,200m CPU requested, half of it its own control plane.** A 2-vCPU node held one idle tenant; the second ran out of CPU requests, also with one etcd shared by all tenants. The operator's minimal one-zone sample does not start at all as shipped ([fleet](fleet/README.md), [multigres-operator#684](https://github.com/multigres/multigres-operator/issues/684)).
- **Backups restore completely** (3,033,361 of 3,033,361 acknowledged writes, one restore), but on a quiet database the newest restorable write can be hours old, because `archive_timeout` is 0 ([restore check](restore-check/README.md)).
- **On GKE it needs two workarounds before it starts, and a crash can stall failover for 2 minutes.** Cells placed by zone select an AWS-only node label, and backups to Google Cloud Storage through its S3 API fail, so the cluster never bootstraps. Once running, 19 verified runs lost no acknowledged write; in one of three hard VM resets two multiorchs split the first election and writes stopped for 120 s ([GKE study](gke-study/REPORT.md)).

Each claim links to the write-up, and each write-up links to the raw run folders: every write's record, the verification, the logs.

**Try it in the browser first:** the [interactive lab](https://shanurwan.github.io/multigres-eks-drills/) replays the recorded runs in 3D, with a terminal you type into.

**Run it yourself** on a free-plan AWS account: [`terraform/aws-setup.md`](terraform/aws-setup.md), then [`failure-drill/reproduce.md`](failure-drill/reproduce.md). It costs about USD 0.50 an hour while the cluster exists, about USD 2 for a full round, with a budget alarm included. Tear it down after every session.

## Lessons that apply to any Postgres on Kubernetes

1. **Healthy means the pods are up, not that writes succeed.** Alert on what clients see (write latency and errors) and on free disk space.
2. **A proxy's failover buffer has to outlast detection plus promotion.** If it gives up first, every client retries at once.
3. **With `archive_timeout = 0`, a quiet database's backups can be hours stale** while every backup job reports success.

## Reported upstream

| Finding | Where |
|---|---|
| Upgrading from v0.11.1 with server-side apply fails (`rollingUpdate` is Forbidden with `Recreate`) | [multigres-operator#850](https://github.com/multigres/multigres-operator/issues/850) |
| Pool pods that never had a primary can't be replaced, e.g. after a missing `fsGroup` on EBS (F1, F2) | [multigres-operator#858](https://github.com/multigres/multigres-operator/issues/858) |
| The default gateway buffer is shorter than multiorch's slow detection path (P1) | [multigres#1734](https://github.com/multigres/multigres/issues/1734) |
| Gateway answers valid logins with 28P01 when the primary's Postgres crashes | [multigres#1728](https://github.com/multigres/multigres/issues/1728) |
| Shard stays without a writable primary after a cohort REMOVE | [multigres#1729](https://github.com/multigres/multigres/issues/1729) |

## Tested versions

| Part | Operator | Data plane (`multigres` image) | Dates |
|---|---|---|---|
| [Failure drills](failure-drill/failure-drill.md), [production scenario](production-scenario/scenario.md) | `c9ef95f1` (`sha256:767d2dfa…`) | `ed65d714` | 26 Nov 2026 |
| [Day-2 operations](day2-operations/blog.md) | `c9ef95f1` | `ed65d714`, and `a7e06a8` in runs tagged with it | 26–27 Nov 2026 |
| [Day-2 weekend runs](day2-operations/weekend-2026-11-28.md) | `2a8365eb` | `a7e06a8` and `ed65d714`, alternated | 28–29 Nov 2026 |
| [Storage](storage/README.md), [restore recovery drills](restore-check/README.md#recovery-drills-30-nov-summary) | `8913fb8a` (`sha256:00af519e…`) | `b73d9f40` (`sha256:5c50189c…`) | 30 Nov 2026 |
| [Durability](durability/README.md), [alerts](alerts/README.md), [EBS budget and KMS](storage/README.md#ebs-modification-budget) | `8913fb8a` | `b73d9f40` | 1 Dec 2026 |
| [Fleet](fleet/README.md) | `8913fb8a` | `b73d9f40` | 2 Dec 2026 |
| [Live migration](production-scenario/migration/README.md) | `468d5f0` ([install manifest](production-scenario/migration/results/_versions/operator-install.yaml)), off from run b1 on | `95b4e62` (`sha256:d680b23c…`), `pgctld` `sha256:2740834e…` | 2 Dec 2026 |
| [GKE study](gke-study/REPORT.md) (GKE 1.35, `asia-southeast1`) | `f61f1370` (`sha256:2455a22b…`) | `d272fa9` | 4–5 Dec 2026 |

EKS with Kubernetes 1.35, three `m7i-flex.large` nodes, one per zone, in `ap-southeast-2`. Multigres is alpha; the results hold for these builds.

## Not drilled

- **Major Postgres version upgrades.** The pooler image (`pgctld`) is built `FROM postgres:17.7`, and neither the Multigres nor the operator repository has a `pg_upgrade` path or documents one. There is nothing to drill until there is a procedure.

## Words used here

| Term | Meaning |
|---|---|
| multigateway | the Postgres-protocol proxy clients connect to; it routes to the primary and buffers queries during a failover |
| pooler | one Postgres instance with its multipooler sidecar, one pod each |
| multiorch | decides which pooler is primary and runs failovers |
| cell | a zone; here each cell is one AWS availability zone |
| Shard phase | the operator's status for the shard: `Healthy`, `Progressing` or `Degraded`; it follows pod readiness |

## Layout

| Path | What it is |
|---|---|
| [`terraform/`](terraform/) | the AWS infrastructure: VPC across 3 zones, EKS with one node group per zone, EBS CSI and backups through IRSA, a budget alarm |
| [`terraform/aws-setup.md`](terraform/aws-setup.md) | from a new AWS free-plan account to a running 3-zone EKS cluster, step by step |
| [`failure-drill/failure-drill.md`](failure-drill/failure-drill.md) | summary: results, charts, findings, readiness checklist, limits |
| [`failure-drill/methodology.md`](failure-drill/methodology.md) | system under test, workload, how one run works, what is measured |
| [`failure-drill/scenarios.md`](failure-drill/scenarios.md) | every check and drill, the real-world event behind it, and the question it answers |
| [`failure-drill/failure-modes.md`](failure-drill/failure-modes.md) | how the system can fail, the expected behaviour, and what covers each case |
| [`failure-drill/validation.md`](failure-drill/validation.md) | how each fault is proven applied, checks on the harness, mistakes found |
| [`failure-drill/observability.md`](failure-drill/observability.md) | what is recorded per run and how to read a failover from it |
| [`failure-drill/findings/`](failure-drill/findings/) | problems found, each with evidence, cause, workaround and suggested fix |
| [`failure-drill/reproduce.md`](failure-drill/reproduce.md) | from a new AWS free-plan account to teardown, with known problems |
| `failure-drill/scripts/` | deploy, writer, drill, campaign, primary, scrub |
| `failure-drill/manifests/` | the 3-zone `MultigresCluster` and the writer pod |
| `failure-drill/tools/ackcheck/` | the write checker (Go): records every write, verifies every acknowledged write afterwards |
| `failure-drill/analysis/` | raw runs to CSV (`collect.py`), CSV to charts (`plot.py`) |
| `failure-drill/results/` | one folder per run, `runs.csv`, per-second series, charts, tested versions |
| [`production-scenario/scenario.md`](production-scenario/scenario.md) | reconnect storm (supafirehose, 500 and 2,000 connections) and Supabase Auth logins through a primary pod kill: results, findings P1–P4 |
| [`production-scenario/`](production-scenario/README.md) | how those runs work, what is measured, validation, reproduce |
| [`production-scenario/migration/`](production-scenario/migration/README.md) | a running application's tables moved into Multigres with its migrator, under writes: cutover, rollback, the primary killed during the copy and the cutover, without `quiesce_roles`, the reverse-link repair; every acknowledged write checked on both sides; findings M1–M7 |
| [`restore-check/`](restore-check/README.md) | restores the pgBackRest backup from S3 and checks every acknowledged write against live; point-in-time restore; how far behind a quiet database's backup can be; a replica's volume replaced, WAL archiving broken, and the whole cluster rebuilt from S3 |
| [`storage/`](storage/README.md) | a stalled EBS volume, a slow one, and a node or the operator's node cut off from the network, under load; EBS's 4-modifications-a-day limit; volumes on a customer-managed KMS key with the key disabled |
| [`durability/`](durability/README.md) | the operator's default `AT_LEAST_2` with 2 poolers per zone: the primary's zone cut off and lost |
| [`fleet/`](fleet/README.md) | many small single-zone databases, one `MultigresCluster` each: what one costs and what stops the next |
| [`alerts/`](alerts/README.md) | which alerts fire as the volumes fill, the operator's and three kubelet-based rules added here |
| [`day2-operations/blog.md`](day2-operations/blog.md) | a zone cut off from the VPC, managed node group upgrades, a full primary volume grown online, a rolling Multigres upgrade and switchovers, under the production-scenario load: results, findings D1–D6 |
| [`day2-operations/`](day2-operations/README.md) | how those runs work, the settings, `day2.py` columns, validation |
| [`mesh-istio-ambient/`](mesh-istio-ambient/README.md) | Multigres under Istio ambient: what enrollment and STRICT mTLS need, latency, and the stuck-standby problem seen after primary kills in the mesh |
| [`lab/`](lab/README.md) | the interactive replay page (three.js), its data builder, and the Pages workflow that publishes it |
