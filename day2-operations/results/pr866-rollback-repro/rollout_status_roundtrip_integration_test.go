//go:build integration
// +build integration

package shard

import (
	"path/filepath"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	policyv1 "k8s.io/api/policy/v1"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/client-go/tools/record"
	"sigs.k8s.io/controller-runtime/pkg/client"

	multigresv1alpha1 "github.com/multigres/multigres-operator/api/v1alpha1"
	"github.com/multigres/multigres-operator/pkg/ownership"
	"github.com/multigres/multigres-operator/pkg/testutil"
)

// An operator that writes RollingUpdate under the rollout manager is rolled
// back to one that writes it with the rest of the status, then upgraded again.
// The earlier operator's forced apply under the main manager takes every field
// of the condition except its list key, which the rollout manager keeps. On the
// next pass this operator's status apply leaves the condition out, and what the
// main manager held is removed, leaving an entry with only its type. The
// apiserver rejects that status, so the Shard can no longer record anything.
func TestRollingUpdateSurvivesOperatorRollbackAndUpgrade(t *testing.T) {
	t.Parallel()

	scheme := runtime.NewScheme()
	require.NoError(t, multigresv1alpha1.AddToScheme(scheme))
	require.NoError(t, corev1.AddToScheme(scheme))
	require.NoError(t, appsv1.AddToScheme(scheme))
	require.NoError(t, policyv1.AddToScheme(scheme))
	cfg := testutil.SetUpEnvtest(
		t,
		testutil.WithCRDPaths(filepath.Join("../../../../", "config", "crd", "bases")),
	)
	c := testutil.SetUpClient(t, cfg, scheme)
	r := &ShardReconciler{
		Client:   ownership.SkipNoopApplies(c),
		Recorder: record.NewFakeRecorder(100),
	}
	ctx := t.Context()

	shard := &multigresv1alpha1.Shard{
		ObjectMeta: metav1.ObjectMeta{Name: "rollback-upgrade", Namespace: "default"},
		Spec: multigresv1alpha1.ShardSpec{
			DatabaseName:   "postgres",
			TableGroupName: "default",
			ShardName:      "0-inf",
			PostgresPasswordSecretRef: multigresv1alpha1.PostgresPasswordSecretRef{
				Name: "multigres-admin-password",
				Key:  PostgresPasswordSecretKey,
			},
			Images: multigresv1alpha1.ShardImages{
				Multiorch:   "ghcr.io/multigres/multigres:main",
				Multipooler: "ghcr.io/multigres/multigres:main",
				Postgres:    "postgres:17",
			},
			GlobalTopoServer: multigresv1alpha1.GlobalTopoServerRef{
				Address:        "global-topo:2379",
				RootPath:       "/multigres/global",
				Implementation: "etcd",
			},
			Pools: map[multigresv1alpha1.PoolName]multigresv1alpha1.PoolSpec{
				"primary": {
					Cells:   []multigresv1alpha1.CellName{"zone-a"},
					Type:    "readWrite",
					Storage: multigresv1alpha1.StorageSpec{Size: "1Gi"},
				},
			},
		},
	}
	require.NoError(t, c.Create(ctx, shard))
	get := func() *multigresv1alpha1.Shard {
		s := &multigresv1alpha1.Shard{}
		require.NoError(t, c.Get(ctx, client.ObjectKeyFromObject(shard), s))
		return s
	}

	// This operator: status, then the rollout verdict under the rollout manager.
	s := get()
	s.Status.Phase = multigresv1alpha1.PhaseHealthy
	require.NoError(t, r.patchStatus(ctx, s, ""))
	_, err := r.applyPartialStatus(ctx, get(), backupStatus{Conditions: []metav1.Condition{{
		Type:               rollingUpdateCondition,
		Status:             metav1.ConditionFalse,
		Reason:             "PodsUpToDate",
		Message:            "current",
		LastTransitionTime: metav1.NewTime(time.Unix(100, 0)),
	}}}, ownership.ManagerShardRollout, "")
	require.NoError(t, err)

	// The earlier operator: the whole status, RollingUpdate included, under the
	// main manager.
	old := get()
	meta.SetStatusCondition(&old.Status.Conditions, metav1.Condition{
		Type:               rollingUpdateCondition,
		Status:             metav1.ConditionTrue,
		Reason:             "RollingUpdate",
		Message:            "replacing pods",
		LastTransitionTime: metav1.NewTime(time.Unix(200, 0)),
	})
	require.NoError(t, ownership.ApplyStatus(ctx, c, &multigresv1alpha1.Shard{
		TypeMeta: metav1.TypeMeta{
			APIVersion: multigresv1alpha1.GroupVersion.String(),
			Kind:       "Shard",
		},
		ObjectMeta: metav1.ObjectMeta{Name: old.Name, Namespace: old.Namespace},
		Status:     old.Status,
	}, ownership.ManagerShard))

	// This operator again: its first status write must succeed and keep a
	// complete RollingUpdate condition.
	s = get()
	s.Status.Phase = multigresv1alpha1.PhaseProgressing
	require.NoError(t, r.patchStatus(ctx, s, multigresv1alpha1.PhaseHealthy))
	got := meta.FindStatusCondition(get().Status.Conditions, rollingUpdateCondition)
	require.NotNil(t, got)
	require.NotEmpty(t, got.Reason)
	require.NotEmpty(t, got.Status)
}
