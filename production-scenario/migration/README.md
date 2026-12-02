# Live migration into Multigres

Moving a running application's tables from a plain Postgres into Multigres with Multigres's own migrator (`CREATE MIGRATION … PHASE IMPORT`, then `PHASE EXPORT` to cut over), while the application keeps writing. Every write the application sent is recorded, and afterwards every acknowledged write is looked for on **both** sides: the source and Multigres. Ten runs on 2 Dec 2026: the cutover as documented, a rollback, the target's primary killed during the copy and during the cutover, the cutover without `quiesce_roles`, and the documented repair for a broken reverse link.

The question is the one a team asks before moving a real database: if we migrate under load, do we lose anything, how long are we down, and can we go back?

## Summary

| | Result |
|---|---|
| Cutover as documented (300k rows, 200 writes/s) | **0 of 51,184 acknowledged writes lost on either side.** `PHASE EXPORT` returned in **0.85 s**; the application's longest pause, including this harness's flip, was **4.4 s** ([b3](results/b3-baseline-300k)) |
| Rollback 90 s after the cutover | **0 of 61,760 lost on either side**, writes made on Multigres came back to the source; `PHASE IMPORT` returned in 0.18 s, longest pause 10.1 s ([b5](results/b5-rollback)) |
| Target primary killed during the initial copy | the copy resumed on the new primary; **0 of 58,592 lost** ([b8](results/b8-kill-copy)) |
| Every other application on the target database | **no successful write from `CREATE MIGRATION` until the cutover: 77–123 s here**, and as long as the copy takes on a real database (M2) |
| Target primary killed as the cutover is sent | the cutover completed, Multigres had every write, but **the reverse link to the source was gone**: the source silently missed all 25,832 writes made after it, so there was no way back (M5) |
| The documented repair for that (`reseed-reverse-link`) | **did not finish**: its full copy collides with the rows already on the source, and retries ([b9](results/b9-kill-switch-reseed), M6) |
| Cutover without `quiesce_roles` | **1,760 acknowledged writes on the source never reached Multigres**, and the reverse link died on a duplicate key, with no event (M7) |
| The operator as released | **cannot cut over at all**; the only way to finish, `DROP MIGRATION`, **lost 4,917 acknowledged writes** when it met a failover, and left the sequences behind (M1, M3) |
| `wait_timeout` above 30 s | **cut to 30 s by the gateway's statement timeout**; the cutover is cancelled half-way and the migration ends `FAILED` (M4) |

## Findings

### M1. The operator cannot configure the cutover

`PHASE EXPORT` (or `multigres set-migration-direction export`) fails at once with:

```
EXPORT requires --migration-target-advertise-host set to a gateway address reachable from the source
```

The cutover needs three flags the operator has no field for: `--migration-target-advertise-host` and `-port` on every multipooler (where the source's reverse subscription connects back) and `--enable-slot-based-replication` on the multipoolers and the gateways. Multigres's own migration demo (`demo/k8s/k8s-multipooler-statefulset.yaml`) sets them by hand. A migration started on an operator-managed cluster reaches `IMPORTING` and stays there: the copy works, the cutover cannot happen, and the target database stays closed to everyone else (M2) until the migration is dropped ([a1](results/a1-operator/timeline.txt), [`cutover-cli.txt`](results/a1-operator/cutover-cli.txt)).

**Workaround used for every other run:** [`scripts/enable-cutover.sh`](scripts/enable-cutover.sh) scales the operator to 0, adds the gateway flag, and recreates each pool pod from its own spec with the three flags added (standbys first, primary last). With the operator off, nothing replaces a deleted pool pod; the drills put one back from the saved spec.

**Suggested fix:** an operator field for the migration target address (the gateway Service by default) and for slot-based replication.

### M2. While a migration exists, the whole target database is closed

From `CREATE MIGRATION` until `PHASE EXPORT`, the target shard refuses new connections (`57P03` "the database system is temporarily unavailable") and fails statements on existing ones (`MTF01` "planned failover in progress"). This is not limited to the migrated tables: the **bystander**, a second application already on Multigres writing to its own table in the same database, had no successful write for the whole import:

| Run | Bystander's longest gap with no successful write | From, to |
|---|---|---|
| b3 baseline | 83.8 s | 0.3 s after `CREATE MIGRATION`, to the cutover |
| b4, b5, b8 | 77.5–87.4 s | 3 s after `CREATE MIGRATION`, to the cutover |
| b6, b7, b9 | 119.2–122.6 s | 3–5 s after `CREATE MIGRATION`, to the cutover |
| a1, b1 (3M rows; no cutover) | 176.7 s and 182.0 s, until the run was stopped | the first failover during the copy |

Here the copy of 300k rows took 6–15 s and the drills waited 60 s in `IMPORTING` before cutting over, so the gap is copy plus catch-up plus whatever the operator waits. On a real database the copy is hours. Every other application on that Multigres database is down for all of it, and only the session that created the migration, or the `multigres` CLI in the multiadmin pod, can still talk to it.

**Decision for the maintainers:** whether the serving gate should cover only the migrated tables (or only start at the cutover), or whether the documented guidance is "one migration per empty database". Either is workable; today it is not stated.

### M3. `DROP MIGRATION` during a failover lost 4,917 acknowledged writes

With no cutover possible (M1), the only way to finish is one way: stop writing to the source and `DROP MIGRATION`, which drains to lag 0, advances the target's sequences and tears down. In [a1](results/a1-operator) the application moved to the gateway at 19:41:48.9 and the drop was sent at 19:41:51.9. The primary's heartbeat writes had been timing out since 19:41:34; the drop wrote its `COMPLETING` state, and the commit's wait for the synchronous standby met the failover multiorch then started (demote at 19:41:55, connections terminated at 19:42:00): the client got `commit update migration: failed to commit transaction: failed to read message: EOF`. The row had committed locally; after the same pooler was re-promoted (19:42:02), the migrator's crash recovery for that state (`case PhaseCompleting` in `coordinator.go`, line 2214 at `95b4e62`) **tore down without draining**: the journal's `DROP` entry has no drained-to LSN ([`migration-journal.txt`](results/a1-operator/migration-journal.txt)).

- **3,693 of 20,656 acknowledged orders and 1,224 of 6,880 acknowledged transfers are missing on Multigres**, exactly the source's acknowledgements from 19:41:24.3 to 19:41:48.9, its last 24.5 s. The source has all of them ([`verify-target.txt`](results/a1-operator/verify-target.txt)). Balances on Multigres still add up, because each transfer is one transaction.
- **The sequences were never advanced**, because `drainAndAdvance` never ran: the application's inserts on Multigres failed with `23505` on `orders_pkey` 11,791 times and `transfers_pkey` 3,929 times.

**Suggested fix:** crash recovery for `PhaseCompleting` drains (and advances sequences) before teardown, as the online path does, or refuses and waits for an operator.

### M4. The gateway's 30 s statement timeout overrides `wait_timeout`, and cancels the cutover half-way

`ALTER MIGRATION … PHASE EXPORT WHEN (lag_bytes < '1 MiB') WITH (wait_timeout = '120s')` failed after exactly **30.002 s** twice, with `rpc error: code = DeadlineExceeded` ([b1](results/b1-baseline/timeline.txt), [b2](results/b2-cutover/timeline.txt)). The gateway runs migration DDL under its default statement timeout (`--statement-timeout`, 30 s, `go/services/multigateway/init.go` line 253), and cancelling the call cancels the cutover inside the multipooler:

- In [b2](results/b2-cutover) the migrator had captured and confirmed its barrier and was advancing the slot when the context ended. The migration went to **`FAILED`** (`last_error: advance slot "mt_sub_…" to 0/EC05DBD8: context canceled`), Multigres's forward subscription had already been dropped, the application on the source was fenced for the full 30 s, and **the failed cutover was not journaled**: the journal insert itself failed on the expired context. The only way on is to drop it and start again with a new full copy.
- With 200 writes/s, `lag_bytes` read 5–6 MB throughout `IMPORTING`, so the docs' `1 MiB` example gate had not passed when the 30 s ran out. The later runs used `64 MiB`.

**Suggested fix:** run migration DDL without the session's statement timeout (`wait_timeout` already bounds it), or derive the RPC deadline from `wait_timeout`. Until then: `SET statement_timeout = 0` in the session before `PHASE EXPORT`.

### M5. A target failover in the first minute after the cutover breaks the way back

After `PHASE EXPORT`, writes made on Multigres flow back to the source through a logical slot on the target's primary, so the source stays a complete copy and `PHASE IMPORT` can roll back. That slot is created `failover = true`, and Postgres's slot sync carries it to the standbys, but only once it is "sync-ready". In [b3](results/b3-baseline-300k) that took **58 s** after the cutover (8 `could not synchronize replication slot` attempts first). A failover inside that window promotes a standby without the slot:

- [b4](results/b4-kill-switch): primary killed 19 s after the cutover. [b7](results/b7-kill-switch): killed as the cutover was sent; the cutover still completed (0.79 s) and multiorch promoted a standby 2 s later.
- In both, **Multigres had every acknowledged write** (0 missing), and **the source missed every write made on Multigres afterwards** (26,088 and 25,832). The source's apply worker logs `replication slot "mt_sub_…" does not exist` every 5 s.
- The migrator noticed: the journal has `REVERSE_LINK_DEGRADED` "reverse export subscription exists but its slot is missing or unusable" 7–13 s after the failover, and `get-migration` shows it as `reverse_link_error`. The migration itself stays `EXPORTING`, the application sees nothing, and **a rollback in that state would return the application to a source without its latest writes.**

**What to do:** alert on `reverse_link_error` from the moment of cutover, and treat the minute after a cutover as a time with no planned failovers. **Question for the maintainers:** whether the cutover should wait for the reverse slot to be sync-ready before returning, so a rollback is always possible once `PHASE EXPORT` succeeds.

### M6. The documented repair, `reseed-reverse-link`, cannot finish against a source that has its data

For M5's state the CLI has `multigres reseed-reverse-link`: "Repair a degraded EXPORT reverse link with a full-copy reseed". In [b9](results/b9-kill-switch-reseed) it was run 60 s after a failover had broken the link. It returned in 3 s, recreated the slot and the source's subscription with `copy_data = true` (`coordinator.go` line 1869), and the source's table sync then failed on the first row:

```
ERROR:  duplicate key value violates unique constraint "orders_pkey"
DETAIL:  Key (id)=(1) already exists.
CONTEXT:  COPY orders, line 1
```

It kept retrying until the run ended 3 minutes later: all three tables stayed in state `d` (copying), `reverse_link_error` read `reseed in progress`, and at the end the source was missing all **51,357** writes made on Multigres. Nothing empties the source tables first, and the source is never empty here: it is the database being migrated away from. Not tried: truncating the source tables before the reseed, which the copy appears to need, but which also throws away the copy a rollback would fall back to; that needs the maintainers' intent.

### M7. Without `quiesce_roles`, the source reopens after the cutover and diverges silently

`quiesce_roles` is optional. Without it ([b6](results/b6-noquiesce)), the source is fenced with `default_transaction_read_only = on` only for the cutover itself, 21:01:34.152 to 21:01:34.831, and then **the fence is lifted**. The code says why: "the operator is responsible for stopping in-flight application writes during a cutover" (`source.go`, `SetReadOnly`). The application here flipped to the gateway about 9 s after the cutover returned, like a config rollout that is not instant:

- **1,760 writes the source acknowledged after the cutover are not on Multigres.**
- The target's sequences had been advanced to the source's value at the barrier; the source kept issuing ids after it, so the first write made on Multigres that flowed back collided (`Key (id)=(409225) already exists`) and **the reverse link stopped for good**: 57 retries in the log, every write made on Multigres missing on the source, and no `REVERSE_LINK_DEGRADED` event, because the slot itself was fine.

**What to do:** always set `quiesce_roles` to the application's roles; with it, the source refused the application (`53300`, connection limit 0, and `CONNECT` revoked) until the flip, and nothing was lost in any run. **Suggestion:** make it the default, or warn at `CREATE MIGRATION` without it, and detect a stalled reverse apply as well as a missing slot.

### Also seen: failovers during a large copy on these nodes

With 3M rows (about 900 MB) on `m7i-flex.large`, both runs ([a1](results/a1-operator), [b1](results/b1-baseline)) had a failover 24–25 s into the initial copy, `LeaderQuorumWritesStalled` ("quorum commits have not advanced in over 20s"), and in b1 a second one during the cutover attempt. The old primary's `pg_rewind` then failed with `could not fetch file list: server closed the connection unexpectedly`, while its source was itself being demoted, and the shard ran with one standby. The 300k-row runs had none. The cause of the stall was not established; the copy's WAL on small nodes is the likely load. Size the target for the copy, not for the application.

## Runs

From [`analysis/summary.py`](analysis/summary.py), which reads every run folder ([`results/summary.csv`](results/summary.csv)). "Missing" counts acknowledged writes, orders and transfers, not found on that side afterwards.

| Run | What | Cutover | Acked | Missing on source | Missing on Multigres | App's longest pause | Bystander's longest gap |
|---|---|---|---|---|---|---|---|
| [a1-operator](results/a1-operator) | operator as released, 3M rows; one-way via `DROP` | refused (M1) | 27,536 | 0 | **4,917** (M3) | n/a | 176.7 s |
| [b1-baseline](results/b1-baseline) | flags added, 3M rows | error at 30.002 s (M4) | 51,736 | 0 | 0 | 0.06 s | 182.0 s |
| [b2-cutover](results/b2-cutover) | second attempt on b1's migration | error at 30.002 s, `FAILED` | 15,480 | 0 | 2,064 after the failure | 30.0 s (fenced) | no success |
| [b3-baseline-300k](results/b3-baseline-300k) | as documented, 300k rows | ok, 0.845 s | 51,184 | 0 | 0 | 4.37 s | 83.8 s |
| [b4-kill-switch](results/b4-kill-switch) | primary killed 19 s after the cutover | ok, 0.914 s | 26,088 | **26,088** (M5) | 0 | 0.07 s | 79.8 s |
| [b5-rollback](results/b5-rollback) | rollback 90 s after the cutover | ok, 0.826 s; back 0.184 s | 61,760 | 0 | 0 | 10.05 s | 77.5 s |
| [b6-noquiesce](results/b6-noquiesce) | no `quiesce_roles`, flip 9 s late | ok, 0.828 s | 60,208 | **25,776** (M7) | **1,760** (M7) | 0.77 s | 120.2 s |
| [b7-kill-switch](results/b7-kill-switch) | primary killed as the cutover is sent | ok, 0.786 s | 58,400 | **25,832** (M5) | 0 | 6.06 s | 119.2 s |
| [b8-kill-copy](results/b8-kill-copy) | primary killed 3 s into the copy | ok, 0.385 s | 58,592 | 0 | 0 | 4.08 s | 87.4 s |
| [b9-kill-switch-reseed](results/b9-kill-switch-reseed) | as b7, then `reseed-reverse-link` | ok, 0.819 s | 84,709 | **51,357** (M6) | 0 | 6.0 s | 122.6 s |

Every run's balance check held: the 1,000 accounts summed to 1,000,000 on both sides with no account off its ledger. No write the checker counted as failed was found on either side, apart from a1's harness artifact below. The application's pause includes this harness's own flip to the gateway (it polls the control session's log over `kubectl exec`, about 2 s); the migrator's part is the `PHASE EXPORT` time.

## Method

- **Source:** Postgres 17.7 (`wal_level = logical`), one pod in `apse2-az1` on 20 GiB gp3 ([`manifests/source.yaml`](manifests/source.yaml)), seeded with 1,000 accounts and 300,000 orders (3,000,000 in a1, b1 and b2).
- **Target:** the lab's 3-zone `MultigresCluster`, one pooler per zone, `MULTI_CELL_AT_LEAST_2`, data plane pinned to `95b4e62` ([`manifests/cluster.yaml`](manifests/cluster.yaml)).
- **Application:** [`tools/migcheck`](tools/migcheck) (Go, pgx), 8 workers at 25 operations/s each from a pod in `apse2-az2`. Every 4th operation is a transfer: one transaction that moves money between two accounts and writes a ledger row; the others insert an order with `RETURNING id`. Before each operation a worker reads a file naming its endpoint (source or gateway), so the flip is one write. Each operation is recorded as ok, failed, or ambiguous (connection lost mid-commit, class `08` and `57`).
- **Bystander:** 2 workers at 10/s, writing to their own table on Multigres the whole time.
- **Driving the migration:** one gateway session held open by `migcheck ctl`, following a script file. While a migration exists the gateway refuses new sessions (M2), so every statement goes through this one.
- **One run** ([`scripts/drill.sh`](scripts/drill.sh)): start both writers, `CREATE CONNECTION`, `CREATE MIGRATION … FOR TABLE accounts, orders, transfers WITH (quiesce_roles = 'app')`, `PHASE IMPORT`, wait for `IMPORTING`, 60 s, `PHASE EXPORT WHEN (lag_bytes < '64 MiB') WITH (wait_timeout = '120s')`, flip the application on success, 90 s, stop, and verify both sides ([`scripts/collect.sh`](scripts/collect.sh)). Between runs [`scripts/reset.sh`](scripts/reset.sh) drops the migration and the target's tables and restores the source.
- **Verification** (`migcheck verify`): every acknowledged write must exist on that side with the id it was acknowledged with; ambiguous and failed writes are counted and looked up; balances are summed and every account is checked against its ledger. Each run folder has `verify-source.txt`, `verify-target.txt`, every write's record (`records/`), the logs of every pool pod, multiorch and gateway since the run started (`logs/`), and the poolers before and after.

## Harness mistakes, and how they were handled

- **a1's first attempt was aborted and its rerun reused the run id,** so 18,088 of the source's failures in a1 are `23505` on the checker's own `(run, worker, seq)` key, and the verifier finds the aborted attempt's rows under the same keys ("failed but present"). They were never acknowledged and change none of the results above.
- **b4 was meant to kill the primary during the cutover.** The drill found the primary after sending `PHASE EXPORT`, which takes about 15 s, so the kill came 19 s after a cutover that had taken 0.9 s. It is reported as what it was; b7 repeats it with the primary found beforehand (kill 2 ms after the send).
- **After b3, the source's sequences were behind** the rows that had come back from Multigres with Multigres's ids, so the source's inserts in b4 failed on `orders_pkey` until `nextval` passed them (every source write in b4; 896 in the first 4 s of b5). `reset.sh` now moves the source's sequences past every row. A completed migration (`DROP` after `EXPORT`) leaves the source in that state; it does not matter once the source is retired.
- **A wrong S3 prefix** in the first cluster manifest (outside what the backup IAM policy allows) left the cluster uninitialized, `0/3` pods ready and no error from multiorch. The manifest keeps the lab's prefix.

## Limits

- One source, one shard, three tables, 200 writes/s from one client, 300k or 3M rows. A real migration copies far more and runs far longer in `IMPORTING`, which only lengthens M2's window.
- One run per variant. M3 needs a failover to land during the drop's commit; it happened once here, not by design.
- The cutover flags were added by hand with the operator off (M1), so the runs from b1 on are not the operator's configuration.
- `m7i-flex.large` nodes (2 vCPU, 8 GiB), one per zone; the 3M-row copies stressed them.
- Multigres is alpha and the migrator is new; these results hold for `95b4e62` (2 Dec 2026, after the migrator fixes `3c4b854e` and `ebb19438`).

## Reproduce

On the lab cluster from [`terraform/`](../../terraform/) with the demo cluster deleted:

```sh
production-scenario/migration/scripts/setup.sh                # operator, target, source, app pod; SEED_ORDERS (3000000)
production-scenario/migration/scripts/drill.sh a1 baseline    # as released: stops at M1
production-scenario/migration/scripts/enable-cutover.sh       # operator off, cutover flags on (M1)
production-scenario/migration/scripts/drill.sh b3 baseline    # GATE (64 MiB); variants in the script's header
production-scenario/migration/scripts/reset.sh b3             # before the next run
python3 production-scenario/migration/analysis/summary.py     # the Runs table
```

`migcheck` is built with `go build` in [`tools/migcheck`](tools/migcheck) (Go 1.24). With the operator off, put back a pool pod a drill deleted with `kubectl -n multigres-demo create -f results/_pool-pod-specs/<pod>.json`. Versions: the operator's install manifest is [`results/_versions/operator-install.yaml`](results/_versions/operator-install.yaml); the data plane images are pinned by digest in the cluster manifest.
