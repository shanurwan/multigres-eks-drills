# Why the rebuilt `az2` pooler never rejoined

Worked out on 2 Dec 2026 from the logs in this folder and the source of the versions that ran: Multigres [`b73d9f40`](https://github.com/multigres/multigres/tree/b73d9f405d99d5d7830469d8a075523e9291f059) and Postgres 17 ([`REL_17_STABLE`](https://github.com/postgres/postgres/blob/d0514791e33de011ea81f3ca98c4fa195079a8c9/src/bin/pg_rewind/pg_rewind.c)). The cluster was gone by then, so nothing here was re-run. Two links in the chain are inferred rather than seen; they are marked.

## Summary

The pooler was rebuilt from a backup taken before the disk filled, so it needed about 7.8 GiB of WAL to catch up. Multigres deliberately keeps a cohort member off the WAL archive, so the only source was the new primary, which no longer held that WAL. Multigres read "not streaming" as divergence and ran `pg_rewind`. `pg_rewind` found nothing to undo, and the pooler restarted at the same position. This repeated 308 times in the 85 minutes logged, while the Shard reported `Healthy`.

## The chain

| # | What | Evidence |
|---|---|---|
| 1 | 16:59:41 `az3` (`p-08de2cdd`) is promoted at `2/2835C30`. The old primary `az2` had reached `2/150000A0`. | `multiorch-az*-to-1828.log`: "recruited pooler" lines with `lsn` |
| 2 | 17:03:18 the quarantined `az2` is restored from backup `20261201-162033F`, the only one. It was taken at 16:20:33, before the fill started at 16:28:57. | `multipooler-az2.log`: "restoring from backup"; `timeline.txt` |
| 3 | 17:03:37 Multigres clears `restore_command`. A cohort member "must never resume WAL playback from the archive: only streaming from the current leader is trusted". | log: "clearing restore_command"; [`pg_replication.go:671`](https://github.com/multigres/multigres/blob/b73d9f405d99d5d7830469d8a075523e9291f059/go/services/multipooler/internal/manager/pg_replication.go#L655-L671) |
| 4 | Replay stops at `0/EFFFE30`, the end of the WAL the pooler has. It needs `0/F000000` onward, about 7.8 GiB before the new primary's switch point. It sits in `RecoveryRetrieveRetryInterval` with no WAL receiver. | `replay_lsn` is `0/EFFFE30` in all 308 cycles (`multipooler-az2.log`, `multipooler-az2-to-1828.log`); "WAL receiver has disconnected", `last_receiver_count` 0 |
| 5 | **Inferred:** the new primary no longer had that WAL, so streaming could not start. Its 10 GiB volume was within 500 MiB of full with table data, and could not also hold 7.8 GiB of WAL. Postgres's own log, which would show the walreceiver's error, was not saved. | `observer.txt` (free space); `STATE-AT-1722.txt` |
| 6 | About 15 s after each restart, still not streaming, the pooler's monitor marks the standby "suspected divergence" and runs `pg_rewind` against the primary. | log: "standby stuck not streaming from recorded leader past threshold"; [`postgres_monitor.go:1533`](https://github.com/multigres/multigres/blob/b73d9f405d99d5d7830469d8a075523e9291f059/go/services/multipooler/internal/manager/postgres_monitor.go#L1531-L1533) |
| 7 | The dry run's output contains "servers diverged at", so Multigres runs the real rewind. `pg_rewind` prints that line whenever the two timelines differ, also when the target is simply behind (a direct ancestor). It then decides "no rewind required". Multigres checks only for the first line. | [`rpc_manager.go:1279`](https://github.com/multigres/multigres/blob/b73d9f405d99d5d7830469d8a075523e9291f059/go/services/multipooler/internal/manager/rpc_manager.go#L1279); [`pg_rewind.c:396`, `:451`](https://github.com/postgres/postgres/blob/d0514791e33de011ea81f3ca98c4fa195079a8c9/src/bin/pg_rewind/pg_rewind.c#L396-L451) |
| 8 | **Inferred:** the rewind was a no-op. It took 41 ms, and the next cycle starts from the same `0/EFFFE30`. Multigres does not log `pg_rewind`'s output on success. | log: "pg_rewind completed", `duration` about 41 ms |
| 9 | The pooler restarts as a standby, reports `SERVING`, and the cycle starts again about every 22 s: 80 cycles from 17:03:40 to 17:17:51, and 228 from 17:20 to 18:28:42. multiorch logs "replication did not start after configuration" and retries. The Shard stays `Healthy` / `Ready`. | both `multipooler-az2` logs; `multiorch-az*-to-1828.log`; `shard-at-1722.yaml`, `shard-at-1828.yaml` |

## What it means

1. **A pooler rebuilt from backup can only rejoin if the primary still holds every WAL segment since that backup.** The archive has them, but the cohort rule keeps the pooler off it. Here the backup was 43 minutes old, and a fast write load had cycled the primary's WAL in that time. That is the situation a full disk creates.
2. **"Not streaming" is not the same as "diverged".** A standby that is behind needs WAL, from the archive or a fresh copy of the primary; a rewind cannot give it that. Reading "servers diverged at" as "rewind needed" turns this into a loop that looks like recovery work in the logs.
3. **No status shows it.** The shard ran on two copies for the 85 minutes watched. The check that shows it is the one recommended in the [README](../../README.md#what-it-means): count streaming standbys on the primary.

Options a fix could take, for the maintainers to weigh:
- let a pooler restored from backup replay the archive up to the leader's timeline switch before it joins the cohort;
- or copy it from the leader (`pg_basebackup`) when the leader no longer holds the WAL it needs;
- and treat "no rewind required" as "behind, needs WAL", with a status that says so.

## Confirming the two inferred links

A Postgres 17 primary and a standby restored from an older backup, with `restore_command` cleared and the primary's WAL recycled past the backup, would show both:
- the walreceiver error in the standby's log;
- `pg_rewind` printing "servers diverged at" followed by "no rewind required".

This was not run.
