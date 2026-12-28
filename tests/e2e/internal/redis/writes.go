package redis

// The lost-write checker (plan C.3, "Failover and chaos"; Jepsen's idea): a
// writer logs every SET the server acknowledged, the checker reads the keys
// back after the faults, and every acknowledged key that is gone is a lost
// write. Pure functions over the writer's log, so they are unit-tested
// (writes_test.go) against a log with a missing key and a complete one:
// without that, a zero from the checker would prove nothing (plan check 6).

import (
	"bufio"
	"fmt"
	"sort"
	"strconv"
	"strings"
	"time"
)

// Ack is one write the server acknowledged: the writer's sequence number and
// when its log line was written (the container runtime's timestamp).
type Ack struct {
	Seq int
	At  time.Time
}

// ParseAcks reads a writer's log, as the API returns it with timestamps
// ("<RFC3339Nano> ack <n>" per acknowledged write; "err" lines and anything
// else are not acknowledgements and are skipped). A malformed ack line is an
// error: a checker that cannot read its log must fail, not count zero.
func ParseAcks(log string) ([]Ack, error) {
	var acks []Ack
	sc := bufio.NewScanner(strings.NewReader(log))
	sc.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	for sc.Scan() {
		f := strings.Fields(sc.Text())
		if len(f) < 2 || f[1] != "ack" {
			continue
		}
		if len(f) != 3 {
			return nil, fmt.Errorf("malformed ack line %q", sc.Text())
		}
		at, err := time.Parse(time.RFC3339Nano, f[0])
		if err != nil {
			return nil, fmt.Errorf("ack line %q: %v", sc.Text(), err)
		}
		n, err := strconv.Atoi(f[2])
		if err != nil || n < 1 {
			return nil, fmt.Errorf("ack line %q: bad sequence number", sc.Text())
		}
		acks = append(acks, Ack{Seq: n, At: at})
	}
	return acks, sc.Err()
}

// Lost is every acknowledged write whose key is not in present, in sequence
// order.
func Lost(acks []Ack, present map[int]bool) []Ack {
	var lost []Ack
	for _, a := range acks {
		if !present[a.Seq] {
			lost = append(lost, a)
		}
	}
	sort.Slice(lost, func(i, j int) bool { return lost[i].Seq < lost[j].Seq })
	return lost
}

// Window is a span of time in which a lost write is within the bound.
type Window struct{ From, To time.Time }

// OutsideBound is every lost write acknowledged in none of the windows.
func OutsideBound(lost []Ack, windows []Window) []Ack {
	var out []Ack
	for _, a := range lost {
		in := false
		for _, w := range windows {
			if !a.At.Before(w.From) && !a.At.After(w.To) {
				in = true
				break
			}
		}
		if !in {
			out = append(out, a)
		}
	}
	return out
}

// FaultWindow is the bound the chart's README states for a write the master
// acknowledged without WAIT: it may be lost only if it was acknowledged from
// one second before the fault until min-replicas-max-lag plus two seconds
// after it (the master refuses writes once no replica has acknowledged
// within min-replicas-max-lag seconds, and replicas acknowledge every second).
func FaultWindow(fault time.Time, maxLag time.Duration) Window {
	return Window{From: fault.Add(-time.Second), To: fault.Add(maxLag + 2*time.Second)}
}

// MaxGap is the longest time between two acknowledged writes in a row, and
// when it began: how long the writer could not write.
func MaxGap(acks []Ack) (time.Duration, time.Time) {
	s := append([]Ack(nil), acks...)
	sort.Slice(s, func(i, j int) bool { return s[i].At.Before(s[j].At) })
	var gap time.Duration
	var at time.Time
	for i := 1; i < len(s); i++ {
		if d := s[i].At.Sub(s[i-1].At); d > gap {
			gap, at = d, s[i-1].At
		}
	}
	return gap, at
}

// Seqs reads the sequence numbers back from keys "<prefix>:<n>" (one per
// line, as redis-cli --scan prints them). Any other line is an error.
func Seqs(keys, prefix string) (map[int]bool, error) {
	out := map[int]bool{}
	for _, k := range strings.Fields(keys) {
		rest, ok := strings.CutPrefix(k, prefix+":")
		n, err := strconv.Atoi(rest)
		if !ok || err != nil {
			return nil, fmt.Errorf("key %q is not %s:<n>", k, prefix)
		}
		out[n] = true
	}
	return out, nil
}
