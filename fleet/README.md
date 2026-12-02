# fleet

What one small database costs when every tenant is its own `MultigresCluster`, and what stops the next one. [`scripts/density.sh`](scripts/density.sh) adds tenants one at a time, each in its own namespace with one cell pinned to `apse2-az1`, and waits for each to be `Healthy`. The tenant spec is the operator's minimal sample plus what it takes to start on EBS. Operator `8913fb8a`, data plane `b73d9f40`, one `m7i-flex.large` node per zone (2 vCPU, 8 GiB), 2 Dec 2026.

## Summary

| | Result |
|---|---|
| The minimal sample as is (one cell) | **never starts on EBS** without `fsGroup` (finding [F1](../failure-drill/findings/F1-pool-fsgroup-ebs/README.md)); with it, **never initializes**: the operator gives a one-cell pool 2 poolers, and multiorch will not bootstrap a cohort that cannot lose one ([multigres-operator#684](https://github.com/multigres/multigres-operator/issues/684), reproduced here, [`results/density-1`](results/density-1/NOTE.txt)) |
| Smallest tenant that comes up | 3 poolers in the cell: `Healthy` after **67 s** ([`results/density-2`](results/density-2)) |
| One tenant | **10 pods, 7 EBS volumes** (16 GiB), **1,200m CPU and 2.25 GiB memory requested** |
| Of which the tenant's own control plane | 7 of the 10 pods (3 etcd members, multiadmin, its web UI, multiorch, the gateway): **600m of the 1,200m CPU**; the other 600m is the 3 poolers (200m each: multipooler 100m, Postgres 100m) |
| With one etcd shared by all tenants | **7 pods, 4 volumes, 900m CPU, 1.5 GiB**; `Healthy` after 51 s ([`results/density-3`](results/density-3)) |
| Tenants per 2-vCPU node in the zone | **1, with or without the shared etcd.** The second tenant's third pooler stayed `Pending`, "Insufficient cpu" (node at 95% and 90% of its CPU requested) |

Placement is in [`tenant-1-placement.txt`](results/density-2/tenant-1-placement.txt) and the node after each tenant in [`timeline.txt`](results/density-2/timeline.txt). The per-pod listing in `tenant-1-requests.txt` of runs 2 and 3 misses each pool pod's Postgres container, a native sidecar (100m, 256Mi; [`REQUESTS-NOTE.txt`](results/density-2/REQUESTS-NOTE.txt)); the totals above include it and match the node's own figures: one tenant added 850m to the zone's node in run 2 (etcd member 100m, multiorch 50m, poolers 600m, gateway 100m) and 750m in run 3.

## What it means

1. **CPU requests run out first, long before pods or EBS attachments.** With one tenant the zone's node had 13 of 29 pod slots and 5 volumes attached. The limit is the requests the operator sets, not what the tenants use: these tenants were idle.
2. **Half of a tenant is control plane, and sharing etcd does not raise density.** Each `MultigresCluster` brings its own 3-member etcd, admin, multiorch and gateway. Pointing every tenant at one shared etcd ([`manifests/shared-etcd.yaml`](manifests/shared-etcd.yaml); the operator gives each cluster its own root in it) removed 3 pods, 3 volumes and 300m CPU per tenant, but only one etcd member per tenant had been on the zone's node. What fills that node is what has to be in the zone: 3 poolers, multiorch and the gateway, 750m. Fitting more tenants per node takes smaller requests for idle tenants, which was not tried here.
3. **A one-zone tenant needs 3 poolers.** 2 meets `AT_LEAST_2` but multiorch will not start on it, by design, so a fleet's smallest unit is 3 Postgres instances and 3 volumes per database.
4. **Its etcd members are not spread by default** (finding F3): here 2 of tenant-1's 3 members were on one node in `apse2-az3`.

## Limits

- One node per zone, and each tenant pinned to one zone, so this measures one node's capacity, not the cluster's. Requests on the other nodes (etcd, admin) grow too.
- Idle tenants. Nothing here says how many busy databases a node can serve.
- Three runs (the first only shows the bootstrap problem), each stopped at the first tenant that did not come up. The script stops there by design.
- The shared etcd is a plain 3-member StatefulSet without TLS, one member per zone, for this measurement only.

## Reproduce

With the demo cluster deleted, so the nodes hold only the tenants and system pods:

```sh
fleet/scripts/density.sh 1     # TENANTS (8), ZONE (apse2-az1), TENANT_WAIT per tenant (12m)
kubectl apply -f fleet/manifests/shared-etcd.yaml && SHARED_ETCD=1 fleet/scripts/density.sh 3
```

The tenants are left running; delete each `MultigresCluster`, then its namespace.
