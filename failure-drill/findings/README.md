# Findings

Problems found while deploying and running the drills, each with the evidence collected at the time. The folder of each finding holds that evidence.

| ID | Finding | Impact | Workaround | Upstream |
|---|---|---|---|---|
| [F1](F1-pool-fsgroup-ebs/README.md) | Pool pods set no `fsGroup` by default, so on EBS the pooler cannot create its directories and never starts | the default cluster never becomes ready on EKS | set `fsGroup: 999` on every pool | [operator#858](https://github.com/multigres/multigres-operator/issues/858) |
| [F2](F2-rollout-blocked-cannot-repair/README.md) | After the spec is fixed, the operator will not replace the broken pods, because a rollout waits for a primary that cannot exist | a cluster created with the F1 problem stays stuck after the fix | delete the pool pods by hand once | [operator#858](https://github.com/multigres/multigres-operator/issues/858) |
| [F3](F3-etcd-not-spread-across-zones/README.md) | By default the operator-managed global etcd has no zone spread; two of three members (and their zonal EBS volumes) landed in one zone. The spec supports a spread (`globalTopoServer.placement`), but nothing sets or documents it | losing that zone loses etcd quorum; writes and failover kept working without it in the zone outage drill | set `placement.topologySpreadConstraints` at creation | not filed |
| [F4](F4-etcd-pdb-blocks-zone-maintenance/README.md) | With two etcd members in one zone, draining that zone's node deadlocks on the etcd PodDisruptionBudget: `kubectl drain` timed out after 10 minutes, and EKS scale-in sat in `Terminating:Wait` | node patching, node group upgrades and consolidation stall in that zone, with etcd one failure from losing quorum | spread etcd (F3), or two nodes per zone | not filed |
| [O1–O4](O-monitoring-gaps/README.md) | The operator's own monitoring during a zone outage: no alert for etcd or the topology; Cluster Health shows `Progressing` and 0 clusters in error; metrics pushed only every ~60 s; wrong namespace in one panel | incidents look smaller than they are, and short failovers are invisible on the dashboards | see the finding | not filed |

A finding is reported upstream only after it reproduces on a fresh cluster, as one issue with the smallest setup that shows it.
