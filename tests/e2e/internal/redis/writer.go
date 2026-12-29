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
// WAIT=<k> above 0 a write counts as acknowledged only when WAIT <k> says k
// replicas have it. On any other answer it logs "err", asks Sentinel for the
// master again, and goes on. It stops when /tmp/stop exists.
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
  ok=""
  if [ "$WAIT" -gt 0 ]; then
    out=$(printf 'SET %s %s\nWAIT %s 1000\n' "$PREFIX:$n" "$n" "$WAIT" | cli -h "$m" 2>&1 | tr '\n' ' ')
    set -- $out
    if [ "$#" = 2 ] && [ "$1" = OK ]; then case "$2" in *[!0-9]*) ;; *) [ "$2" -lt "$WAIT" ] || ok=1 ;; esac; fi
  else
    out=$(cli -h "$m" SET "$PREFIX:$n" "$n" 2>&1 | tr '\n' ' ')
    [ "$out" != "OK " ] || ok=1
  fi
  if [ -n "$ok" ]; then echo "ack $n"; else echo "err $n $m $out" | head -c 300; echo; m=""; sleep 0.2; fi
done
echo stopped
exec sleep 86400
`

// The writers, one container each: "all" counts a write once every replica
// has it (WAIT <replicas>), "one" once one replica has (WAIT 1), "nowait"
// on the master's OK. Each writes its own prefix.
var writers = []struct{ name, key string }{{"all", "a"}, {"one", "o"}, {"nowait", "n"}}

// Writer is the writer pod.
type Writer struct {
	rel *Release
	Run string
}

// WriterPod is the pod's name.
const WriterPod = "e2e-writer"

// StartWriter starts the writer pod on the control-plane node (so no drain
// or partition of a worker touches it), labelled as a client the chart's
// NetworkPolicy admits, and waits until every container has acknowledged a
// write.
func (rel *Release) StartWriter(ctx context.Context, image string) (*Writer, error) {
	w := &Writer{rel: rel, Run: fmt.Sprintf("%d", time.Now().Unix())}
	env := func(wait int, prefix string) []corev1.EnvVar {
		e := []corev1.EnvVar{
			{Name: "WAIT", Value: fmt.Sprint(wait)},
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
	waits := map[string]int{"all": rel.Redis - 1, "one": 1, "nowait": 0}
	var containers []corev1.Container
	var volumes []corev1.Volume
	for _, wr := range writers {
		containers = append(containers, corev1.Container{
			Name: wr.name, Image: image, Command: []string{"sh", "-c", writerScript},
			Env: env(waits[wr.name], w.Prefix(wr.name)), SecurityContext: sc,
			VolumeMounts: []corev1.VolumeMount{{Name: "tmp-" + wr.name, MountPath: "/tmp"}},
		})
		volumes = append(volumes, corev1.Volume{Name: "tmp-" + wr.name, VolumeSource: corev1.VolumeSource{EmptyDir: &corev1.EmptyDirVolumeSource{}}})
	}
	pod := &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: WriterPod, Namespace: rel.NS,
			Labels: map[string]string{Name + "-client": "true", "e2e-writer": "true"}},
		Spec: corev1.PodSpec{
			AutomountServiceAccountToken: ptr.To(false),
			NodeSelector:                 map[string]string{"node-role.kubernetes.io/control-plane": ""},
			Tolerations:                  []corev1.Toleration{{Key: "node-role.kubernetes.io/control-plane", Operator: corev1.TolerationOpExists, Effect: corev1.TaintEffectNoSchedule}},
			SecurityContext:              &corev1.PodSecurityContext{RunAsNonRoot: ptr.To(true), SeccompProfile: &corev1.SeccompProfile{Type: corev1.SeccompProfileTypeRuntimeDefault}},
			Containers:                   containers,
			Volumes:                      volumes,
		},
	}
	if err := rel.R.Create(ctx, pod); err != nil {
		return nil, err
	}
	err := kube.Retry(ctx, 3*time.Minute, func() error {
		for _, wr := range writers {
			l, err := Logs(ctx, rel.R, rel.NS, WriterPod, wr.name)
			if err != nil {
				return err
			}
			if !strings.Contains(l, " ack ") {
				return fmt.Errorf("writer %s has no acknowledged write yet: %s", wr.name, tail(l))
			}
		}
		return nil
	})
	return w, err
}

// Prefix is a writer's key prefix.
func (w *Writer) Prefix(name string) string {
	for _, wr := range writers {
		if wr.name == name {
			return wr.key + ":" + w.Run
		}
	}
	panic("no writer " + name)
}

// Stop stops the writers and returns each one's acknowledged writes.
func (w *Writer) Stop(ctx context.Context) (map[string][]Ack, error) {
	for _, wr := range writers {
		if _, err := kube.Exec(ctx, w.rel.R, w.rel.NS, WriterPod, wr.name, "sh", "-c", "touch /tmp/stop"); err != nil {
			return nil, err
		}
	}
	logs := map[string]string{}
	err := kube.Retry(ctx, time.Minute, func() error {
		for _, wr := range writers {
			l, err := Logs(ctx, w.rel.R, w.rel.NS, WriterPod, wr.name)
			if err != nil {
				return err
			}
			if !strings.Contains(l, " stopped") {
				return fmt.Errorf("writer %s has not stopped", wr.name)
			}
			logs[wr.name] = l
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	acks := map[string][]Ack{}
	for n, l := range logs {
		if acks[n], err = ParseAcks(l); err != nil {
			return nil, fmt.Errorf("writer %s: %v", n, err)
		}
	}
	return acks, nil
}

// Check stops the writers and checks every acknowledged write against the
// master's keys (the chart README's bound):
//   - "all": a write every replica acknowledged (WAIT <replicas>) is never
//     lost;
//   - "nowait": a write only the master acknowledged is lost only within a
//     fault's window (FaultWindow), and the writer is never without a
//     master for longer than the bound;
//   - "one" (WAIT 1) is measured and logged, not gated: with two replicas
//     Sentinel may promote the one that did not acknowledge (run
//     52286564729, 2026-12-28: about a second of such writes lost in the
//     partition and in the upgrade).
func (w *Writer) Check(ctx context.Context, t *testing.T, windows []Window) {
	t.Helper()
	acks, err := w.Stop(ctx)
	if err != nil {
		t.Fatalf("stopping the writers: %v", err)
	}
	m, err := w.rel.Settled(ctx, w.rel.Bound)
	if err != nil {
		t.Fatalf("no settled master to read the writes back from: %v (%s)", err, w.rel.Describe(ctx))
	}
	for _, wr := range writers {
		a := acks[wr.name]
		if len(a) == 0 {
			t.Fatalf("writer %s: no acknowledged write at all", wr.name)
		}
		keys, err := w.rel.Keys(ctx, m, w.Prefix(wr.name))
		if err != nil {
			t.Fatalf("reading back %s: %v", w.Prefix(wr.name), err)
		}
		present, err := Seqs(keys, w.Prefix(wr.name))
		if err != nil {
			t.Fatal(err)
		}
		lost := Lost(a, present)
		gap, at := MaxGap(a)
		t.Logf("writer %s: lost %d of %d acknowledged writes; longest gap without an acknowledged write %v from %s",
			wr.name, len(lost), len(a), gap.Round(time.Millisecond), at.Format(time.RFC3339Nano))
		switch wr.name {
		case "all":
			if len(lost) > 0 {
				t.Errorf("%d writes every replica acknowledged are lost, the first %v", len(lost), lost[0])
			}
		case "nowait":
			if out := OutsideBound(lost, windows); len(out) > 0 {
				t.Errorf("%d lost writes were acknowledged outside the bound (from 1 s before a fault to min-replicas-max-lag + 2 s after it, %v), the first %v", len(out), windows, out[0])
			}
			if gap > w.rel.Bound {
				t.Errorf("the writer could not write for %v from %s, longer than the bound %v", gap, at.Format(time.RFC3339Nano), w.rel.Bound)
			}
		}
	}
}

func tail(s string) string {
	if len(s) > 400 {
		return s[len(s)-400:]
	}
	return s
}
