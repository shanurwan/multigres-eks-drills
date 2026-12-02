# fleet

What one small database costs when every tenant is its own `MultigresCluster`, and what stops the next one. [`scripts/density.sh`](scripts/density.sh) adds tenants one at a time, each in its own namespace with one cell pinned to `apse2-az1`, and waits for each to be `Healthy`. The tenant spec is the operator's minimal sample plus what it takes to start on EBS. Operator `8913fb8a`, data plane `b73d9f40`, one `m7i-flex.large` node per zone (2 vCPU, 8 GiB), 2 Dec 2026.

## Summary

| | Result |
|---|---|
| The minimal sample as is (one cell) | **never starts on EBS** without `fsGroup` (finding [F1](../failure-drill/findings/F1-pool-fsgroup-ebs/README.md)); with it, **never initializes**: the operator gives a one-cell pool 2 poolers, and multiorch will not bootstrap a cohort that cannot lose one ([multigres-operator#684](https://github.com/multigres/multigres-operator/issues/684), reproduced here, [`results/density-1`](results/density-1/NOTE.txt)) |
| Smallest tenant that comes up | 3 poolers in the cell: `Healthy` after **67 s** ([`results/density-2`](results/density-2)) |
| One tenant | **10 pods, 7 EBS volumes** (16 GiB), **950m CPU and 1.5 GiB memory requested** |
| Of which the tenant's own control plane | 7 of the 10 pods (3 etcd members, multiadmin, its web UI, multiorch, the gateway): **600m of the 950m CPU** |
| Tenants per 2-vCPU node in the zone | **1**. The second tenant's third pooler stayed `Pending`, "Insufficient cpu", with the node at 95% of its CPU requested |

Requests per pod are in [`tenant-1-requests.txt`](results/density-2/tenant-1-requests.txt), placement in [`tenant-1-placement.txt`](results/density-2/tenant-1-placement.txt), the node after each tenant in [`timeline.txt`](results/density-2/timeline.txt).

## What it means

1. **CPU requests run out first, long before pods or EBS attachments.** With one tenant the zone's node had 13 of 29 pod slots and 5 volumes attached. The limit is the requests the operator sets, not what the tenants use: these tenants were idle.
2. **Most of a tenant is control plane.** Each `MultigresCluster` brings its own 3-member etcd, admin, multiorch and gateway. For many small databases that is the cost to remove: a shared topology server (the operator's `external-etcd` sample) and smaller requests for idle tenants. Neither was measured here.
3. **A one-zone tenant needs 3 poolers.** 2 meets `AT_LEAST_2` but multiorch will not start on it, by design, so a fleet's smallest unit is 3 Postgres instances and 3 volumes per database.
4. **Its etcd members are not spread by default** (finding F3): here 2 of tenant-1's 3 members were on one node in `apse2-az3`.

## Limits

- One node per zone, and each tenant pinned to one zone, so this measures one node's capacity, not the cluster's. Requests on the other nodes (etcd, admin) grow too.
- Idle tenants. Nothing here says how many busy databases a node can serve.
- Two runs, stopped at the first tenant that did not come up. The script stops there by design.

## Reproduce

With the demo cluster deleted, so the nodes hold only the tenants and system pods:

```sh
fleet/scripts/density.sh 1     # TENANTS (8), ZONE (apse2-az1), TENANT_WAIT per tenant (12m)
```

The tenants are left running; delete each `MultigresCluster`, then its namespace.
