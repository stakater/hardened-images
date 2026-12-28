package redis

import (
	"testing"
	"time"
)

// The checker's self-test (plan C.3 check 6): fed a log with a missing
// acknowledged key it reports it; fed a complete one it reports none.
func TestLostWrites(t *testing.T) {
	log := "2026-12-28T10:00:00.100000000Z ack 1\n" +
		"2026-12-28T10:00:00.200000000Z err 2 redis-0 NOREPLICAS\n" +
		"2026-12-28T10:00:00.300000000Z ack 3\n" +
		"2026-12-28T10:00:05.300000000Z ack 4\n" +
		"2026-12-28T10:00:05.400000000Z stopped\n"
	acks, err := ParseAcks(log)
	if err != nil {
		t.Fatal(err)
	}
	if len(acks) != 3 {
		t.Fatalf("parsed %d acks, want 3 (an err line is not one): %v", len(acks), acks)
	}
	cases := []struct {
		name    string
		keys    string
		wantSeq []int
	}{
		{"complete: every acknowledged key is there", "w:1\nw:2\nw:3\nw:4\n", nil},
		{"an unacknowledged key may be missing", "w:1\nw:3\nw:4\n", nil},
		{"a missing acknowledged key is reported", "w:1\nw:4\n", []int{3}},
		{"everything missing", "", []int{1, 3, 4}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			present, err := Seqs(c.keys, "w")
			if err != nil {
				t.Fatal(err)
			}
			lost := Lost(acks, present)
			if len(lost) != len(c.wantSeq) {
				t.Fatalf("lost %v, want %v", lost, c.wantSeq)
			}
			for i, a := range lost {
				if a.Seq != c.wantSeq[i] {
					t.Fatalf("lost %v, want %v", lost, c.wantSeq)
				}
			}
		})
	}
}

func TestParseAcksRefusesAMalformedLine(t *testing.T) {
	for _, log := range []string{
		"2026-12-28T10:00:00Z ack\n",
		"2026-12-28T10:00:00Z ack x\n",
		"yesterday ack 1\n",
	} {
		if _, err := ParseAcks(log); err == nil {
			t.Errorf("%q: parsed, want an error", log)
		}
	}
}

func TestSeqsRefusesAForeignKey(t *testing.T) {
	if _, err := Seqs("w:1\nother:2\n", "w"); err == nil {
		t.Fatal("a key of another prefix was accepted")
	}
}

func TestBound(t *testing.T) {
	fault := time.Date(2026, 12, 28, 10, 0, 0, 0, time.UTC)
	w := []Window{FaultWindow(fault, 10*time.Second)}
	at := func(d time.Duration) Ack { return Ack{Seq: 1, At: fault.Add(d)} }
	cases := []struct {
		name string
		ack  Ack
		out  bool
	}{
		{"just before the fault", at(-500 * time.Millisecond), false},
		{"while the master still takes writes", at(11 * time.Second), false},
		{"long before the fault", at(-5 * time.Second), true},
		{"after the master must refuse writes", at(13 * time.Second), true},
	}
	for _, c := range cases {
		if got := len(OutsideBound([]Ack{c.ack}, w)) == 1; got != c.out {
			t.Errorf("%s: outside the bound %v, want %v", c.name, got, c.out)
		}
	}
	gap, _ := MaxGap([]Ack{at(0), at(time.Second), at(31 * time.Second), at(32 * time.Second)})
	if gap != 30*time.Second {
		t.Errorf("MaxGap %v, want 30s", gap)
	}
}
