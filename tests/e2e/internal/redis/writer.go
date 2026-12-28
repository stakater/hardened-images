package redis

import (
	"context"
	"fmt"
	"strings"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/utils/ptr"

	"github.com/stakater/hardened-images/tests/e2e/internal/kube"
)

// writerScript is each writer container: a Sentinel-aware client (or, with
// no Sentinel, one of the client Service) that writes <prefix>:<n> for n =
// 1, 2, ... and logs "ack <n>" for each write the server acknowledged. With
// WAIT=1 a write counts as acknowledged only when WAIT 1 says a replica has
// it. On any other answer it logs "err", asks Sentinel for the master again,
// and goes on. It stops when /tmp/stop exists.
const writerScript = `
n=0; m=""
cli() { redis-cli -t 2 --no-auth-warning --user app "$@"; }
while [ ! -e /tmp/stop ]; do
  if [ -z "$m" ]; then
    if [ -n "$SENTINEL" ]; then
      m=$(cli -h "$SENTINEL" -p 26379 SENTINEL get-master-addr-by-name "$SET" 2>/dev/null | head -n 1)
    else
      m=$MASTER
    fi
    [ -n "$m" ] || { sleep 0.2; continue; }
  fi
  n=$((n + 1))
  if [ "$WAIT" = 1 ]; then
    out=$(printf 'SET %s %s\nWAIT 1 1000\n' "$PREFIX:$n" "$n" | cli -h "$m" 2>&1 | tr '\n' ' ')
    case "$out" in "OK "[1-9]*) ok=1 ;; *) ok="" ;; esac
  else
    out=$(cli -h "$m" SET "$PREFIX:$n" "$n" 2>&1 | tr '\n' ' ')
    case "$out" in "OK ") ok=1 ;; *) ok="" ;; esac
  fi
  if [ -n "$ok" ]; then echo "ack $n"; else echo "err $n $m $out" | head -c 300; echo; m=""; sleep 0.2; fi
done
echo stopped
exec sleep 86400
`

// Writer is the writer pod: container "wait" writes w:<run>:<n> and counts
// a write only once a replica has it (WAIT 1); container "nowait" writes
// n:<run>:<n> and counts the master's OK.
type Writer struct {
	rel *Release
	Run string
}

// WriterPod is the pod's name.
const WriterPod = "e2e-writer"

// StartWriter starts the writer pod on the control-plane node (so no drain
// or partition of a worker touches it), labelled as a client the chart's
// NetworkPolicy admits, and waits until both containers have acknowledged a
// write.
func (rel *Release) StartWriter(ctx context.Context, image string) (*Writer, error) {
	w := &Writer{rel: rel, Run: fmt.Sprintf("%d", time.Now().Unix())}
	env := func(wait, prefix string) []corev1.EnvVar {
		e := []corev1.EnvVar{
			{Name: "WAIT", Value: wait},
			{Name: "PREFIX", Value: prefix},
			{Name: "SET", Value: rel.Set},
			{Name: "MASTER", Value: Name},
			{Name: "REDISCLI_HISTFILE", Value: "/dev/null"},
			{Name: "REDISCLI_AUTH", ValueFrom: &corev1.EnvVarSource{SecretKeyRef: &corev1.SecretKeySelector{
				LocalObjectReference: corev1.LocalObjectReference{Name: UsersSecret}, Key: "app"}}},
		}
		if rel.Sentinels > 0 {
			e = append(e, corev1.EnvVar{Name: "SENTINEL", Value: Name + "-sentinel"})
		}
		return e
	}
	sc := &corev1.SecurityContext{
		AllowPrivilegeEscalation: ptr.To(false), ReadOnlyRootFilesystem: ptr.To(true), RunAsNonRoot: ptr.To(true),
		Capabilities: &corev1.Capabilities{Drop: []corev1.Capability{"ALL"}},
	}
	container := func(name, wait, prefix string) corev1.Container {
		return corev1.Container{
			Name: name, Image: image, Command: []string{"sh", "-c", writerScript},
			Env: env(wait, prefix), SecurityContext: sc,
			VolumeMounts: []corev1.VolumeMount{{Name: "tmp-" + name, MountPath: "/tmp"}},
		}
	}
	pod := &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: WriterPod, Namespace: rel.NS,
			Labels: map[string]string{Name + "-client": "true", "e2e-writer": "true"}},
		Spec: corev1.PodSpec{
			AutomountServiceAccountToken: ptr.To(false),
			NodeSelector:                 map[string]string{"node-role.kubernetes.io/control-plane": ""},
			Tolerations:                  []corev1.Toleration{{Key: "node-role.kubernetes.io/control-plane", Operator: corev1.TolerationOpExists, Effect: corev1.TaintEffectNoSchedule}},
			SecurityContext:              &corev1.PodSecurityContext{RunAsNonRoot: ptr.To(true), SeccompProfile: &corev1.SeccompProfile{Type: corev1.SeccompProfileTypeRuntimeDefault}},
			Containers:                   []corev1.Container{container("wait", "1", w.Prefix(true)), container("nowait", "0", w.Prefix(false))},
			Volumes: []corev1.Volume{
				{Name: "tmp-wait", VolumeSource: corev1.VolumeSource{EmptyDir: &corev1.EmptyDirVolumeSource{}}},
				{Name: "tmp-nowait", VolumeSource: corev1.VolumeSource{EmptyDir: &corev1.EmptyDirVolumeSource{}}},
			},
		},
	}
	if err := rel.R.Create(ctx, pod); err != nil {
		return nil, err
	}
	err := kube.Retry(ctx, 3*time.Minute, func() error {
		for _, c := range []string{"wait", "nowait"} {
			l, err := Logs(ctx, rel.R, rel.NS, WriterPod, c)
			if err != nil {
				return err
			}
			if !strings.Contains(l, " ack ") {
				return fmt.Errorf("writer %s has no acknowledged write yet: %s", c, tail(l))
			}
		}
		return nil
	})
	return w, err
}

// Prefix is the key prefix of the WAIT writer, or the other one.
func (w *Writer) Prefix(wait bool) string {
	if wait {
		return "w:" + w.Run
	}
	return "n:" + w.Run
}

// Stop stops both writers and returns their acknowledged writes.
func (w *Writer) Stop(ctx context.Context) (waited, plain []Ack, err error) {
	for _, c := range []string{"wait", "nowait"} {
		if _, err := kube.Exec(ctx, w.rel.R, w.rel.NS, WriterPod, c, "sh", "-c", "touch /tmp/stop"); err != nil {
			return nil, nil, err
		}
	}
	var logs [2]string
	err = kube.Retry(ctx, time.Minute, func() error {
		for i, c := range []string{"wait", "nowait"} {
			l, err := Logs(ctx, w.rel.R, w.rel.NS, WriterPod, c)
			if err != nil {
				return err
			}
			if !strings.Contains(l, " stopped") {
				return fmt.Errorf("writer %s has not stopped", c)
			}
			logs[i] = l
		}
		return nil
	})
	if err != nil {
		return nil, nil, err
	}
	if waited, err = ParseAcks(logs[0]); err != nil {
		return nil, nil, err
	}
	plain, err = ParseAcks(logs[1])
	return waited, plain, err
}

// Check stops the writers and checks every acknowledged write against the
// master's keys: a write acknowledged with WAIT 1 is never lost; one
// acknowledged without it may be lost only within a fault's window
// window (FaultWindow, the chart README's bound); no gap without a write
// acknowledged by a replica is longer than the bound. It logs the counts
// for the run's report.
func (w *Writer) Check(ctx context.Context, t *testing.T, windows []Window) {
	t.Helper()
	waited, plain, err := w.Stop(ctx)
	if err != nil {
		t.Fatalf("stopping the writers: %v", err)
	}
	m, err := w.rel.Settled(ctx, w.rel.Bound)
	if err != nil {
		t.Fatalf("no settled master to read the writes back from: %v (%s)", err, w.rel.Describe(ctx))
	}
	for _, c := range []struct {
		wait bool
		acks []Ack
	}{{true, waited}, {false, plain}} {
		if len(c.acks) == 0 {
			t.Fatalf("writer %s: no acknowledged write at all", w.Prefix(c.wait))
		}
		keys, err := w.rel.Keys(ctx, m, w.Prefix(c.wait))
		if err != nil {
			t.Fatalf("reading back %s: %v", w.Prefix(c.wait), err)
		}
		present, err := Seqs(keys, w.Prefix(c.wait))
		if err != nil {
			t.Fatal(err)
		}
		lost := Lost(c.acks, present)
		gap, at := MaxGap(c.acks)
		t.Logf("lost acknowledged writes, %s (WAIT 1 %v): %d of %d; longest gap without a write %v from %s",
			w.Prefix(c.wait), c.wait, len(lost), len(c.acks), gap.Round(time.Millisecond), at.Format(time.RFC3339Nano))
		if c.wait && len(lost) > 0 {
			t.Errorf("%d writes acknowledged by a replica (WAIT 1) are lost, the first %v", len(lost), lost[0])
		}
		if out := OutsideBound(lost, windows); !c.wait && len(out) > 0 {
			t.Errorf("%d lost writes were acknowledged outside the bound (from 1 s before a fault to min-replicas-max-lag + 2 s after it, %v), the first %v", len(out), windows, out[0])
		}
		if c.wait && gap > w.rel.Bound {
			t.Errorf("the writer could not write for %v from %s, longer than the bound %v", gap, at.Format(time.RFC3339Nano), w.rel.Bound)
		}
	}
}

func tail(s string) string {
	if len(s) > 400 {
		return s[len(s)-400:]
	}
	return s
}
