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

// A partition holds only when the master has no replica and no client but the
// writer and its own local admin connections (SA-10995: replicas that
// connected again before the policy applied kept replicating through it).
func TestPeersOfAPartitionedMaster(t *testing.T) {
	const writer = "10.244.0.7"
	held := "role:master\r\nconnected_slaves:0\r\n"
	alone := "id=3 addr=10.244.0.7:51234 laddr=10.244.1.4:6379 fd=8 name= age=0\n" +
		"id=4 addr=127.0.0.1:40000 laddr=127.0.0.1:6379 fd=9 name= age=0\n" +
		"id=5 addr=[::1]:40002 laddr=[::1]:6379 fd=10 name= age=0\n"
	if p := Peers(held, alone, writer); len(p) != 0 {
		t.Errorf("only the writer and local clients: want no peer, got %v", p)
	}
	if p := Peers("role:master\r\nconnected_slaves:1\r\nslave0:ip=10.244.2.5,port=6379,state=online\r\n", alone, writer); len(p) != 1 || p[0] != "connected_slaves:1" {
		t.Errorf("a connected replica: want it named, got %v", p)
	}
	sentinel := alone + "id=6 addr=10.244.3.9:39000 laddr=10.244.1.4:6379 fd=11 name=sentinel-1-cmd age=1\n"
	if p := Peers(held, sentinel, writer); len(p) != 1 || p[0] != "addr=10.244.3.9:39000" {
		t.Errorf("a Sentinel still connected: want it named, got %v", p)
	}
}
