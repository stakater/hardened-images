// Package redis holds what the nightly suite of charts/redis shares (story
// C.3 step 5, plan docs/planning/c3-redis-chart.md, "Failover and chaos",
// "Durability", "Upgrade"): installing a release from the chart's render,
// asking its pods and Sentinels who is master, a writer that logs every
// acknowledged write, and the faults (a forced delete, a drain, a partition).
//
// The render is the chart's defaults (architecture sentinel) plus the users
// Secret the test makes, rendered by scripts/e2e.sh with the pinned Helm into
// REDIS_RENDER_DIR/<namespace>.yaml; E2E_REDIS_VALUES adds a values file, only
// to show a scenario fails against a broken setup (the red runs).
package redis

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	policyv1 "k8s.io/api/policy/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
	"k8s.io/utils/ptr"
	"sigs.k8s.io/e2e-framework/klient/decoder"
	"sigs.k8s.io/e2e-framework/klient/k8s"
	"sigs.k8s.io/e2e-framework/klient/k8s/resources"

	"github.com/stakater/hardened-images/tests/e2e/internal/kube"
)

// Name is the release name the render uses; the chart's fullname is the same.
const Name = "redis"

// UsersSecret is the Secret the test makes and the render names
// (auth.existingSecret), so a second render keeps the same passwords.
const UsersSecret = "e2e-redis-users"

// Release is one install of the chart in its own namespace.
type Release struct {
	R  *resources.Resources
	NS string
	// From the render: Redis pods, Sentinels (0 without Sentinel) and the
	// master set's name.
	Redis, Sentinels int
	Set              string
	// Bound is how soon exactly one master must be back after a fault:
	// down-after-milliseconds + failover-timeout + 10 s (plan C.3). MaxLag is
	// the master's min-replicas-max-lag.
	Bound, MaxLag time.Duration
	render        string
}

// Render is the path of the namespace's render, which must exist: a test
// with nothing to install fails, it does not skip.
func Render(ns string) (string, error) {
	dir := os.Getenv("REDIS_RENDER_DIR")
	if dir == "" {
		return "", fmt.Errorf("REDIS_RENDER_DIR must name the chart's renders (scripts/e2e.sh)")
	}
	p := filepath.Join(dir, ns+".yaml")
	if _, err := os.Stat(p); err != nil {
		return "", fmt.Errorf("no render for namespace %s: %v", ns, err)
	}
	return p, nil
}

// Install makes the namespace (restricted pod security) and the users
// Secret, creates every object of the render with each container on image,
// and waits until exactly one master is settled.
func Install(ctx context.Context, r *resources.Resources, ns, image string) (*Release, error) {
	render, err := Render(ns)
	if err != nil {
		return nil, err
	}
	if err := r.Create(ctx, kube.RestrictedNamespace(ns)); err != nil {
		return nil, err
	}
	sec := &corev1.Secret{ObjectMeta: metav1.ObjectMeta{Name: UsersSecret, Namespace: ns}, StringData: map[string]string{}}
	for _, u := range []string{"admin", "app", "probe", "replication", "sentinel"} {
		b := make([]byte, 16)
		if _, err := rand.Read(b); err != nil {
			return nil, err
		}
		sec.StringData[u] = hex.EncodeToString(b)
	}
	if err := r.Create(ctx, sec); err != nil {
		return nil, err
	}
	objs, err := decodeRender(ctx, render, ns)
	if err != nil {
		return nil, err
	}
	rel := &Release{R: r, NS: ns, render: render}
	for _, o := range objs {
		if s, ok := o.(*appsv1.StatefulSet); ok {
			setImage(&s.Spec.Template.Spec, image)
			n := int(ptr.Deref(s.Spec.Replicas, 1))
			if s.Name == Name+"-sentinel" {
				rel.Sentinels = n
				if err := rel.readSentinel(s); err != nil {
					return nil, err
				}
			} else if s.Name == Name {
				rel.Redis = n
			}
		}
		if c, ok := o.(*corev1.ConfigMap); ok && c.Name == Name {
			rel.readLag(c.Data["redis.conf"])
		}
		if err := r.Create(ctx, o); err != nil {
			return nil, fmt.Errorf("creating %s %s: %v", o.GetObjectKind().GroupVersionKind().Kind, o.GetName(), err)
		}
	}
	if rel.Redis == 0 {
		return nil, fmt.Errorf("the render %s has no StatefulSet %s", render, Name)
	}
	if rel.Bound == 0 {
		// No Sentinel (a red run): the chart's defaults, 10 s + 30 s + 10 s.
		rel.Bound = 50 * time.Second
	}
	if _, err := rel.Settled(ctx, 8*time.Minute); err != nil {
		return nil, fmt.Errorf("the release did not settle: %v", err)
	}
	return rel, nil
}

func decodeRender(ctx context.Context, path, ns string) ([]k8s.Object, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return decoder.DecodeAll(ctx, f, decoder.MutateNamespace(ns))
}

func setImage(s *corev1.PodSpec, image string) {
	for i := range s.InitContainers {
		s.InitContainers[i].Image = image
	}
	for i := range s.Containers {
		s.Containers[i].Image = image
	}
}

var lagRE = regexp.MustCompile(`(?m)^\s*min-replicas-max-lag\s+(\d+)\s*$`)

func (rel *Release) readLag(conf string) {
	rel.MaxLag = 10 * time.Second
	if m := lagRE.FindStringSubmatch(conf); m != nil {
		n, _ := strconv.Atoi(m[1])
		rel.MaxLag = time.Duration(n) * time.Second
	}
}

func (rel *Release) readSentinel(s *appsv1.StatefulSet) error {
	var down, fo int
	for _, c := range s.Spec.Template.Spec.InitContainers {
		if c.Name != "sentinel-config" {
			continue
		}
		for _, e := range c.Env {
			switch e.Name {
			case "DOWN_AFTER":
				down, _ = strconv.Atoi(e.Value)
			case "FAILOVER_TIMEOUT":
				fo, _ = strconv.Atoi(e.Value)
			case "MASTER_SET":
				rel.Set = e.Value
			}
		}
	}
	if down == 0 || fo == 0 {
		return fmt.Errorf("could not read down-after-milliseconds and failover-timeout from %s", s.Name)
	}
	rel.Bound = time.Duration(down+fo)*time.Millisecond + 10*time.Second
	if rel.Set == "" {
		rel.Set = "mymaster"
	}
	return nil
}

// Pod is the name of Redis pod i.
func Pod(i int) string { return fmt.Sprintf("%s-%d", Name, i) }

// Pods are the Redis pods' names.
func (rel *Release) Pods() []string {
	p := make([]string, rel.Redis)
	for i := range p {
		p[i] = Pod(i)
	}
	return p
}

// cli runs redis-cli in a pod's container as a user, the password read there
// from the users Secret the chart mounts at /etc/redis/users.
func (rel *Release) cli(ctx context.Context, pod, container string, port int, user string, args ...string) (string, error) {
	cmd := append([]string{"sh", "-c",
		`p=$1; u=$2; shift 2; REDISCLI_AUTH=$(cat "/etc/redis/users/$u") exec redis-cli -t 5 --no-auth-warning -p "$p" --user "$u" "$@"`,
		"cli", strconv.Itoa(port), user}, args...)
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	return kube.Exec(ctx, rel.R, rel.NS, pod, container, cmd...)
}

// Admin runs a command as admin on a Redis pod.
func (rel *Release) Admin(ctx context.Context, pod string, args ...string) (string, error) {
	return rel.cli(ctx, pod, "redis", 6379, "admin", args...)
}

// Role is what a Redis pod says it is: master, slave, or "" when it does not
// answer.
func (rel *Release) Role(ctx context.Context, pod string) string {
	out, err := rel.Admin(ctx, pod, "ROLE")
	if err != nil {
		return ""
	}
	return strings.SplitN(out, "\n", 2)[0]
}

// MasterBy is the Redis pod Sentinel n names as master ("" if it does not
// answer).
func (rel *Release) MasterBy(ctx context.Context, n int) string {
	out, err := rel.cli(ctx, fmt.Sprintf("%s-sentinel-%d", Name, n), "sentinel", 26379, "admin",
		"SENTINEL", "get-master-addr-by-name", rel.Set)
	if err != nil || out == "" {
		return ""
	}
	return strings.SplitN(strings.SplitN(out, "\n", 2)[0], ".", 2)[0]
}

// OneMaster is the master when exactly one Redis pod reports master, every
// Sentinel names it and every other pod is its replica with the link up;
// otherwise an error that says what is wrong.
func (rel *Release) OneMaster(ctx context.Context) (string, error) {
	var masters []string
	roles := map[string]string{}
	for _, p := range rel.Pods() {
		roles[p] = rel.Role(ctx, p)
		if roles[p] == "master" {
			masters = append(masters, p)
		}
	}
	if len(masters) != 1 {
		return "", fmt.Errorf("%d masters (roles %v)", len(masters), roles)
	}
	m := masters[0]
	for n := 0; n < rel.Sentinels; n++ {
		if got := rel.MasterBy(ctx, n); got != m {
			return "", fmt.Errorf("sentinel %d names %q, the master is %s", n, got, m)
		}
	}
	for _, p := range rel.Pods() {
		if p == m {
			continue
		}
		info, err := rel.Admin(ctx, p, "INFO", "replication")
		if err != nil || !strings.Contains(strings.ReplaceAll(info, "\r", ""), "master_link_status:up") {
			return "", fmt.Errorf("%s is not a replica with its link up (role %q)", p, roles[p])
		}
	}
	return m, nil
}

// Settled waits until OneMaster holds and returns the master.
func (rel *Release) Settled(ctx context.Context, timeout time.Duration) (string, error) {
	var m string
	err := kube.Retry(ctx, timeout, func() error {
		var err error
		m, err = rel.OneMaster(ctx)
		return err
	})
	return m, err
}

// MasterOtherThan waits until exactly one master is settled and it is not
// old: the fault moved the master.
func (rel *Release) MasterOtherThan(ctx context.Context, old string, timeout time.Duration) (string, error) {
	var m string
	err := kube.Retry(ctx, timeout, func() error {
		var err error
		if m, err = rel.OneMaster(ctx); err != nil {
			return err
		}
		if m == old {
			return fmt.Errorf("%s is still master", old)
		}
		return nil
	})
	return m, err
}

// PodNode is the node a pod runs on, and its UID.
func (rel *Release) PodNode(ctx context.Context, pod string) (string, string, error) {
	p := &corev1.Pod{}
	if err := rel.R.Get(ctx, pod, rel.NS, p); err != nil {
		return "", "", err
	}
	return p.Spec.NodeName, string(p.UID), nil
}

// ForceDelete deletes a pod with no grace period, as a crash would.
func (rel *Release) ForceDelete(ctx context.Context, pod string) error {
	return rel.R.Delete(ctx, &corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: pod, Namespace: rel.NS}},
		resources.WithGracePeriod(0))
}

// Back waits until a pod with a UID other than uid is Ready.
func (rel *Release) Back(ctx context.Context, pod, uid string, timeout time.Duration) error {
	return kube.Retry(ctx, timeout, func() error {
		p := &corev1.Pod{}
		if err := rel.R.Get(ctx, pod, rel.NS, p); err != nil {
			return err
		}
		if string(p.UID) == uid {
			return fmt.Errorf("%s is still the old pod", pod)
		}
		for _, c := range p.Status.Conditions {
			if c.Type == corev1.PodReady && c.Status == corev1.ConditionTrue {
				return nil
			}
		}
		return fmt.Errorf("%s is not Ready", pod)
	})
}

// Drain cordons a node and evicts the release's pods on it (kubectl drain's
// eviction, which honours the PodDisruptionBudgets: a refused eviction is
// retried). Only the release's pods: the writer runs on the control plane.
func (rel *Release) Drain(ctx context.Context, node string, timeout time.Duration) error {
	if err := rel.cordon(ctx, node, true); err != nil {
		return err
	}
	cs, err := kubernetes.NewForConfig(rel.R.GetConfig())
	if err != nil {
		return err
	}
	pods := &corev1.PodList{}
	if err := rel.R.WithNamespace(rel.NS).List(ctx, pods,
		resources.WithLabelSelector("app.kubernetes.io/instance="+Name),
		resources.WithFieldSelector("spec.nodeName="+node)); err != nil {
		return err
	}
	for _, p := range pods.Items {
		ev := &policyv1.Eviction{ObjectMeta: metav1.ObjectMeta{Name: p.Name, Namespace: rel.NS}}
		if err := kube.Retry(ctx, timeout, func() error {
			err := cs.CoreV1().Pods(rel.NS).EvictV1(ctx, ev)
			if apierrors.IsNotFound(err) {
				return nil
			}
			return err
		}); err != nil {
			return fmt.Errorf("evicting %s: %v", p.Name, err)
		}
	}
	return nil
}

// Uncordon lets pods schedule on the node again.
func (rel *Release) Uncordon(ctx context.Context, node string) error {
	return rel.cordon(ctx, node, false)
}

func (rel *Release) cordon(ctx context.Context, node string, on bool) error {
	return kube.Retry(ctx, time.Minute, func() error {
		n := &corev1.Node{}
		if err := rel.R.Get(ctx, node, "", n); err != nil {
			return err
		}
		n.Spec.Unschedulable = on
		return rel.R.Update(ctx, n)
	})
}

// Partition cuts the master off from the Sentinels and the replicas while
// the writer still reaches it: the chart's NetworkPolicy for the Redis pods
// is removed (policies add up, so its "the release's own pods" would let
// them in), one that admits only the writer is put on the master, and the
// master's connections are closed so that every peer must connect again
// (a policy applies to new connections). Heal undoes it.
//
// A policy takes effect when the network plugin has programmed it, not when
// the API server stores it, and a connection opened before that is never
// checked again. The first version closed the connections at once: the
// replicas connected again before the policy applied, replication went on
// through the "partition", and the old master acknowledged writes until the
// failover reconfigured its replicas (run 52289513189, SA-10995: the writer
// that waits for every replica still got answers 12 s after the fault). So
// the connections are closed again until the master, two seconds later, has
// no replica and no client but the writer and its own local ones; it fails
// if that does not hold within a minute. It returns when the partition took
// effect, the time of the last close: the fault's time for the bound.
func (rel *Release) Partition(ctx context.Context, master string) (time.Time, error) {
	if err := rel.R.Delete(ctx, &networkingv1.NetworkPolicy{ObjectMeta: metav1.ObjectMeta{Name: Name, Namespace: rel.NS}}); err != nil && !apierrors.IsNotFound(err) {
		return time.Time{}, err
	}
	np := &networkingv1.NetworkPolicy{
		ObjectMeta: metav1.ObjectMeta{Name: "e2e-partition", Namespace: rel.NS},
		Spec: networkingv1.NetworkPolicySpec{
			PodSelector: metav1.LabelSelector{MatchLabels: map[string]string{"statefulset.kubernetes.io/pod-name": master}},
			PolicyTypes: []networkingv1.PolicyType{networkingv1.PolicyTypeIngress},
			Ingress: []networkingv1.NetworkPolicyIngressRule{{
				From: []networkingv1.NetworkPolicyPeer{{PodSelector: &metav1.LabelSelector{MatchLabels: map[string]string{"e2e-writer": "true"}}}},
			}},
		},
	}
	if err := rel.R.Create(ctx, np); err != nil {
		return time.Time{}, err
	}
	writer := &corev1.Pod{}
	if err := rel.R.Get(ctx, WriterPod, rel.NS, writer); err != nil {
		return time.Time{}, fmt.Errorf("reading the writer pod: %v", err)
	}
	deadline := time.Now().Add(time.Minute)
	for round := 1; ; round++ {
		at := time.Now()
		for _, t := range []string{"replica", "pubsub", "normal"} {
			if _, err := rel.Admin(ctx, master, "CLIENT", "KILL", "TYPE", t); err != nil {
				return time.Time{}, fmt.Errorf("closing the master's %s connections: %v", t, err)
			}
		}
		time.Sleep(2 * time.Second)
		info, err1 := rel.Admin(ctx, master, "INFO", "replication")
		clients, err2 := rel.Admin(ctx, master, "CLIENT", "LIST")
		if err1 == nil && err2 == nil {
			peers := Peers(info, clients, writer.Status.PodIP)
			if len(peers) == 0 {
				fmt.Printf("partition of %s took effect in round %d\n", master, round)
				return at, nil
			}
			if time.Now().After(deadline) {
				return time.Time{}, fmt.Errorf("the partition of %s did not take effect within a minute: still connected %v", master, peers)
			}
		} else if time.Now().After(deadline) {
			return time.Time{}, fmt.Errorf("reading the master's connections: %v %v", err1, err2)
		}
	}
}

// Peers is what still reaches a partitioned master: its connected replicas
// (INFO replication) and every client (CLIENT LIST) whose address is not the
// writer's pod or the master itself (127.0.0.1, ::1: the admin commands run
// in its pod). Empty when the partition holds.
func Peers(info, clients, writerIP string) []string {
	var peers []string
	for _, l := range strings.Split(info, "\n") {
		l = strings.TrimSpace(l)
		if strings.HasPrefix(l, "connected_slaves:") && l != "connected_slaves:0" {
			peers = append(peers, l)
		}
	}
	for _, l := range strings.Split(clients, "\n") {
		for _, f := range strings.Fields(l) {
			if !strings.HasPrefix(f, "addr=") {
				continue
			}
			a := strings.TrimPrefix(f, "addr=")
			if i := strings.LastIndex(a, ":"); i > 0 {
				a = a[:i]
			}
			a = strings.Trim(a, "[]")
			if a != writerIP && a != "127.0.0.1" && a != "::1" {
				peers = append(peers, f)
			}
		}
	}
	return peers
}

// Heal removes the partition and puts the chart's NetworkPolicy back, as the
// render has it.
func (rel *Release) Heal(ctx context.Context) error {
	if err := rel.R.Delete(ctx, &networkingv1.NetworkPolicy{ObjectMeta: metav1.ObjectMeta{Name: "e2e-partition", Namespace: rel.NS}}); err != nil && !apierrors.IsNotFound(err) {
		return err
	}
	objs, err := decodeRender(ctx, rel.render, rel.NS)
	if err != nil {
		return err
	}
	for _, o := range objs {
		if np, ok := o.(*networkingv1.NetworkPolicy); ok && np.Name == Name {
			return rel.R.Create(ctx, np)
		}
	}
	return fmt.Errorf("the render has no NetworkPolicy %s", Name)
}

// SetImage moves both StatefulSets to image, as helm upgrade with a new
// image.digest does, and waits until every pod runs it and is Ready.
func (rel *Release) SetImage(ctx context.Context, image string, timeout time.Duration) error {
	names := []string{Name}
	if rel.Sentinels > 0 {
		names = append(names, Name+"-sentinel")
	}
	for _, n := range names {
		s := &appsv1.StatefulSet{}
		if err := kube.Retry(ctx, time.Minute, func() error {
			if err := rel.R.Get(ctx, n, rel.NS, s); err != nil {
				return err
			}
			setImage(&s.Spec.Template.Spec, image)
			return rel.R.Update(ctx, s)
		}); err != nil {
			return err
		}
	}
	for _, n := range names {
		s := &appsv1.StatefulSet{ObjectMeta: metav1.ObjectMeta{Name: n, Namespace: rel.NS}}
		if err := kube.WaitFor(rel.R, s, timeout, func(o k8s.Object) bool {
			st := o.(*appsv1.StatefulSet)
			want := ptr.Deref(st.Spec.Replicas, 1)
			return st.Status.ObservedGeneration >= st.Generation && st.Status.UpdateRevision == st.Status.CurrentRevision &&
				st.Status.UpdatedReplicas == want && st.Status.ReadyReplicas == want
		}); err != nil {
			return fmt.Errorf("%s did not roll out to %s: %v", n, image, err)
		}
	}
	return nil
}

// Images is the image of each Redis and Sentinel pod's main container.
func (rel *Release) Images(ctx context.Context) (map[string]string, error) {
	pods := &corev1.PodList{}
	if err := rel.R.WithNamespace(rel.NS).List(ctx, pods, resources.WithLabelSelector("app.kubernetes.io/instance="+Name)); err != nil {
		return nil, err
	}
	out := map[string]string{}
	for _, p := range pods.Items {
		out[p.Name] = p.Spec.Containers[0].Image
	}
	return out, nil
}

// Scale sets a StatefulSet's replicas and waits until that many are Ready
// (for 0, until its pods are gone).
func (rel *Release) Scale(ctx context.Context, name string, n int32, timeout time.Duration) error {
	s := &appsv1.StatefulSet{}
	if err := kube.Retry(ctx, time.Minute, func() error {
		if err := rel.R.Get(ctx, name, rel.NS, s); err != nil {
			return err
		}
		s.Spec.Replicas = ptr.To(n)
		return rel.R.Update(ctx, s)
	}); err != nil {
		return err
	}
	return kube.Retry(ctx, timeout, func() error {
		pods := &corev1.PodList{}
		if err := rel.R.WithNamespace(rel.NS).List(ctx, pods, resources.WithLabelSelector(labelsOf(s))); err != nil {
			return err
		}
		ready := 0
		for _, p := range pods.Items {
			for _, c := range p.Status.Conditions {
				if c.Type == corev1.PodReady && c.Status == corev1.ConditionTrue {
					ready++
				}
			}
		}
		if (n == 0 && len(pods.Items) == 0) || (n > 0 && ready == int(n) && len(pods.Items) == int(n)) {
			return nil
		}
		return fmt.Errorf("%s: %d pods, %d Ready, want %d", name, len(pods.Items), ready, n)
	})
}

func labelsOf(s *appsv1.StatefulSet) string {
	var l []string
	for k, v := range s.Spec.Selector.MatchLabels {
		l = append(l, k+"="+v)
	}
	return strings.Join(l, ",")
}

// Restart rolls a StatefulSet's pods, as kubectl rollout restart does, and
// waits until it has rolled out.
func (rel *Release) Restart(ctx context.Context, name string, timeout time.Duration) error {
	s := &appsv1.StatefulSet{}
	if err := kube.Retry(ctx, time.Minute, func() error {
		if err := rel.R.Get(ctx, name, rel.NS, s); err != nil {
			return err
		}
		if s.Spec.Template.Annotations == nil {
			s.Spec.Template.Annotations = map[string]string{}
		}
		s.Spec.Template.Annotations["e2e.stakater.com/restartedAt"] = time.Now().UTC().Format(time.RFC3339Nano)
		return rel.R.Update(ctx, s)
	}); err != nil {
		return err
	}
	return kube.WaitFor(rel.R, s, timeout, func(o k8s.Object) bool {
		st := o.(*appsv1.StatefulSet)
		want := ptr.Deref(st.Spec.Replicas, 1)
		return st.Status.ObservedGeneration >= st.Generation && st.Status.UpdateRevision == st.Status.CurrentRevision &&
			st.Status.UpdatedReplicas == want && st.Status.ReadyReplicas == want
	})
}

// PVCs is the UID of each of the release's PersistentVolumeClaims.
func (rel *Release) PVCs(ctx context.Context) (map[string]string, error) {
	l := &corev1.PersistentVolumeClaimList{}
	if err := rel.R.WithNamespace(rel.NS).List(ctx, l); err != nil {
		return nil, err
	}
	out := map[string]string{}
	for _, c := range l.Items {
		out[c.Name] = string(c.UID)
	}
	return out, nil
}

// Keys lists the keys with a prefix on a pod (redis-cli --scan), one per line.
func (rel *Release) Keys(ctx context.Context, pod, prefix string) (string, error) {
	cmd := []string{"sh", "-c",
		`REDISCLI_AUTH=$(cat /etc/redis/users/admin) exec redis-cli -t 30 --no-auth-warning --user admin --scan --count 1000 --pattern "$1:*"`,
		"keys", prefix}
	ctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	defer cancel()
	return kube.Exec(ctx, rel.R, rel.NS, pod, "redis", cmd...)
}

// Describe is what a failing test prints about the release: each pod's role
// and each Sentinel's master.
func (rel *Release) Describe(ctx context.Context) string {
	var b bytes.Buffer
	for _, p := range rel.Pods() {
		fmt.Fprintf(&b, "%s: %q; ", p, rel.Role(ctx, p))
	}
	for n := 0; n < rel.Sentinels; n++ {
		fmt.Fprintf(&b, "sentinel %d: %q; ", n, rel.MasterBy(ctx, n))
	}
	return b.String()
}

// Logs is a container's log with the runtime's timestamps.
func Logs(ctx context.Context, r *resources.Resources, ns, pod, container string) (string, error) {
	cs, err := kubernetes.NewForConfig(r.GetConfig())
	if err != nil {
		return "", err
	}
	s, err := cs.CoreV1().Pods(ns).GetLogs(pod, &corev1.PodLogOptions{Container: container, Timestamps: true}).Stream(ctx)
	if err != nil {
		return "", err
	}
	defer s.Close()
	b, err := io.ReadAll(s)
	return string(b), err
}

// NewMasterWithout waits until a pod other than old reports master, it is
// the only one besides old that does, and a majority of the Sentinels name
// it and none another: the master moved while old cannot be asked or still
// thinks it is master (a partition). With no Sentinel nothing moves it, and
// this times out.
func (rel *Release) NewMasterWithout(ctx context.Context, old string, timeout time.Duration) (string, error) {
	var m string
	err := kube.Retry(ctx, timeout, func() error {
		var masters []string
		for _, p := range rel.Pods() {
			if p != old && rel.Role(ctx, p) == "master" {
				masters = append(masters, p)
			}
		}
		if len(masters) != 1 {
			return fmt.Errorf("%d masters besides %s (%s)", len(masters), old, rel.Describe(ctx))
		}
		m = masters[0]
		// A Sentinel on a drained node may not answer; a majority must, and
		// every one that answers must name m.
		agree := 0
		for n := 0; n < rel.Sentinels; n++ {
			got := rel.MasterBy(ctx, n)
			if got == "" {
				continue
			}
			if got != m {
				return fmt.Errorf("sentinel %d names %q, the new master is %s", n, got, m)
			}
			agree++
		}
		if rel.Sentinels > 0 && agree <= rel.Sentinels/2 {
			return fmt.Errorf("only %d of %d Sentinels name the new master %s", agree, rel.Sentinels, m)
		}
		return nil
	})
	return m, err
}

// Fill writes <prefix>:1 .. <prefix>:n on the master (value n) and waits
// until every replica has them (WAIT).
func (rel *Release) Fill(ctx context.Context, master, prefix string, n int) error {
	cmd := []string{"sh", "-c",
		`export REDISCLI_AUTH=$(cat /etc/redis/users/admin)
i=0; while [ "$i" -lt "$2" ]; do i=$((i + 1)); echo "SET $1:$i $i"; done | redis-cli --no-auth-warning --user admin --pipe >/dev/null &&
redis-cli --no-auth-warning --user admin WAIT "$3" 10000`,
		"fill", prefix, strconv.Itoa(n), strconv.Itoa(rel.Redis - 1)}
	ctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	defer cancel()
	out, err := kube.Exec(ctx, rel.R, rel.NS, master, "redis", cmd...)
	if err != nil {
		return err
	}
	if out != strconv.Itoa(rel.Redis-1) {
		return fmt.Errorf("WAIT: %q of %d replicas have the writes", out, rel.Redis-1)
	}
	return nil
}
