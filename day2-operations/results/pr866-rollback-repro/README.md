# multigres-operator#866: operator rollback, then upgrade

Operator [#866](https://github.com/multigres/multigres-operator/pull/866) (`43988a1`) and its merge-base (`93b131e`), on the EKS cluster used for the day-2 runs, 29 Nov 2026. A fresh default cluster (one pool across three zones), no client load.

1. Cluster created under #866, then on the new images.
2. Operator rolled back to `93b131e`, one image rollout.
3. Operator back to #866.
4. One image rollout under #866.

`repro.log` has each step with the Shard's `RollingUpdate` condition and the field managers that own it, and the count of rejected status applies in the operator log. The `*-shard.json` files are the Shard with its managed fields after each step. `operator-pr.log` is the #866 operator's log after step 4.

After step 2 the rollout manager (`multigres-shard-rollout`) owns only the condition's `type`; the main manager (`multigres-shard`) owns the rest. From step 3 every status apply is rejected (`status.conditions[…].lastTransitionTime: Required value`, and the same for `message`, `reason`, `status`), and in step 4 no pod was replaced in 921 s.

`rollout_status_roundtrip_integration_test.go` is the same sequence as an envtest test for the operator repo's `pkg/resource-handler/controller/shard` package (`-tags integration`). It fails on `43988a1` with the same error and passes without the rollback step.

The rollouts on the one-pool-per-zone layout are in `../storm-mg-upgrade-c500-pools-*`; the single-pool control is `../storm-mg-upgrade-c500-pr866base-1` and `-pr866head-1`.
