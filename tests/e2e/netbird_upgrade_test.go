package e2e

// SCO's NetBird management upgrade (story T.2, SA-9846; Jira SA-9828).
// SCO runs management 0.75.0 (SCO's netbird chart,
// 1.0.29) with its data in PostgreSQL through CloudNativePG; the factory
// builds 0.84.0. This runs upstream's 0.75.0 the way SCO wires its store
// (NETBIRD_STORE_ENGINE=postgres, the DSN from the CloudNativePG app secret's
// "uri"), sets the instance up, then moves the same Deployment, same database
// and data volume, to the factory's build (the digest on the approved list)
// and requires: it comes up and migrates 0.75.0's schema without losing a
// table, and the instance does not ask to be set up again.
// Control: a new instance asks to be set up.
//
// Not covered yet, and why: NetBird writes its account and user rows to
// PostgreSQL only on the first authenticated login, and the embedded identity
// provider used here allows no scripted login (no password grant, seen in
// v0.75.0's idp code). Next: log in through an OpenID provider that does,
// such as the factory's Dex, as SCO logs in through Keycloak.

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/util/intstr"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"
	"k8s.io/utils/ptr"
	"sigs.k8s.io/e2e-framework/klient/k8s"
	"sigs.k8s.io/e2e-framework/klient/k8s/resources"
	"sigs.k8s.io/e2e-framework/pkg/envconf"
	"sigs.k8s.io/e2e-framework/pkg/features"

	"github.com/stakater/hardened-images/tests/e2e/internal/approved"
	"github.com/stakater/hardened-images/tests/e2e/internal/cnpg"
	"github.com/stakater/hardened-images/tests/e2e/internal/kube"
)

const (
	netbirdNS = "netbird-upgrade"
	// What SCO runs today, pinned by digest (docker.io, 2026-12-03).
	netbirdUpstream = "docker.io/netbirdio/management:0.75.0@sha256:0d84ca5892c01f466d5f9af03606780485d27d37859c9668524b92656617fca0"
)

func TestNetBirdManagementUpgradeOnPostgreSQL(t *testing.T) {
	factoryImage, err := approved.Image("netbird-management")
	if err != nil {
		t.Fatal(err)
	}
	pgImage := os.Getenv("POSTGRESQL_IMAGE")
	if pgImage == "" {
		t.Fatal("POSTGRESQL_IMAGE must be set (tools.env)")
	}
	mgmt := &appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{Name: "management", Namespace: netbirdNS}}

	f := features.New("SCO's NetBird management: upstream 0.75.0 to the factory's 0.84.0, on PostgreSQL").
		Setup(func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			r := cfg.Client().Resources()
			if err := cnpg.Install(ctx, r); err != nil {
				t.Fatalf("installing CloudNativePG: %v", err)
			}
			if err := r.Create(ctx, kube.RestrictedNamespace(netbirdNS)); err != nil {
				t.Fatal(err)
			}
			if err := cnpg.Create(ctx, r, cnpg.Cluster("netbird-postgres", netbirdNS, pgImage, 1, "netbird", "netbird"), 6*time.Minute); err != nil {
				t.Fatalf("NetBird's PostgreSQL did not become healthy: %v", err)
			}
			for _, o := range netbirdObjects(netbirdNS, netbirdUpstream, netbirdEmbeddedConfig()) {
				if err := r.Create(ctx, o); err != nil {
					t.Fatalf("creating %T: %v", o, err)
				}
			}
			if err := kube.WaitFor(r, mgmt, 5*time.Minute, kube.RolledOut); err != nil {
				t.Fatalf("upstream's 0.75.0 did not come up on PostgreSQL: %v", err)
			}
			return ctx
		}).
		Assess("control: a new instance asks to be set up", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			if got := netbirdSetupRequired(ctx, t, cfg); got != true {
				t.Fatalf("a new instance reports setup_required=%v, expected true", got)
			}
			return ctx
		}).
		Assess("on 0.75.0, its schema is in PostgreSQL and the instance is set up", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			tables := netbirdTables(ctx, t, cfg.Client().Resources())
			if !contains(tables, "accounts") || !contains(tables, "users") || !contains(tables, "peers") {
				t.Fatalf("0.75.0 did not create NetBird's schema in PostgreSQL; tables: %v", tables)
			}
			body := []byte(`{"email":"owner@e2e.invalid","password":"E2e-test-only-1!","name":"E2E Owner"}`)
			if _, err := netbirdAPI(ctx, cfg).Post().AbsPath(netbirdProxy("/api/setup")).Body(body).DoRaw(ctx); err != nil {
				t.Fatalf("setting the instance up was refused: %v", err)
			}
			if got := netbirdSetupRequired(ctx, t, cfg); got != false {
				t.Fatalf("after setup the instance reports setup_required=%v, expected false", got)
			}
			return context.WithValue(ctx, tablesKey{}, tables)
		}).
		Assess("moved to the factory's build, it comes up on the same data, and the user is still there", func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			r := cfg.Client().Resources()
			if err := r.Get(ctx, mgmt.Name, mgmt.Namespace, mgmt); err != nil {
				t.Fatal(err)
			}
			mgmt.Spec.Template.Spec.Containers[0].Image = factoryImage
			if err := r.Update(ctx, mgmt); err != nil {
				t.Fatal(err)
			}
			if err := kube.WaitFor(r, mgmt, 6*time.Minute, kube.RolledOut); err != nil {
				t.Fatalf("the factory's 0.84.0 did not come up on 0.75.0's data: %v", err)
			}
			before, _ := ctx.Value(tablesKey{}).([]string)
			after := netbirdTables(ctx, t, r)
			for _, tbl := range before {
				if !contains(after, tbl) {
					t.Fatalf("the upgrade lost table %q (before: %d tables, after: %d)", tbl, len(before), len(after))
				}
			}
			t.Logf("schema: %d tables on 0.75.0, %d after the move to the factory's 0.84.0", len(before), len(after))
			if got := netbirdSetupRequired(ctx, t, cfg); got != false {
				t.Fatalf("after the upgrade the instance reports setup_required=%v: it lost its first user", got)
			}
			return ctx
		}).
		Teardown(func(ctx context.Context, t *testing.T, cfg *envconf.Config) context.Context {
			_ = cfg.Client().Resources().Delete(ctx, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: netbirdNS}})
			return ctx
		}).Feature()

	testenv.Test(t, f)
}

// netbirdEmbeddedConfig: NetBird's configuration with its embedded identity
// provider, so no identity server is needed.
func netbirdEmbeddedConfig() map[string]interface{} {
	return netbirdConfig(map[string]interface{}{
		"EmbeddedIdP": map[string]interface{}{"Enabled": true, "Issuer": "http://127.0.0.1:8080/oauth2", "DashboardRedirectURIs": []string{"http://127.0.0.1/nb-auth"}},
	})
}

// netbirdConfig: what every test's NetBird configuration shares (store in
// PostgreSQL, signal and relay that do not exist), plus extra.
func netbirdConfig(extra map[string]interface{}) map[string]interface{} {
	c := map[string]interface{}{
		"Stuns":                  []interface{}{},
		"Relay":                  map[string]interface{}{"Addresses": []string{"rel://relay.e2e.invalid:8443"}, "CredentialsTTL": "24h", "Secret": "e2e-test-only"},
		"Signal":                 map[string]interface{}{"Proto": "http", "URI": "signal.e2e.invalid:10000"},
		"Datadir":                "/var/lib/netbird",
		"DataStoreEncryptionKey": "ZTJlLXRlc3Qtb25seS1lbmNyeXB0aW9uLWtleS0zMmI=",
		"StoreConfig":            map[string]interface{}{"Engine": "postgres"},
	}
	for k, v := range extra {
		c[k] = v
	}
	return c
}

// netbirdObjects: the configuration, a data volume, a Service and one
// Deployment, under restricted pod security, wired to PostgreSQL as SCO's
// chart does (the DSN from the CloudNativePG app secret netbird-postgres-app).
func netbirdObjects(ns, image string, cfg map[string]interface{}) []k8s.Object {
	config, _ := json.Marshal(cfg)
	uid := int64(1000680000)
	return []k8s.Object{
		&corev1.Secret{ObjectMeta: metav1.ObjectMeta{Name: "management-config", Namespace: ns},
			Data: map[string][]byte{"management.json": config}},
		&corev1.PersistentVolumeClaim{ObjectMeta: metav1.ObjectMeta{Name: "management-data", Namespace: ns},
			Spec: corev1.PersistentVolumeClaimSpec{AccessModes: []corev1.PersistentVolumeAccessMode{corev1.ReadWriteOnce},
				Resources: corev1.VolumeResourceRequirements{Requests: corev1.ResourceList{corev1.ResourceStorage: resource.MustParse("1Gi")}}}},
		&corev1.Service{ObjectMeta: metav1.ObjectMeta{Name: "management", Namespace: ns},
			Spec: corev1.ServiceSpec{Selector: map[string]string{"app": "management"},
				Ports: []corev1.ServicePort{{Port: 8080, TargetPort: intstr.FromInt32(8080)}}}},
		&appsv1.Deployment{
			ObjectMeta: metav1.ObjectMeta{Name: "management", Namespace: ns},
			Spec: appsv1.DeploymentSpec{
				Replicas: ptr.To(int32(1)),
				Strategy: appsv1.DeploymentStrategy{Type: appsv1.RecreateDeploymentStrategyType},
				Selector: &metav1.LabelSelector{MatchLabels: map[string]string{"app": "management"}},
				Template: corev1.PodTemplateSpec{
					ObjectMeta: metav1.ObjectMeta{Labels: map[string]string{"app": "management"}},
					Spec: corev1.PodSpec{
						AutomountServiceAccountToken: ptr.To(false),
						SecurityContext: &corev1.PodSecurityContext{RunAsNonRoot: ptr.To(true), RunAsUser: &uid, RunAsGroup: ptr.To(int64(0)),
							FSGroup: ptr.To(int64(0)), SeccompProfile: &corev1.SeccompProfile{Type: corev1.SeccompProfileTypeRuntimeDefault}},
						Containers: []corev1.Container{{
							Name: "management", Image: image, ImagePullPolicy: corev1.PullIfNotPresent,
							Args: []string{"--port", "8080", "--log-file", "console", "--config", "/etc/netbird/management.json",
								"--datadir", "/var/lib/netbird", "--disable-anonymous-metrics"},
							Env: []corev1.EnvVar{
								{Name: "NB_DISABLE_GEOLOCATION", Value: "true"},
								{Name: "NETBIRD_STORE_ENGINE", Value: "postgres"},
								{Name: "NETBIRD_STORE_ENGINE_POSTGRES_DSN", ValueFrom: &corev1.EnvVarSource{SecretKeyRef: &corev1.SecretKeySelector{
									LocalObjectReference: corev1.LocalObjectReference{Name: "netbird-postgres-app"}, Key: "uri"}}},
							},
							Ports: []corev1.ContainerPort{{ContainerPort: 8080}},
							SecurityContext: &corev1.SecurityContext{AllowPrivilegeEscalation: ptr.To(false), ReadOnlyRootFilesystem: ptr.To(true),
								Capabilities: &corev1.Capabilities{Drop: []corev1.Capability{"ALL"}}},
							ReadinessProbe: &corev1.Probe{ProbeHandler: corev1.ProbeHandler{HTTPGet: &corev1.HTTPGetAction{
								Path: "/api/instance", Port: intstr.FromInt32(8080)}}, PeriodSeconds: 3, FailureThreshold: 60},
							VolumeMounts: []corev1.VolumeMount{{Name: "config", MountPath: "/etc/netbird", ReadOnly: true},
								{Name: "data", MountPath: "/var/lib/netbird"}},
						}},
						Volumes: []corev1.Volume{
							{Name: "config", VolumeSource: corev1.VolumeSource{Secret: &corev1.SecretVolumeSource{SecretName: "management-config"}}},
							{Name: "data", VolumeSource: corev1.VolumeSource{PersistentVolumeClaim: &corev1.PersistentVolumeClaimVolumeSource{ClaimName: "management-data"}}},
						},
					},
				},
			},
		},
	}
}

type tablesKey struct{}

// netbirdTables lists the tables in NetBird's PostgreSQL database.
func netbirdTables(ctx context.Context, t *testing.T, r *resources.Resources) []string {
	t.Helper()
	p, err := cnpg.Primary(ctx, r, "netbird-postgres", netbirdNS)
	if err != nil {
		t.Fatal(err)
	}
	out, err := cnpg.SQL(ctx, r, netbirdNS, p, "netbird",
		"select table_name from information_schema.tables where table_schema = 'public' order by 1")
	if err != nil {
		t.Fatalf("reading NetBird's schema from PostgreSQL: %v", err)
	}
	return strings.Fields(out)
}

func contains(list []string, s string) bool {
	for _, v := range list {
		if v == s {
			return true
		}
	}
	return false
}

func netbirdAPI(_ context.Context, cfg *envconf.Config) rest.Interface {
	return kubernetes.NewForConfigOrDie(cfg.Client().RESTConfig()).CoreV1().RESTClient()
}

func netbirdProxy(path string) string {
	return fmt.Sprintf("/api/v1/namespaces/%s/services/management:8080/proxy%s", netbirdNS, path)
}

func netbirdSetupRequired(ctx context.Context, t *testing.T, cfg *envconf.Config) interface{} {
	t.Helper()
	raw, err := netbirdAPI(ctx, cfg).Get().AbsPath(netbirdProxy("/api/instance")).DoRaw(ctx)
	if err != nil {
		t.Fatalf("/api/instance: %v", err)
	}
	var v struct {
		SetupRequired bool `json:"setup_required"`
	}
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatalf("/api/instance answered %q: %v", raw, err)
	}
	return v.SetupRequired
}
