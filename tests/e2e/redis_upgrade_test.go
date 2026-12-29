package e2e

// charts/redis, the nightly suite (story C.3 step 5, "Upgrade"): a release
// on the factory's Redis 8.4 (the approved redis-8-4) moved to Redis 8.12
// (redis-8-12, the chart's default), as helm upgrade with a new image does,
// with the writer running. Every pod ends on 8.12, no PersistentVolumeClaim
// is made again, exactly one master, no write every replica acknowledged is
// lost, and the writer is never without a master for longer than the
// bound. The chart has no published version yet, so the upgrade from the
// previous chart version (plan C.3) starts with the first publish (step 11);
// this is the line upgrade.
// Control: before the move, every pod runs 8.4.
//
// Red (recorded in the pull request): with E2E_IMAGE_REDIS_8_12 set to the
// do-nothing UBI minimal image, the upgrade must fail.

import (
	"context"
	"strings"
	"testing"
	"time"

	"sigs.k8s.io/e2e-framework/pkg/envconf"
	"sigs.k8s.io/e2e-framework/pkg/features"

	"github.com/stakater/hardened-images/tests/e2e/internal/redis"
)

func TestRedisUpgrade(t *testing.T) {
	const ns = "redis-upgrade"
	from := redisImage(t, "redis-8-4")
	to := redisImage(t, "redis-8-12")
	var rel *redis.Release
	var w *redis.Writer
	var windows []redis.Window

	onEvery := func(ctx context.Context, t *testing.T, image string) {
		t.Helper()
		imgs, err := rel.Images(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(imgs) != rel.Redis+rel.Sentinels {
			t.Fatalf("%d pods, want %d: %v", len(imgs), rel.Redis+rel.Sentinels, imgs)
		}
		for p, img := range imgs {
			if img != image {
				t.Fatalf("%s runs %s, want %s", p, img, image)
			}
		}
	}

	f := features.New("charts/redis: Redis 8.4 to 8.12 with writes running").
		Setup(func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			var err error
			if rel, err = redis.Install(ctx, cfg.Client().Resources(), ns, from); err != nil {
				t.Fatal(err)
			}
			if w, err = rel.StartWriter(ctx, from); err != nil {
				t.Fatalf("the writer did not start: %v", err)
			}
			return ctx
		}).
		Assess("control: before the upgrade every pod runs 8.4", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			onEvery(ctx, t, from)
			return ctx
		}).
		Assess("moved to 8.12: every pod on it, the same volumes, one master", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			before, err := rel.PVCs(ctx)
			if err != nil {
				t.Fatal(err)
			}
			start := time.Now()
			if err := rel.SetImage(ctx, to, 15*time.Minute); err != nil {
				t.Fatalf("%v (%s)", err, rel.Describe(ctx))
			}
			windows = append(windows, redis.Window{From: start.Add(-time.Second), To: time.Now().Add(rel.MaxLag + 2*time.Second)})
			t.Logf("upgrade took %v", time.Since(start).Round(time.Second))
			onEvery(ctx, t, to)
			m, err := rel.Settled(ctx, rel.Bound)
			if err != nil {
				t.Fatalf("not exactly one master after the upgrade: %v", err)
			}
			info, err := rel.Admin(ctx, m, "INFO", "server")
			if err != nil || !strings.Contains(info, "redis_version:8.12.") {
				t.Fatalf("the master %s is not Redis 8.12: %v", m, err)
			}
			after, err := rel.PVCs(ctx)
			if err != nil {
				t.Fatal(err)
			}
			if len(after) != len(before) {
				t.Fatalf("volumes before %v, after %v", before, after)
			}
			for n, uid := range before {
				if after[n] != uid {
					t.Fatalf("PersistentVolumeClaim %s was made again (%s, now %s)", n, uid, after[n])
				}
			}
			return ctx
		}).
		Assess("no write every replica acknowledged is lost, and the writer always found a master within the bound", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			w.Check(ctx, t, windows)
			return ctx
		}).
		Teardown(func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			deleteNamespace(ctx, cfg, ns)
			return ctx
		}).Feature()

	testenv.Test(t, f)
}
