package e2e

// charts/redis, the nightly suite (story C.3 step 5, "Failover and chaos"):
// the master cut off from the Sentinels and the replicas while the writer
// still reaches it (NetworkPolicy; internal/redis Partition). The Sentinel
// majority must elect another master within the bound; the old master must
// refuse writes (min-replicas-to-write: it has no replica); once the
// partition heals, exactly one master, and the old one its replica (no
// split brain). Then the lost-write check: a write only the cut-off master
// acknowledged is lost only within the bound the chart's README states, and
// none every replica acknowledged (WAIT 1 is measured, not gated).
//
// Red (recorded in the pull request): with E2E_REDIS_VALUES=
// tests/e2e/testdata/redis-red-no-sentinel.yaml no new master is elected and
// the writer cannot write for longer than the bound: the test must fail.

import (
	"context"
	"strings"
	"testing"
	"time"

	"sigs.k8s.io/e2e-framework/pkg/envconf"
	"sigs.k8s.io/e2e-framework/pkg/features"

	"github.com/stakater/hardened-images/tests/e2e/internal/redis"
)

func TestRedisPartition(t *testing.T) {
	const ns = "redis-partition"
	image := redisImage(t, "redis-8-12")
	var rel *redis.Release
	var w *redis.Writer
	var windows []redis.Window

	f := features.New("charts/redis: the master partitioned from the Sentinels and the replicas").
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
		Assess("a new master within the bound; the cut-off one refuses writes; after the heal it is a replica, and one master", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			old, err := rel.Settled(ctx, rel.Bound)
			if err != nil {
				t.Fatal(err)
			}
			// Some writes before the fault.
			time.Sleep(5 * time.Second)
			// The fault's time is when the partition took effect (Partition),
			// not when its policy was stored.
			at, err := rel.Partition(ctx, old)
			if err != nil {
				_ = rel.Heal(ctx)
				t.Fatalf("partitioning %s: %v", old, err)
			}
			windows = append(windows, redis.FaultWindow(at, rel.MaxLag))
			healed := false
			defer func() {
				if !healed {
					_ = rel.Heal(ctx)
				}
			}()
			m, err := rel.NewMasterWithout(ctx, old, rel.Bound)
			if err != nil {
				t.Fatalf("no new master within %v of the partition: %v", rel.Bound, err)
			}
			t.Logf("partition of %s at %s: new master %s after %v", old, at.Format(time.RFC3339), m, time.Since(at).Round(time.Second))
			out, _ := rel.Admin(ctx, old, "SET", "e2e:partitioned", "x")
			if !strings.Contains(out, "NOREPLICAS") {
				t.Errorf("the cut-off master %s answered %q to a write, want NOREPLICAS", old, out)
			}
			// Writes go on through the new master for a while.
			time.Sleep(10 * time.Second)
			if err := rel.Heal(ctx); err != nil {
				t.Fatalf("healing: %v", err)
			}
			healed = true
			now, err := rel.Settled(ctx, rel.Bound)
			if err != nil {
				t.Fatalf("not exactly one master within %v of the heal: %v", rel.Bound, err)
			}
			if now == old {
				t.Fatalf("the cut-off master %s is master again", old)
			}
			if r := rel.Role(ctx, old); r != "slave" {
				t.Fatalf("%s is %q after the heal, want a replica", old, r)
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
