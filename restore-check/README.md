# restore-check

Do Multigres's backups actually restore, with every acknowledged write in them? This restores the shard's pgBackRest backup from S3 into a throwaway pod and checks the result, row for row, against the live cluster.

Multigres has `multigres cluster verify-backups`, which runs `pgbackrest verify`. That checks the files in the repository are intact. It doesn't restore anything, so it can't say whether the data is complete, how long a restore takes, or how recent the restored data is. This answers those three, for the cluster in [`../failure-drill`](../failure-drill/failure-drill.md) after a day of failure drills.

The second round (30 Nov) runs the three recovery events an operator of hosted Multigres on EKS will actually face: a replica's volume replaced, WAL archiving to S3 broken for a while, and the whole cluster lost and rebuilt from its S3 repository.

## Recovery drills (30 Nov): summary

| Event | Result | Severity |
|---|---|---|
| **Whole cluster lost, rebuilt from its S3 repository** ([R3](#r3-whole-cluster-lost-and-rebuilt-from-s3)) | The rebuilt cluster restored the base backup and then **stopped replaying WAL after a few seconds**: the poolers dropped their `restore_command` and multiorch appointed a leader. **2,243,779 of 2,401,881 rows (93%) written before the loss were missing.** The same repository restored all of them with `pgbackrest restore` minutes earlier. Healthy after 192 s, so nothing signalled the loss. **Reproduced** on a second rebuild: 153,956 of 282,972 rows (54%) missing, replay cut 4.4 s in. | **Critical: silent data loss on the documented recovery path** |
| **S3 archiving denied for 10 minutes** ([R2](#r2-wal-archiving-to-s3-broken-for-10-minutes)) | Archiving failed 45 times and 8 WAL segments queued on the primary. **The Shard reported `BackupHealthy=True` in every sample**, and no shipped alert covers WAL archiving. After the fix the backlog went up in about 1 s, and a full restore had **2,302,131 of 2,302,131 rows, no gap** | High: undetected loss of point-in-time recovery |
| **A standby's volume replaced** ([R1](#r1-a-standbys-volume-replaced)) | The operator recreated the claim and pod; the new pooler **restored itself from the S3 backup** and was streaming 61 s after the deletion, Shard Healthy at 88 s. **0 of 239,931 acknowledged writes lost, 0 failed** | Works as intended |

### What to do about it

| Priority | Action | Why |
|---|---|---|
| 1 | **Do not rely on recreating a cluster against its existing S3 repository as a disaster recovery procedure** until the rebuild replays the archive to its end before any leader is appointed. Until then, recover with `pgbackrest restore` to the end of the archive (as [`scripts/restore.sh`](scripts/restore.sh) does), then seed the new cluster from that copy | R3: 93% of rows missing, with every status green |
| 2 | **Alert on WAL archiving, not only on backup age.** The pooler's `postgres-exporter` already publishes `pg_stat_archiver_failed_count` and `pg_stat_archiver_last_archive_age`; the shipped `PrometheusRule` only has `MultigresBackupStale` (last base backup older than 24 h) | R2: 10 minutes of failed archiving, nothing reported it |
| 3 | Set `archive_timeout` (for example 60 s) so a quiet database's newest write reaches S3 within a bounded time | [below](#how-recent-is-the-restored-data-rpo-on-a-quiet-database): with 0, hours |
| 4 | Keep testing restores, not only `verify`: R1 and R2 show the copy-and-replay path works end to end | R1, R2 |

A starting point for priority 2, built from the metrics this cluster already exports. Untested as alerts: the expressions are derived from the R2 data, where the first would have been true from the first failure at 18:11 until the backlog cleared at 18:21.

```yaml
- alert: MultigresWALArchivingFailing
  expr: increase(pg_stat_archiver_failed_count[5m]) > 0
  for: 5m
  labels: {severity: critical}
  annotations:
    summary: "WAL archiving to the backup repository is failing on {{ $labels.pod }}; point-in-time recovery is falling behind"
- alert: MultigresWALArchiveStale
  # Meaningful only with archive_timeout set (e.g. 60 s), so that a quiet database still archives.
  expr: pg_stat_archiver_last_archive_age > 900
  for: 5m
  labels: {severity: warning}
```

## R1: a standby's volume replaced

**Event.** An EBS volume under a standby is failing or corrupt, and the runbook is to delete its claim and pod. [`scripts/volume-loss.sh`](scripts/volume-loss.sh) did that at 17:52:06 while the drill writer sent 400 writes a second.

![Recovery steps after the standby's claim and pod were deleted, and the writes during it](results/charts/volume-loss.png)

| Step | Seconds after the deletion | Source |
|---|---|---|
| new claim `Bound`, new gp3 volume | 15 | `timeline.txt`, `observe.txt` |
| `pgbackrest restore` of the base backup starts | 43 | pooler log `starting restore operation` |
| restore done (14.2 s copy), Postgres starting | 58 | `starting Postgres after restore` |
| streaming from the primary | 61 | `starting replication after setting primary_conninfo` |
| pod `Ready` | 81 | `timeline.txt` |
| Shard `Healthy` | 88 | `timeline.txt` |

The old volume was deleted with its claim (`reclaimPolicy: Delete`; AWS returns `InvalidVolume.NotFound` for it afterwards). Status was accurate throughout: `Progressing` from 17:52:15 to `Healthy` at 17:53:09. Writes did not notice: **239,931 acknowledged, 0 failed, 0 ambiguous, 0 lost**. This is the replacement path working as designed, and fast, because the new pooler restores from S3 instead of copying the primary.

## R2: WAL archiving to S3 broken for 10 minutes

**Event.** An IAM change, an expired credential or a bucket policy stops archiving. [`scripts/archive-outage.sh`](scripts/archive-outage.sh) added an explicit `Deny` on `s3:PutObject` for the backup bucket to the backup role (IRSA) at 18:10:30.9 and removed it at 18:20:34.7, under supafirehose (200 writes/s) and the drill writer.

![Failed archive attempts and queued WAL segments during the outage, with what the Shard reported](results/charts/archive-outage.png)

| Measure | Result |
|---|---|
| First failed push | 18:11:08.7, 38 s after the Deny (pgBackRest `archive-push-async.log`); `pg_stat_archiver.last_failed_time` 18:11:13 |
| Failed attempts | 45 (`pg_stat_archiver.failed_count`) |
| WAL queued on the primary | up to 8 segments (`.ready` files); `pg_wal` grew from 1,168 to 1,184 MB |
| Shard `BackupHealthy` | **`True` / `BackupRecent` in 72 of 72 samples**, message "Last full backup completed at 2026-11-30T16:01:22Z" |
| Operator events, alerts | none. The shipped rules have one backup alert, `MultigresBackupStale`, at 24 h since the last base backup |
| First push after the fix | 18:21:34.6, 60 s after the Deny was removed (IAM propagation and pgBackRest's retry); all 8 queued segments pushed within 1.2 s |
| Restore of the latest state afterwards | **PASS: 2,302,131 of 2,302,131 rows** across 8 drill runs, newest restored write equal to newest live write, 85 WAL segments over 6 timelines, 16.3 s copy and 29.4 s replay ([`archive-outage-2-restore/summary.txt`](results/archive-outage-2-restore/summary.txt)) |
| Writes | 599,291 acknowledged, 0 failed, 0 lost |

**Reading it.** Archiving recovers by itself and leaves no hole, which is the good news. The problem is visibility: during the outage, point-in-time recovery stopped advancing and the newest restorable write aged by the minute, while the cluster's own backup condition stayed green. On a longer outage the queued WAL also fills the primary's volume ([`../day2-operations`](../day2-operations/blog.md) shows what a full disk does). `BackupHealthy` describes the last base backup, not archiving, so it cannot catch this.

During the outage pgBackRest also re-pushed an old timeline-2 segment that already existed in the repository with the same checksum (`000000020000000000000006`), which counts as archived. That is why `last_archived_wal` briefly shows an older timeline in [`archiver.txt`](results/archive-outage-2/archiver.txt); it is harmless.

## R3: whole cluster lost and rebuilt from S3

**Event.** The cluster is lost with its volumes (a deleted namespace, a bad `kubectl delete`, a cluster rebuilt after an account or region problem), and the S3 repository survives. The operator's [backup documentation](https://github.com/multigres/multigres-operator/blob/8913fb8a676cfa6c9dbe131b96ed5f30ed5bdf68/docs/backup-restore.md#repository-isolation) describes recreating a cluster against an existing repository with explicit prefixes. [`scripts/dr-rebuild.sh`](scripts/dr-rebuild.sh) deleted the `MultigresCluster` under load (`pvcDeletionPolicy: Delete`) and applied the same manifest again, with the same bucket and `keyPrefix`. Before the loss it copied the repository to `evidence/<run>/` in the same bucket.

![The rebuilt poolers' bootstrap, and the rows that came back](results/charts/dr-rebuild-1.png)

**What happened, from the logs** ([`logs/early/`](results/dr-rebuild-1/logs/early)):

1. **18:42:25.8** the cluster is deleted; all its pods and claims are gone 26 s later. Deleting the cluster did not delete its backups: the repository still had all 111 objects of the evidence copy plus WAL archived since.
2. **18:42:55** the same manifest is applied. Each new pooler finds an empty data directory and logs `directory not initialized but backups available, restoring from backup`, then restores the only base backup, `20261130-160121F` (16:01), and starts Postgres in archive recovery to replay WAL from S3.
3. **Replay from S3 ends within seconds, two ways.** A pooler logs `MonitorPostgres: successfully restored from backup` as soon as Postgres has started in recovery, and az1 cleared its `restore_command` 0.4 s later (18:44:31.2), which stops fetching WAL from the archive. Then at **18:44:34.2** multiorch reads the restored consensus state, sees its leader "reachable but its postgres is in recovery (not a primary)", raises `LeaderUnhealthy` and appoints a new leader at once: the other poolers log `recruiting standby: pausing replication` and `clearing restore_command`, and az3 `stopped in-flight restore_command`. The recruited positions were LSN `0/9000000` and `0/C000000`; the archive ran to segment `000000060000000000000055`.
4. **18:44:34.9** az3 is promoted with `pg_promote()` at the point it had reached, **16:19:47**, and the cluster takes writes again. A later pooler is rewound onto the new history (`pg_rewind: servers diverged`), and the new primary archives a new timeline (8) into the same repository.
5. **18:45:38** `MultigresCluster` is `Healthy` (192 s after the loss); **18:45:47** first write through the gateway (202 s).

| Rows each drill run had written before the loss | |
|---|---|
| In the live cluster just before the loss (`live-before-loss.txt`) | 2,401,881 |
| In the rebuilt cluster, written up to the same moment (`rebuilt-rows-before-loss.txt`) | 158,102 |
| **Missing** | **2,243,779 (93.4%)**, every write after 16:19:47 ([`loss-by-run.txt`](results/dr-rebuild-1/loss-by-run.txt)) |
| The DR run's own writer | 102,851 acknowledged writes missing (`verify.json`) |

The data was in S3: R2's restore of the same repository, 10 minutes earlier, had every row up to 18:33, and the evidence copy holds the full archive. The loss comes from archive recovery being cut short: the pooler treats the restore as finished once Postgres is up and drops `restore_command` (in a normal replica rebuild, as in R1, it then streams the rest from the primary; after a full loss there is no primary that has it), and multiorch appoints a leader from poolers that have replayed only seconds of WAL. What a fix should guarantee, in our reading: after a rebuild from backup with no reachable primary, archive recovery runs to the end of the archive (or a requested target) before a pooler reports itself restored, no leader is appointed before a durability-sufficient set has done so, and the promoted pooler is the one that got furthest.

**Reproduced.** A second rebuild of the rebuilt cluster ([`dr-rebuild-2`](results/dr-rebuild-2)) followed the same sequence: the same base backup restored on all three poolers, az2 clearing its `restore_command` 3.8 s after its Postgres started, multiorch recruiting the poolers **4.4 s after the first began replaying**, az1 promoted at 19:00:10.9 with data up to **16:13:46**. Healthy after 135 s, first write after 145 s, **153,956 of 282,972 rows (54%) missing**, 102,381 of the writer's acknowledged writes lost. Where replay stops varies with how far each pooler got before the election; that it stops does not.

![The second rebuild](results/charts/dr-rebuild-2.png)

| | Rebuild 1 | Rebuild 2 |
|---|---|---|
| Base backup restored | `20261130-160121F` (16:01) | the same |
| WAL replay before the election | about 4 s | 4.4 s |
| Data up to | 16:19:47 | 16:13:46 |
| Rows written before the loss | 2,401,881 | 282,972 |
| Missing after the rebuild | **2,243,779 (93.4%)** | **153,956 (54.4%)** |
| MultigresCluster Healthy / first write | 192 s / 202 s | 135 s / 145 s |

**A different shape of cluster against the same repository (1 Dec, seen between drills, not planned).** A 6-pooler `AT_LEAST_2` cluster was deleted and a 3-pooler `MULTI_CELL_AT_LEAST_2` cluster created with the same name, bucket and prefix. Every new pooler restored the old cluster's backup, whose state names the old 6-member cohort and its leader. multiorch reported `ShardStuck`, then "leader p-08de2cdd not yet rewind-ready; deferring demote of stale primary", and **no primary was appointed in 12 minutes**: all three poolers standby, Shard `Degraded`, "No primary pod for shard". The opposite failure to R3 (no writes at all instead of writes on missing data), from the same cause: a new cluster silently adopts whatever is under its backup prefix. Evidence and logs: [`results/recreate-same-prefix-1`](results/recreate-same-prefix-1/NOTE.txt). Between drills here the prefix is emptied before every redeploy.

## Recovery drills: failure modes

| Failure | Expected | Observed | Drill |
|---|---|---|---|
| A standby's volume is lost | the operator recreates claim and pod; the pooler rebuilds from backup and rejoins; no acknowledged write lost | as expected, 61 s to streaming, 0 lost | R1 |
| Archiving to S3 fails | archiving retries and catches up; the failure is visible in the cluster's status or alerts | catches up with no gap; **not visible** in status or shipped alerts | R2 |
| The backup repository is partly unwritable for a while | no hole in the WAL chain; restore to the latest point still complete | complete: 2,302,131 of 2,302,131 | R2 |
| Cluster deleted with its volumes | backups survive | survive (repository intact, evidence copy matches) | R3 |
| Cluster rebuilt against its repository | data restored to the end of the archive before writes resume | **restored to 16:19:47 of a repository that reached 18:42; 93% of rows missing; status Healthy** | R3 |

## Recovery drills: validation (was each fault real?)

- **R1.** The old claim's UID, PV and EBS volume ID are recorded before the deletion (`run.txt`); afterwards the claim has a new UID and PV, and AWS reports the old volume `InvalidVolume.NotFound`. The new pooler's own log shows `starting restore operation` and `MonitorPostgres: successfully restored from backup`.
- **R2.** The Deny is read back from IAM after it is applied (`applied_policy=drill-deny-archive` in `run.txt`) and deleted on exit (`trap`). pgBackRest's own log records the failed pushes from 18:11:08 and the pushes after the fix ([`archive-push-async.log`](results/archive-outage-2/archive-push-async.log)), and `pg_stat_archiver` the 45 failures. An inline-policy check after the run found no policy left on the role.
- **R3.** The cluster UID before and after differs (`run.txt`), all pods and claims are gone before the rebuild (`after-loss.txt`), and the bootstrap is reconstructed from all three poolers' and multiorch's logs saved right after it. The evidence copy (111 objects) was taken before the loss.

## Recovery drills: verification (was the data there?)

- **Every acknowledged write** is recorded client-side by the drill writer and re-read afterwards with `ackcheck verify` (`verify.json` in each run). R1: 0 lost. R2: 0 lost. R3: 102,851 lost.
- **Restore completeness** (R2) uses the same comparison as the first round: per drill run, row count and a checksum of every key, restored copy against live, plus a check that nothing newer than the target is present ([`analysis/compare.py`](analysis/compare.py)). Verdict PASS.
- **Rebuild completeness** (R3) counts, per drill run, the rows written up to the moment of the loss in a snapshot taken through the gateway just before it (`live-before-loss.txt`), against the same query on the rebuilt cluster (`rebuilt-rows-before-loss.txt`).

## Recovery drills: limits

- R1 and R2 ran once each. R3 ran twice, with the same result.
- One base backup existed (taken at cluster creation, 16:01). With a recent base backup the WAL to replay is shorter, so the same cut-off would lose less; it does not change the mechanism.
- The rebuild used explicit `keyPrefix` and the same bucket, as the documentation describes for recreating a cluster. Clusters relying on the generated `clusters/<UID>` prefix get a new, empty repository on recreation instead, which is the documented isolation behaviour.
- R2 denies `s3:PutObject` only; reads kept working, so restores and new replicas were unaffected during the outage.
- The writer, the restore pod and every comparison ran inside the same EKS cluster; my laptop only issued commands. Scripts ran from Git Bash on Windows; one comparison step was re-run by hand because `python3` is not on PATH there (noted in that run's `timeline.txt`).

## Restore to the latest point and to a point in time (27 Nov)

| Measure | Restore to the latest point | Point-in-time restore to 02:40:00 UTC |
|---|---|---|
| **Acknowledged writes checked against the live cluster** (count and checksum, per drill run) | **3,033,361 of 3,033,361** present, across 25 runs | **2,671,802 of 2,671,802** present up to the target |
| Writes after the target in the restored copy | – | **0** |
| supafirehose users, Auth users, sessions and refresh tokens | all equal to live | all equal to live at the target |
| Base backup restored | one full backup, taken at cluster bootstrap 15 hours earlier (55 MB) | the same |
| WAL replayed | 115 segments (1.8 GB) across **19 failover timelines** | 103 segments across 17 timelines |
| Copy the backup from S3 | 14.9 s | 14.9 s |
| Replay WAL and promote | 41.9 s (WAL replay itself 34 s) | 41.6 s |
| **Total, until the copy accepts connections** | **under 1 minute** for a 543 MiB database | under 1 minute |

**Every acknowledged write came back**, including through 19 failovers' worth of timeline switches, and **point-in-time restore works to the second** on these backups. Multigres doesn't expose point-in-time restore yet. Its own design notes say restores always use `--type=standby`, the latest state. So this shows the data needed for it is already in the repository.

### How recent is the restored data? (RPO on a quiet database)

`archive_timeout` is `0` on the cluster, which is Postgres's default, and Multigres's generated configuration keeps it. With it at 0, a WAL segment is archived only when it fills (16 MB) or something forces a switch. In the deployed build the only forced switch is `pgbackrest check` at the first backup. So on a quiet database, a committed write can stay out of the repository for hours. `scripts/rpo-marker.sh` measures that:

| Step | Result |
|---|---|
| Marker row committed and **acknowledged through the gateway** | 03:58:24 UTC, in WAL segment `…75`, 4.0 MB into it |
| Last segment archived before it | `…74`, at 03:35:05 |
| WAL written while the database was quiet | about 400 bytes/s (352 KB in 14.6 min), from background activity alone |
| Segment `…75` archived during the 15-minute hold | **no** (polled every 30 s, [`archiver.txt`](results/rpo-marker-1/archiver.txt)) |
| Restore of the latest backup state at 04:13 | replay ended at the end of `…74`. **The marker row and even its table are missing** |
| Time for `…75` to fill at that rate | about **8.7 hours**, during which every write since 03:35 exists only on the cluster's own disks |

On a busy database segments fill in seconds, and the gap is small. The risk is the quiet one, such as overnight, a staging project, or a small tenant. There, losing the cluster and restoring from S3 would lose hours of acknowledged writes, and nothing reports it. `pg_stat_archiver` shows no failure, because nothing failed.

**A backup closes the gap, so scheduled backups bound it.** `scripts/backup-wal-switch.sh` committed another marker on the quiet cluster at 05:20:14 and confirmed that its segment was still unarchived 2 minutes later. It then ran `multigres cluster backup --type incremental`, which Multigres took from a replica. About 9 s into the backup, the primary switched WAL and archived the marker's segment. A restore afterwards had the marker ([`backup-wal-switch-1/`](results/backup-wal-switch-1/)). So backups on a schedule ([operator#811](https://github.com/multigres/multigres-operator/pull/811)) also cap how far a quiet database's backup can fall behind, at the schedule interval. Between backups, a "last successful backup" metric looks healthy while the newest restorable write can be hours older.

The fix is one setting, for example `archive_timeout = 60s`. That caps the gap at about a minute for the cost of mostly empty segments on idle databases, which compress to almost nothing with `compress-type=zst`, already set here. Archiving health is open work in [#654](https://github.com/multigres/multigres/issues/654).

## What it means for running Multigres

- **Backups restore and are complete,** but only one base backup exists, taken at bootstrap. Restore time grows with the WAL since then. Here a day of drills meant 1.8 GB of WAL and about 35 s of replay, which is fine. At production write rates, without scheduled base backups, it's hours. Scheduled backups are open work: [#525](https://github.com/multigres/multigres-operator/issues/525) and the scheduling proof of concept [#811](https://github.com/multigres/multigres-operator/pull/811). The design notes recommend them "to keep restore times predictable".
- **A quiet database can be hours behind its backup** (above). Set `archive_timeout`, and alert on the age of the newest restorable write, not only on archiver errors.
- **Test restores, not only `verify`.** A restore of the latest backup, plus a count and checksum against live, is about a minute of compute here, and it's the only check that proves the data is there.

## How it works

`scripts/restore.sh <name> [target time]`:

1. **Before.** On the live primary, record `pg_stat_archiver` (last archived WAL and when) and `pgbackrest info`.
2. **Restore pod.** It uses the same `pgctld` image the cluster runs (Postgres 17 + pgBackRest 2.60.1) and the `multigres-backup` ServiceAccount, whose IRSA role can read the bucket. Its gp3 volume is created and deleted with the pod. The repository settings are copied from the live pooler's own `pgbackrest.conf`.
3. **Copy.** `pgbackrest restore --archive-mode=off`, with `--type=time --target=…` for point-in-time.
4. **Replay.** Start Postgres with archiving off, no replication, no synchronous standbys and a socket only, so the copy can never write WAL into the live repository or join the cluster. Wait until it has promoted.
5. **Compare.** The same queries ([`sql/snapshot.sql`](sql/snapshot.sql)) run on the restored copy and, through the gateway, on the live cluster:
   - for every drill run in the `ackcheck` table, the row count and a checksum of every key written up to the target minus 1 s
   - any rows after the target plus 1 s
   - supafirehose's `users`, and Auth's users, sessions and refresh tokens
6. **Verdict.** `analysis/compare.py` reports PASS only if every run matches and nothing after the target is present. Then the pod and its volume are deleted.

The 1 s margins exist because a row's `at` is the transaction's start, a few ms before its commit, and point-in-time recovery stops at a commit.

**Validation.**
- Each restore's `postgres.log` shows the backup set, every WAL segment fetched, each timeline switch, `recovery stopping before commit … 02:40:00.000084` for the point-in-time run, and the promotion.
- `live.txt` and `restored.txt` hold the raw query output behind every number.
- The comparison first reported FAIL for the point-in-time run, because it counted two drill runs that started after the target as missing. It now treats a run with no rows up to the target as empty on both sides.

## Reproduce

With the cluster from `../failure-drill` and the `loadgen` pod from `../production-scenario/scripts/setup.sh`:

```sh
restore-check/scripts/restore.sh latest-1
restore-check/scripts/restore.sh pitr-1 "2026-11-27 02:40:00+00"    # any time inside your WAL range
restore-check/scripts/rpo-marker.sh 1                               # 15 min hold, then a restore
restore-check/scripts/backup-wal-switch.sh 1                        # marker, wait, one backup, restore

# recovery drills (30 Nov)
restore-check/scripts/volume-loss.sh 1          # R1: a standby's claim and pod deleted under load (ZONE= to pick one)
restore-check/scripts/archive-outage.sh 1       # R2: s3:PutObject denied for OUTAGE (600 s), then a full restore
restore-check/scripts/dr-rebuild.sh 1           # R3: the MultigresCluster deleted with its volumes and re-applied
python restore-check/analysis/plot.py           # charts in results/charts/ (needs matplotlib)
```

`dr-rebuild.sh` destroys the cluster's data: run it last, on a throwaway cluster. It copies the repository to `evidence/<run>/` in the backup bucket first; delete that prefix when you are done. `archive-outage.sh` adds an inline policy named `drill-deny-archive` to the backup role and removes it on exit; check with `aws iam list-role-policies --role-name <backup role>` if a run is interrupted.

`rpo-marker.sh` also writes `results/rpo-marker-<n>/` (`marker.txt`, `archiver.txt`, `marker-in-restore.txt`) and its restore as `results/rpo-marker-<n>-restore/`.

Each restore writes `results/<name>/`: `timeline.txt`, `pgbackrest-info.txt`, `live-archiver.txt`, `pgbackrest-restore.log`, `postgres.log`, `live.txt`, `restored.txt` and `summary.txt`.
