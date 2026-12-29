package e2e

// charts/redis, the nightly suite (story C.3 step 5, "Durability"): data
// written and acknowledged by every replica survives a rolling restart of
// every pod, and a full stop and start (every Redis pod and every Sentinel
// scaled to 0 and back; bitnami/charts#5181, CloudPirates #1924). Compared
// key by key (DEBUG DIGEST is off in Redis's default configuration).
//
// Red (recorded in the pull request, plan check 5): with E2E_REDIS_VALUES=
// tests/e2e/testdata/redis-red-no-persistence.yaml (persistence off,
// persistence.acknowledgeDataLoss) the full stop must lose the data, and
// the test must fail.

import (
	"context"
	"testing"
	"time"

	"sigs.k8s.io/e2e-framework/pkg/envconf"
	"sigs.k8s.io/e2e-framework/pkg/features"

	"github.com/stakater/hardened-images/tests/e2e/internal/redis"
)

func TestRedisDurability(t *testing.T) {
	const ns = "redis-durability"
	const keys = 2000
	image := redisImage(t, "redis-8-12")
	var rel *redis.Release
	prefix := "d"

	// all checks that exactly one master is settled and has every key.
	all := func(ctx context.Context, t *testing.T, after string) {
		t.Helper()
		m, err := rel.Settled(ctx, 2*rel.Bound)
		if err != nil {
			t.Fatalf("after %s, not exactly one master: %v", after, err)
		}
		out, err := rel.Keys(ctx, m, prefix)
		if err != nil {
			t.Fatal(err)
		}
		got, err := redis.Seqs(out, prefix)
		if err != nil {
			t.Fatal(err)
		}
		missing := 0
		for i := 1; i <= keys; i++ {
			if !got[i] {
				missing++
			}
		}
		if missing > 0 || len(got) != keys {
			t.Fatalf("after %s the master %s has %d of the %d keys written (%d missing)", after, m, len(got), keys, missing)
		}
		t.Logf("after %s: master %s has all %d keys", after, m, keys)
	}

	f := features.New("charts/redis: data survives a rolling restart and a full stop").
		Setup(func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			var err error
			if rel, err = redis.Install(ctx, cfg.Client().Resources(), ns, image); err != nil {
				t.Fatal(err)
			}
			m, err := rel.Settled(ctx, rel.Bound)
			if err != nil {
				t.Fatal(err)
			}
			if err := rel.Fill(ctx, m, prefix, keys); err != nil {
				t.Fatalf("writing the data: %v", err)
			}
			// appendfsync everysec: on disk within a second.
			time.Sleep(2 * time.Second)
			return ctx
		}).
		Assess("a rolling restart of every Redis pod and Sentinel keeps every key", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			if rel.Sentinels > 0 {
				if err := rel.Restart(ctx, redis.Name+"-sentinel", 10*time.Minute); err != nil {
					t.Fatal(err)
				}
			}
			if err := rel.Restart(ctx, redis.Name, 10*time.Minute); err != nil {
				t.Fatal(err)
			}
			all(ctx, t, "a rolling restart")
			return ctx
		}).
		Assess("a full stop and start keeps every key", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			names := []string{redis.Name}
			if rel.Sentinels > 0 {
				names = append(names, redis.Name+"-sentinel")
			}
			for _, n := range names {
				if err := rel.Scale(ctx, n, 0, 5*time.Minute); err != nil {
					t.Fatalf("stopping %s: %v", n, err)
				}
			}
			type up struct {
				name string
				n    int
			}
			ups := []up{{redis.Name, rel.Redis}}
			if rel.Sentinels > 0 {
				ups = append(ups, up{redis.Name + "-sentinel", rel.Sentinels})
			}
			// Both at once, as a cluster restart brings them back.
			errs := make(chan error, len(ups))
			for _, u := range ups {
				go func(u up) { errs <- rel.Scale(ctx, u.name, int32(u.n), 10*time.Minute) }(u)
			}
			for range ups {
				if err := <-errs; err != nil {
					t.Fatalf("starting again: %v (%s)", err, rel.Describe(ctx))
				}
			}
			all(ctx, t, "a full stop and start")
			return ctx
		}).
		Teardown(func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			deleteNamespace(ctx, cfg, ns)
			return ctx
		}).Feature()

	testenv.Test(t, f)
}
