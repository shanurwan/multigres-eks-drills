# Multigres on GKE: what it takes to run off AWS, and how it fails

The failure drills from [`../failure-drill`](../failure-drill) and [`../day2-operations`](../day2-operations), repeated on a three-zone GKE cluster. The question: can the Multigres operator run a zone-spread cluster on Google Cloud as it is today, and does the data plane behave the same under the same faults?

Everything here comes from the run folders under [`results/`](results). Each claim names the file it comes from.

## Summary

Multigres can run zone-spread on GKE, but not as shipped, and it fails over the way it does on EKS, including its slowest case.

- **Getting it up took two workarounds.** Cells placed by zone select on an AWS-only node label, so nothing schedules (F1), and backups to GCS through its S3 API stop the cluster bootstrapping, because GCS answers the delete of a missing key with 404 (F2). With a node label and a placeholder object it comes up, but every later base backup still fails. Off AWS, backup credentials can only be a static key (F4). One more finding was reported privately (F3).
- **No acknowledged write was lost** in any of the 19 verified runs: pod kill, hard reset, VM delete, zone loss, node pool replacement, switchover, firewall cut and disk fill.
- **Failover time depends on how the primary dies, not on the cloud.** A clean shutdown (VM delete, zone loss through the instance group, node pool replacement) stops writes for 2 to 4 s. A crash, with no signal to the pooler, takes about 20 s (F5).
- **The tail is longer than 20 s.** In one of three hard resets two orchestrators started the first election together, split the vote, and writes stopped for 120 s (F6). The first election attempt has no jitter.
- **A default install is open inside the cluster.** No NetworkPolicies (the optional `spec.networkPolicy` covers the admin components only); every component port answered from an unrelated namespace (F7).
- **Some EKS drills do not port directly.** GCP firewall rules leave open connections alone, so the "partition" here only refused new connections, and Multigres did not notice it. A GCE VM delete is a clean shutdown, not a crash.

## Environment

| | |
|---|---|
| Kubernetes | GKE `v1.35.8-gke.1796000`, zonal control plane in `asia-southeast1-a`, release channel STABLE with a `NO_MINOR_OR_NODE_UPGRADES` exclusion for the whole study (versions did not move between runs) |
| Nodes | one `e2-standard-2` (2 vCPU, 8 GiB) per zone in `asia-southeast1-a`, `-b`, `-c`, one node pool per zone; the same shape as the EKS runs |
| Network | VPC-native, Dataplane V2 (GKE's Cilium datapath), so NetworkPolicies are enforced |
| Storage | `pd-balanced` through the PD CSI driver, `WaitForFirstConsumer`, expansion allowed; 10 Gi per pooler |
| Operator | `ghcr.io/multigres/multigres-operator` `current` = `f61f1370…@sha256:2455a22b…` ([`results/_versions/`](results/_versions)) |
| Data plane | Multigres `d272fa9` (image set from the operator defaults) |
| Cluster | `MultigresCluster` with three cells, one per zone by `zoneId`, `MULTI_CELL_AT_LEAST_2`, one pooler per cell, backups to GCS through its S3 API ([`manifests/cluster.yaml`](manifests/cluster.yaml)) |
| Infrastructure | Terraform in [`terraform/`](terraform); a budget with a Cloud Function that unlinks billing at 100 % |

## Method

The workload, measures and run structure are those of the EKS study ([`../failure-drill/methodology.md`](../failure-drill/methodology.md)); the drill script is the same file, [`../failure-drill/scripts/drill.sh`](../failure-drill/scripts/drill.sh).

- **Writer.** `ackcheck`: 8 connections through the gateway Service, 50 inserts a second each, 2 s client timeout, every attempt logged with a microsecond timestamp. After the run, `ackcheck verify` reconnects and checks every acknowledged write is present.
- **Placement.** The writer runs in a zone the drill does not break. Before each drill the runner moves it out of the primary's zone if needed.
- **One run.** Record the primary (asked of each Postgres with `pg_is_in_recovery()`), start the writer for 6 minutes, apply the fault at 60 s, wait for the writer and for the Shard to be `Healthy`, verify, collect every component's logs.
- **Outage** is the longest gap between consecutive acknowledged writes, from the raw events ([`../failure-drill/analysis/collect.py`](../failure-drill/analysis/collect.py)).

Only the cloud faults differ. They live in [`scripts/gcp-faults.sh`](scripts/gcp-faults.sh), which `drill.sh` sources when `CLOUD=gcp`:

| Drill | AWS (EKS runs) | GCP (this study) |
|---|---|---|
| `pod-kill` | `kubectl delete pod --grace-period=0 --force` on the primary | same |
| `node-reset` | not run | `gcloud compute instances reset` on the primary's VM: no OS shutdown, so no container gets SIGTERM (a power loss or kernel panic) |
| `node-terminate` | EC2 terminate | delete the VM; the node pool's instance group recreates it |
| `az-outage` | node group to 0 and every instance terminated, nothing drained | the zone's managed instance group resized to 0 directly, bypassing GKE's drain |
| `az-partition` | a network ACL on the zone's subnet (stateless: cuts open connections too) | two VPC firewall deny rules (in and out) at priority 100 on the zone's network tag, for the node, pod and service ranges; kubelet keeps its path to the control plane, so the node stays `Ready`. Firewall rules are stateful, so open connections survive: see Drill results |
| `ng-upgrade` | rolling update of the zone's managed node group | the zone's node pool switched between `e2-standard-2` and `n2d-standard-2`; GKE surges a new node and drains the old one within PodDisruptionBudgets |
| `disk-full`, `switchover` | the same commands | same |

The drills ran between 4 Dec 17:00 and 5 Dec 07:00 UTC, against the same cluster.

## Findings

Seven findings. F1 to F4 are about running on GCP at all (F3 is withheld, see below). F5 and F6 are about failover and are not GCP-specific. F7 is about the network exposure of a default install.

### F1. Cells placed by `zoneId` never schedule on GKE

**What you see.** A new cluster sits in `Progressing`. Gateways, multiorch and poolers are `Pending` with "3 node(s) didn't match Pod's node affinity/selector"; etcd and multiadmin run. Status conditions say "0/3 pods ready" and "Waiting for multipoolers to register" ([`g1-pods.txt`](results/g1-pods.txt), [`g1-conditions.txt`](results/g1-conditions.txt)). Nothing after the apply names the cause.

**Evidence.** At apply, the webhook warns once per cell: "no nodes currently match topology.k8s.aws/zone-id=asia-southeast1-a; pods will be Pending until matching nodes are available" ([`g1-apply.txt`](results/g1-apply.txt)). That is the only place the label appears.

**Mechanism.** The operator turns a cell's `zoneId` into a node selector on `topology.k8s.aws/zone-id` (`pkg/util/metadata/labels.go`). EKS sets that label; GKE and most other platforms set only the standard `topology.kubernetes.io/zone`. The other cell field, `region`, pins to the region only, so it cannot spread cells across zones.

**Confirmed by.** Labelling each node `topology.k8s.aws/zone-id=<its GCE zone>` (through the node pools, [`g1-nodes-labelled.txt`](results/g1-nodes-labelled.txt)). GKE applied the label in place in 31 s without recreating nodes; every Pending pod scheduled at once.

**Impact.** Anyone off EKS who uses `zoneId` gets a cluster that never becomes ready, and after the apply warning scrolls away there is no condition or event that says why.

**Workaround.** Put the AWS label on the nodes (node pool labels on GKE).

**Proposed fix.** Let a cell select on the standard zone label. There is a reason the AWS label exists: on AWS a zone *name* such as `ap-southeast-2a` maps to different physical zones in different accounts, and the zone *ID* does not. So keep `zoneId` for that, and add a `zone` field that selects `topology.kubernetes.io/zone`. Separately, a status condition on the Cell when no node matches its selector would have made this a one-minute diagnosis.

### F2. Backups to GCS stop the cluster from bootstrapping, and later backups fail

**What you see.** After F1's labels, pods are `Running` but never `Ready`. Each pooler loops: it re-runs `initdb`, fails its first backup, removes its data directory and starts again. In zone a, between 16:46:04 and 16:58:15: 60 data-directory removals and 28 failed first-backup attempts, all with pgBackRest exit code 39 ([`g2-pooler-az1.log`](results/g2-pooler-az1.log)). Meanwhile the Shard reports `PostureConsistent=False MultiplePrimaries: observed 2 write-capable primaries`, because freshly initialised nodes are not in recovery.

**Evidence.**

```
ERROR: [039]: HTTP request failed with 404 (Not Found):
  DELETE …/multigres-demo/multigres/backup/multigres/latest
  <Code>NoSuchKey</Code>
```

Stanza creation and WAL archiving to the same bucket with the same key worked ([`g2-bucket.txt`](results/g2-bucket.txt)), so this is not credentials or bucket permissions.

**Mechanism.** In Multigres the first backup is part of bootstrap: one pooler takes it and the others restore from it, and a pooler that cannot complete that step wipes and retries. pgBackRest's S3 driver deletes the `latest` object before writing a backup. AWS S3 answers a delete of a missing key with 204; GCS's S3-compatible XML API answers 404 `NoSuchKey`, and pgBackRest treats that as fatal. The `MultiplePrimaries` condition is a side effect, not a cause, and is the misleading part of the picture.

**Confirmed by.** Creating an empty object at `backup/multigres/latest` by hand at 16:58:15 ([`g2-workaround-at.txt`](results/g2-workaround-at.txt)). The next attempt took backup `20261204-165815F`, and the cluster was `Healthy` at 16:59:06, 51 s later (808 s after the labels). Then a manual incremental and a manual full backup both failed with the same 404 ([`g2-second-backups.txt`](results/g2-second-backups.txt)): `latest` was absent again after the first backup, so the placeholder only buys one backup.

**Impact.** With GCS through the S3 API a cluster never comes up. With the placeholder it comes up and then takes no further base backups; WAL archiving continues, so every restore replays WAL from that one base backup, and restore time keeps growing for as long as the cluster runs. Whether a failing scheduled backup shows up anywhere in Multigres status was not checked.

**Workaround.** None that holds: the placeholder covers one backup.

**Proposed fix.** Multigres accepts only `filesystem` and `s3` (`go/common/backup/config.go`; the operator's CRD enum is `filesystem;s3`). pgBackRest has a native `gcs` repository type (since 2.33). Exposing it fixes the 404, removes the HMAC key, and could allow keyless authentication on GKE through the metadata server that Workload Identity serves (not tested here). Until then, a backup test against each object store the docs name would catch this class of difference.

### F3. Withheld

Reported privately to the maintainers on 5 Dec 2026. The details stay out of this report until they have responded.

### F4. Off AWS, the only way to authenticate backups is a static key

**Evidence and mechanism.** With `credentialsSecret` alone the key type is `auto`, which in pgBackRest means EC2 instance metadata only; the Secret is used only when `useEnvCredentials: true` is also set (here: `repo1-s3-key-type=shared`). The keyless option, `serviceAccountName`, is IRSA, which exists only on EKS.

**Impact.** A first-time GKE user who sets `credentialsSecret` gets a backup that tries EC2 metadata on a GCE VM. Every GKE user stores a long-lived HMAC key in a Secret.

**Proposed fix.** Treat `credentialsSecret` as `shared` without a second flag. The keyless path on GKE comes with F2's native `gcs` type.

### F5. A primary crash fails over in about 20 s; a clean shutdown in about 3 s

**What you see.** Five force-deletes of the primary pod: write outages of 19.2, 2.7, 3.0, 3.5 and 21.2 s, no acknowledged write lost ([`results/runs.csv`](results/runs.csv)). The EKS runs split the same way: 19.5, 19.2 and 1.3 s.

**Evidence.** The fast runs (2, 3, 4) and the slow runs (1, 5) take different paths in multiorch (every multiorch's log, `results/pod-kill-*/logs/`):

| | fast (runs 2, 3, 4) | slow (runs 1, 5) |
|---|---|---|
| first problem seen | `LeaderResigned`, 6 to 7 s after the delete | `ReplicaNotReplicating`, 7 to 9 s after |
| next | promotion in under 1 s | 13 to 17 s of replication repairs on the standbys, each failing with "replication did not start after configuration" |
| failover trigger | the resignation | `LeaderUnreachableByCohort` at +22.8 s and +24.3 s |

**Mechanism** (source at `d272fa9`). On SIGTERM the multipooler's graceful shutdown writes `LIFECYCLE_SHUTDOWN` to its topology record (`StopTopoRegistration`). multiorch treats that record, or a `REQUESTING_DEMOTION` broadcast, as a first-hand resignation and acts at once (`leaderReplacementCause` in `leader_needs_replacement_analyzer.go`). Without it, multiorch has to infer the failure from the cohort, and that path is quorum-gated on purpose. A force-delete still sends SIGTERM but kills the containers almost at once, so whether the record is written first is a race. That race is the whole difference between 3 s and 20 s.

**Confirmed by.** Three hard resets of the primary's VM (`gcloud compute instances reset`, no OS shutdown, so no SIGTERM): none logged `LeaderResigned`; all were detected as `LeaderQuorumWritesStalled` 19 to 21 s after the reset. And the other way round: every drill that shuts the primary down cleanly took the fast path. Deleting the VM (node-terminate, 2.0 s), deleting a zone's VMs through the instance group (az-outage-1, 1.6 s) and a node pool replacement that drains the node (ng-upgrade, 3.5 and 3.7 s) all logged `LeaderResigned` and promoted within about a second of it. GCE shuts the OS down on delete, so the pods get SIGTERM.

**Impact.** About 20 s is the number for unplanned failures (OOM kill, kernel panic, power loss); about 3 s is the number for anything that shuts down cleanly. A pod-kill benchmark that mixes the two reports an average that describes neither. While the slow path runs, multiorch spends most of the 20 s repairing replication on standbys toward a primary that is gone.

**Proposed fix.** Not a bug: inferring a failure needs corroboration. Two things would still help: (1) skip or cut short replication repairs toward a leader that no follower can reach, since they cannot succeed; (2) document the two numbers, and make the drill suite run both a graceful kill and a hard kill.

### F6. A hard reset can split the first election and stall failover for 2 minutes

**What you see.** Three hard resets of the primary's VM, 0 acknowledged writes lost in each. Two took 24.1 s and 20.1 s, as F5 predicts. The third took **120.2 s** ([`results/runs.csv`](results/runs.csv); gaps recomputed from the raw writer events).

**Evidence** (every multiorch's log, `results/node-reset-*/logs/`):

| run | orchestrators that started an election | result | write gap |
|---|---|---|---|
| node-reset-1 | 1 | promoted | 24.1 s |
| node-reset-4 | 2, 0.1 s apart | one recruited both standbys; the other got "no nodes responded to recruit" | 20.1 s |
| node-reset-3 | 2, 0.1 s apart | split: each recruited one standby. The second standby told one of them "cannot accept revocation: already accepted term 11 from coordinator az3". Both failed with "recruited 1 of 3 cohort poolers, need at least 2" | 120.2 s |

In node-reset-3, after both elections failed at +31.9 s, the two surviving orchestrators reported `LeaderHealthUnknown` and started no further election for 87 s. The reset node came back at +41.6 s; its orchestrator restarted at +64.5 s and promoted a standby on `LeaderUnhealthy` at +119.9 s.

**Mechanism** (source at `d272fa9`). Retries are spread out: 10 s base, doubling, with 25 % per-orchestrator jitter (`go/common/ha/backoff.go`). But the jitter is computed from the last revocation relevant to the current failure, and, as I read the code, "when no revocation has been observed yet, callers should act immediately". So the first round has no spreading, and every orchestrator that sees the stall in the same poll starts an election. With three voters and the leader gone, two candidates can split the two remaining votes. After a split, the analyzer's evidence is inconclusive: `LeaderHealthUnknown` is alert-only by design ("the leader may be fine, we just lack conclusive evidence"), so nothing retries. What ended the stall here, inferred from the order of events, is the old node returning: its pooler answered with Postgres not ready, which is conclusive.

**Confirmed by.** Partly. The split and the two failures are in the logs, word for word. What is not tested: whether a node that never came back would have stayed stuck longer, and how often two candidates collide (2 of 3 resets had two; 1 of those 2 split).

**Impact.** An unplanned primary failure usually costs about 20 s of writes, and sometimes costs minutes, depending on scheduling luck between orchestrators. That tail is what an availability target has to budget for, and a five-run benchmark can easily miss it.

**Proposed fix.** For the maintainers to judge; two directions: (1) apply a jitter to the first attempt too (the backoff already has a per-orchestrator jitter function); or (2) after a failed recruitment, treat a vote split (each candidate holding a minority, all voters accounted for) as a reason to retry on the jittered schedule rather than drop to an alert-only state.

Also from these runs: in node-reset-4 Postgres was promoted at +19.6 s and writes resumed at +20.9 s, but multiorch logged "primary.promotion success" only at +32.1 s, after its call to the dead old primary timed out. Timing failover from that log line overstates it by about 11 s.

### F7. A default install has no NetworkPolicies; every component port is reachable from any namespace

**Evidence.** After the drills the operator had created no NetworkPolicy in the cluster namespace ([`results/g9-netpol/policies.txt`](results/g9-netpol/policies.txt) is empty). A pod in a new, unrelated namespace connected to all 35 service ports the operator exposes ([`results/g9-netpol/probe.txt`](results/g9-netpol/probe.txt)): etcd client and peer ports (2379, 2380), each pooler's Postgres (5432) and gRPC ports, each multiorch, multiadmin and the gateways. multiorch logs "multipooler gRPC TLS is not configured" at start.

The operator does have an opt-in `spec.networkPolicy` (off by default, so not set here). When enabled it creates ingress policies for multiadmin and multiadmin-web only ([`BuildAdminNetworkPolicies`](https://github.com/multigres/multigres-operator/blob/main/pkg/cluster-handler/controller/multigrescluster/builders_global.go)); etcd, the poolers, multiorch and the gateways stay open either way.

**What this is not.** A reachability test only. Authentication on etcd, Postgres and the gRPC services was not tested, and nothing was sent beyond a TCP connect.

**Impact.** Dataplane V2 enforces NetworkPolicies, but there are none to enforce. Any workload in the cluster can reach the topology store and the poolers directly, bypassing the gateway. For a shared or multi-tenant cluster that is a hardening gap.

**Proposed fix.** Extend the existing `spec.networkPolicy` from the admin components to the data plane: gateway open to clients, etcd and the poolers limited to the cluster's own components. Plus a documented list of the ports each component needs.

## Drill results

Write outage is the longest gap between acknowledged writes, from the raw events. "Healthy after" is when the Shard was last seen turning `Healthy`, from the fault. No valid run lost an acknowledged write. Per-run numbers: [`results/runs.csv`](results/runs.csv).

| Drill | Runs | Write outage (s) | Healthy after | EKS, same drill |
|---|---|---|---|---|
| `pod-kill` (primary pod, force) | 5 | 19.2, 2.7, 3.0, 3.5, 21.2 | 53 to 134 s | 19.5, 19.2, 1.3 |
| `node-reset` (primary's VM, no shutdown) | 3 | 24.1, 20.1, **120.2** | 113 to 178 s | not run |
| `node-terminate` (primary's VM deleted) | 1 | 2.0 | 288 s | 1.9, 2.2 |
| `az-outage` (the primary's zone) | 2 | 1.6, 2.0 | 623, 629 s (zone back at 356, 349 s) | 0, 0 (a standby's zone) |
| `ng-upgrade` (primary's node pool replaced) | 2 | 3.5, 3.7 | 133, 198 s | 4.5, 2.1 (with load) |
| `switchover` | 3 | 4.6, 3.2, 4.4 | never left Healthy | 2.4, 4.1, 2.2, 8.5 (with load) |
| `az-partition` | 2 | not a partition, see below | | 20.0, 20.4 (with load) |
| `disk-full` | 1 + 1 | see below | | 206 s of rejected writes (with load) |

**Pod kill and node reset** are F5 and F6.

**Clean shutdowns fail over fast on GCP.** VM delete, zone loss through the instance group and node pool replacement all shut the OS down, the pooler gets SIGTERM, and multiorch promotes on `LeaderResigned` (F5's fast path). The zone outages lost the primary's zone and still stopped writes for only 1.6 and 2.0 s. Getting back to three healthy cells took longer than the zone itself: about 4.5 minutes after the zone's node was Ready again, while the pooler's volume reattached and the pod rejoined.

**Node pool replacement** (`e2-standard-2` to `n2d-standard-2`, GKE's surge upgrade) took 3.7 and 5.0 minutes per pool. Writes stopped once, when the old node was drained, about 64 s in. In ng-upgrade-2 the first candidate excluded the departing pooler as ineligible, found no one else answering, and failed; a second orchestrator promoted 1 s later.

**Switchover** costs 3 to 5 s of writes with this writer and the Shard never leaves `Healthy`.

**Partition: the GCP fault was not a partition.** Two VPC firewall deny rules cut the primary's zone off for 240 s, twice. Zero writes failed, nothing failed over, and the isolated-zone writer kept writing too. New connections did fail: `kubectl exec` into the zone, and every orchestrator's periodic topology re-registration ("failed to look up cell … definition from global topology"). The Shard was reported not `Healthy` for about 326 s. The cause is GCP's design: VPC firewall rules are stateful, and a new deny rule applies only to new connections; established ones carry on ([VPC firewall rules](https://cloud.google.com/firewall/docs/firewalls)). Multigres keeps long-lived connections between its parts, so it did not notice. The EKS drill used a network ACL, which is stateless and cuts everything. This makes the GCP result a different, milder fault (new connections refused, old ones fine), and it is reported as that. A real zone partition on GKE needs packets dropped at the node, which this study did not build.

**Disk full: inconclusive on GKE.** disk-full-1 filled the primary's volume to 1 MiB free; by the next sample (20:49:53) the primary had moved from zone a to b, before the volume was grown. Growing the volume through the `MultigresCluster` was followed 1 s later by the pooler pod terminating. That run ended early (a harness mistake, see Validation) without its writer events or logs, so neither event is explained here. disk-full-2 started from the already grown 15 GiB volume and left 64 MiB free; the light writer used only 9 MiB of it in 5 minutes, so the disk never filled. On EKS, under 500 extra connections, a full disk rejected writes for 206 s with no failover.

## Validation

Each drill result rests on three checks: the fault really happened, the measurement covers it, and nothing from another run leaked in.

**The fault happened.** Each run's `fault.txt` holds the cloud's own record: the VM's boot ID before and after a reset (it changed every time); the instance-group size and the zone's node list during an outage (`pods-zone-down.txt`); the firewall rules as created and deleted for a partition; the node pool's machine type before and after a replacement; `df` on the filled volume. After every drill the runner listed firewall rules named `cut-*` and found none left behind.

**The measurement covers it.** The writer runs for 6 minutes with the fault at 60 s, from a zone the fault does not touch. Outages come from the writer's raw per-attempt events, not from logs or the Shard status. `ackcheck verify` then reads back every acknowledged key. A run counts only if verify succeeded and the writer was still running when the fault hit.

**Mistakes in the harness, found and fixed.** Every one of these made a run look different from what happened; none is in the results below.

| What happened | Effect | Fix |
|---|---|---|
| `gcloud` fails under `MSYS_NO_PATHCONV=1` in Git Bash on Windows | every GCP fault would have done nothing, silently | the gcloud wrapper unsets it; each fault records the cloud's answer |
| Scripts copied to a Linux host kept Windows line endings and lost the exec bit | runner failed at start; nothing touched the cluster | convert and `chmod` on copy |
| During a hard reset, `kubectl exec` to a healthy node in another zone failed for about 30 s ("dial timeout") | the wait loop took "exec failed" for "writer finished", so verify ran mid-write (node-reset-1, re-verified after the writer stopped; node-reset-2 lost) | the wait tells "exited" from "unknown" and keeps waiting on unknown |
| The process check matched its own shell (`pgrep -f`) | a wait that never ended | `[a]ckcheck` pattern |
| The folder rename had not reached the remote copy | two drills started their writers but applied no fault | runs moved to `results/_aborted/`, not counted |
| Those two drills were rerun under the same run names, while the aborted writers' rows were still in the table | every insert of the rerun hit a duplicate key, so nothing was acknowledged (three runs read as "no outage") | runs moved to `results/_invalid-dupkey/`; reruns use names never used before |
| `df` on the filled volume failed while the pooler pod restarted, and `set -e` ended the drill | disk-full-1 lost its measurement | observation commands can no longer end a drill |
| The laptop reaped background jobs for memory | pod-kill-5 finished by hand (verify, logs) | drills run from a separate host |

**Shard recovery time.** `collect.py` reports the first `Healthy` after the fault. In az-outage-1 that was a 12 s blip at +50 s, before the zone's node was even gone; the table uses the last transition to `Healthy` instead (+623 s). For every other run the two are the same.

**Cross-checks.** Failover times in the findings are from the client's view (raw writer events), checked against the orchestrators' logs; F6 shows why the log alone is not enough. The EKS runs.csv was regenerated by the same `collect.py` after the GCP changes and came out unchanged.

## What was ruled out

- **Credentials or bucket permissions as the cause of F2.** Stanza creation and WAL archiving to the same bucket with the same key worked; only the `DELETE` of a missing key failed.
- **`MultiplePrimaries` as a real split brain in F2.** It came from freshly initialised poolers that are not in recovery; it cleared as soon as one backup completed.
- **The cell (zone) as the cause of slow pod-kill failovers.** Both slow runs had the primary in cell az1, but the hard resets took the slow path from zones b and c as well. F5 is the signal race, not the zone.
- **Lost acknowledged writes.** None in any valid run: every acknowledged key was read back after the drill.
- **Version drift between runs.** Release channel STABLE with a no-upgrades exclusion. The image digests recorded in each run's `run.txt` are identical in all runs, and the API server and every node reported `v1.35.8-gke.1796000` at the end of the study. (The `kubernetes=` line in `run.txt` is the kubectl client version.)

## Limits

- **Small numbers.** Three to five runs per drill and one run for some. F6's split happened once in three resets. The numbers show what can happen, not how often.
- **One build.** Operator `f61f1370`, data plane `d272fa9`. Both projects move fast.
- **Light load.** The writer does about 400 inserts a second on 8 connections. The EKS day-2 runs added 500 background connections; this study did not, so outage times here are a lower bound for a busy cluster.
- **Zonal control plane.** The Kubernetes API sits in zone a. A zone-a outage here also takes the API away, unlike a regional cluster or EKS.
- **Different zone targets.** On EKS both zone-outage runs took down a standby's zone; here they took down the primary's. The two are not comparable row by row.
- **A GCE delete is a clean shutdown.** Deleting a VM, resizing a group to 0 and node pool replacement all shut the OS down, so on GCP they exercise the fast failover path. Only `instances reset` simulates a crash.
- **Coarse status sampling.** Shard status and node readiness were sampled about every 9 s; times derived from them carry that error. Write outages come from the raw events and do not.
- **No real partition.** GCP firewall rules leave open connections alone, so the partition drill tested a milder fault (see Drill results). Dropping packets at the node would be the GCP equivalent of the EKS network ACL.
- **Disk full not measured.** One run filled the disk but lost its data; the other never filled.
- **Not tested:** a regional control plane, Workload Identity, restore from GCS.

## Reproduce

Needs a Google Cloud project with billing, Terraform, `gcloud`, `kubectl` and Go (for `ackcheck`).

1. Create the infrastructure: `terraform -chdir=terraform apply` (three zonal node pools, Dataplane V2, a bucket and an HMAC key, the budget guard).
2. Install the operator and the cluster: [`scripts/bootstrap.sh`](scripts/bootstrap.sh), then [`scripts/deploy.sh`](scripts/deploy.sh). F1's node labels come from the node pools in Terraform. F2's workaround is manual: once the stanza exists, create an empty object at `backup/multigres/latest` in the bucket, or the cluster does not come up.
3. Run a drill: `CLOUD=gcp ../failure-drill/scripts/drill.sh <drill> <n>` with `<drill>` one of `pod-kill`, `node-reset`, `node-terminate`, `az-outage`, `az-partition`, `ng-upgrade`, `disk-full`, `switchover`. Use a run number not used before (see Validation). [`results/run-remote.sh`](results/run-remote.sh) is the sequence used here.
4. Tabulate: `python ../failure-drill/analysis/collect.py results` writes `results/runs.csv`.
5. Tear down: `terraform -chdir=terraform destroy`, then check for left-over disks and `cut-*` firewall rules.
