package e2e

// charts/harbor on charts/harbor-config, the nightly suite (story C.4 step 6,
// step 6a: the harness). tests/e2e/harbor/fixture.sh installs the pair, as
// the chart test's harbor-ha scenario does, on kind with three workers
// (make e2e-harbor). This test is what the later cases (failover, TLS,
// replication, backup and restore, upgrade, soak) stand on: Harbor's own
// health API reports every part it runs healthy, by name.
// Control: with the job service scaled to nothing, the same check reports it
// unhealthy; once it is back, healthy again. So the check reads each part.
//
// Red (recorded in the pull request): with E2E_HARBOR_STAND_IN=1 the core is
// the do-nothing UBI minimal image, and this test must fail.

import (
	"context"
	"encoding/json"
	"fmt"
	"testing"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
	"sigs.k8s.io/e2e-framework/pkg/envconf"
	"sigs.k8s.io/e2e-framework/pkg/features"

	"github.com/stakater/hardened-images/tests/e2e/internal/kube"
)

const (
	harborNS      = "harbor-e2e"
	harborRelease = "ct-harbor-ha"
)

// harborParts is what the pair runs and Harbor's health API must name.
var harborParts = []string{"core", "database", "jobservice", "portal", "redis", "registry", "registryctl", "trivy"}

// harborHealth asks the core's health API through the API server's service
// proxy and returns each component's status by name.
func harborHealth(ctx context.Context, cs kubernetes.Interface) (map[string]string, error) {
	raw, err := cs.CoreV1().Services(harborNS).ProxyGet("http", harborRelease+"-core", "http", "/api/v2.0/health", nil).DoRaw(ctx)
	if err != nil {
		return nil, err
	}
	var h struct {
		Components []struct{ Name, Status string }
	}
	if err := json.Unmarshal(raw, &h); err != nil {
		return nil, fmt.Errorf("the health API answered %q: %v", raw, err)
	}
	out := map[string]string{}
	for _, c := range h.Components {
		out[c.Name] = c.Status
	}
	return out, nil
}

// allHealthy is nil when every part is reported healthy.
func allHealthy(ctx context.Context, cs kubernetes.Interface) error {
	h, err := harborHealth(ctx, cs)
	if err != nil {
		return err
	}
	for _, p := range harborParts {
		if h[p] != "healthy" {
			return fmt.Errorf("%s is %q: %v", p, h[p], h)
		}
	}
	return nil
}

func scaleJobservice(ctx context.Context, t *testing.T, cfg *envconf.Config, replicas int32) {
	t.Helper()
	r := cfg.Client().Resources()
	d := &appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{Name: harborRelease + "-jobservice", Namespace: harborNS}}
	if err := r.Get(ctx, d.Name, harborNS, d); err != nil {
		t.Fatal(err)
	}
	d.Spec.Replicas = &replicas
	if err := r.Update(ctx, d); err != nil {
		t.Fatal(err)
	}
}

func TestHarborPair(t *testing.T) {
	var cs kubernetes.Interface
	var jobservice int32

	f := features.New("charts/harbor on charts/harbor-config: every part healthy").
		Setup(func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			var err error
			if cs, err = kubernetes.NewForConfig(cfg.Client().RESTConfig()); err != nil {
				t.Fatal(err)
			}
			d := &appsv1.Deployment{}
			if err := cfg.Client().Resources().Get(ctx, harborRelease+"-jobservice", harborNS, d); err != nil {
				t.Fatalf("the fixture's Harbor is not there: %v", err)
			}
			jobservice = *d.Spec.Replicas
			return ctx
		}).
		Assess("Harbor's health API reports every part healthy, by name", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			if err := kube.Retry(ctx, 5*time.Minute, func() error { return allHealthy(ctx, cs) }); err != nil {
				t.Fatal(err)
			}
			return ctx
		}).
		Assess("control: with the job service scaled to nothing it is reported unhealthy, then healthy again", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			scaleJobservice(ctx, t, cfg, 0)
			err := kube.Retry(ctx, 3*time.Minute, func() error {
				h, err := harborHealth(ctx, cs)
				if err != nil {
					return err
				}
				if h["jobservice"] == "healthy" {
					return fmt.Errorf("the job service is still reported healthy with no replica")
				}
				return nil
			})
			scaleJobservice(ctx, t, cfg, jobservice)
			if err != nil {
				t.Fatal(err)
			}
			if err := kube.Retry(ctx, 5*time.Minute, func() error { return allHealthy(ctx, cs) }); err != nil {
				t.Fatalf("after the job service came back: %v", err)
			}
			return ctx
		}).Feature()
	testenv.Test(t, f)
}
