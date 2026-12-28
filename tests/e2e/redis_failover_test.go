package e2e

// charts/redis, the nightly suite (story C.3 step 5, plan
// docs/planning/c3-redis-chart.md, "Failover and chaos"): the chart's
// defaults (Sentinel: a master, two replicas, three Sentinels) on a kind
// cluster of four workers, with a writer running throughout. Two faults of
// the master: its pod deleted with no grace period (a crash), and its node
// drained (cordon, then eviction through the PodDisruptionBudgets). After
// each, exactly one master, named by every Sentinel, within the bound
// (down-after-milliseconds + failover-timeout + 10 s); no second master once
// the old pod is back. Then the lost-write check (internal/redis/writer.go):
// no write every replica acknowledged (WAIT 2) is lost, and a write only the
// master acknowledged is lost only within the bound the chart's README
// states.
//
// Red (recorded in the pull request): with E2E_REDIS_VALUES=
// tests/e2e/testdata/redis-red-no-sentinel.yaml (architecture replication:
// no Sentinel, nothing fails over) the drain must fail.

import (
	"context"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"sigs.k8s.io/e2e-framework/pkg/envconf"
	"sigs.k8s.io/e2e-framework/pkg/features"

	"github.com/stakater/hardened-images/tests/e2e/internal/approved"
	"github.com/stakater/hardened-images/tests/e2e/internal/redis"
)

// redisImage is an approved Redis image (E2E_IMAGE_<NAME> overrides it, for
// a red run).
func redisImage(t *testing.T, name string) string {
	t.Helper()
	img, err := approved.Image(name)
	if err != nil {
		t.Fatal(err)
	}
	return img
}

func deleteNamespace(ctx context.Context, cfg *envconf.Config, ns string) {
	_ = cfg.Client().Resources().Delete(ctx, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: ns}})
}

func TestRedisFailover(t *testing.T) {
	const ns = "redis-failover"
	image := redisImage(t, "redis-8-12")
	var rel *redis.Release
	var w *redis.Writer
	var windows []redis.Window

	f := features.New("charts/redis: the master crashes, then its node is drained").
		Setup(func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			var err error
			if rel, err = redis.Install(ctx, cfg.Client().Resources(), ns, image); err != nil {
				t.Fatal(err)
			}
			if w, err = rel.StartWriter(ctx, image); err != nil {
				t.Fatalf("the writer did not start: %v", err)
			}
			return ctx
		}).
		Assess("the master pod deleted with no grace period: exactly one master within the bound once it is back, and no second one", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			old, err := rel.Settled(ctx, rel.Bound)
			if err != nil {
				t.Fatal(err)
			}
			_, uid, err := rel.PodNode(ctx, old)
			if err != nil {
				t.Fatal(err)
			}
			at := time.Now()
			windows = append(windows, redis.FaultWindow(at, rel.MaxLag))
			if err := rel.ForceDelete(ctx, old); err != nil {
				t.Fatal(err)
			}
			if err := rel.Back(ctx, old, uid, 3*time.Minute); err != nil {
				t.Fatalf("%s did not come back: %v", old, err)
			}
			m, err := rel.Settled(ctx, rel.Bound)
			if err != nil {
				t.Fatalf("not exactly one master within %v of %s coming back: %v", rel.Bound, old, err)
			}
			t.Logf("forced delete of %s at %s: master %s, settled after %v", old, at.Format(time.RFC3339), m, time.Since(at).Round(time.Second))
			return ctx
		}).
		Assess("the master's node drained: the master moves within the bound, and the old one rejoins as a replica when the node is back", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			old, err := rel.Settled(ctx, rel.Bound)
			if err != nil {
				t.Fatal(err)
			}
			node, uid, err := rel.PodNode(ctx, old)
			if err != nil {
				t.Fatal(err)
			}
			at := time.Now()
			windows = append(windows, redis.FaultWindow(at, rel.MaxLag))
			defer func() {
				if err := rel.Uncordon(ctx, node); err != nil {
					t.Errorf("uncordon %s: %v", node, err)
				}
			}()
			if err := rel.Drain(ctx, node, 2*time.Minute); err != nil {
				t.Fatalf("draining %s: %v", node, err)
			}
			m, err := rel.NewMasterWithout(ctx, old, rel.Bound)
			if err != nil {
				t.Fatalf("the master did not move off the drained node %s within %v: %v", node, rel.Bound, err)
			}
			t.Logf("drain of %s (master %s) at %s: new master %s after %v", node, old, at.Format(time.RFC3339), m, time.Since(at).Round(time.Second))
			// Its volume is on that node (kind's local-path), so the pod
			// waits for the node.
			if err := rel.Uncordon(ctx, node); err != nil {
				t.Fatal(err)
			}
			if err := rel.Back(ctx, old, uid, 5*time.Minute); err != nil {
				t.Fatalf("%s did not come back after the uncordon: %v", old, err)
			}
			now, err := rel.Settled(ctx, rel.Bound)
			if err != nil {
				t.Fatalf("not exactly one master after %s came back: %v", old, err)
			}
			if now == old {
				t.Fatalf("%s came back as master", old)
			}
			return ctx
		}).
		Assess("no write every replica acknowledged is lost; others only within the bound", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			w.Check(ctx, t, windows)
			return ctx
		}).
		Teardown(func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			deleteNamespace(ctx, cfg, ns)
			return ctx
		}).Feature()

	testenv.Test(t, f)
}
