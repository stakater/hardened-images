package approved

import "testing"

// The newest approved digest is the one whose highest tag is highest by
// version and release number, as scripts/approved.sh newest picks it.
func TestNewest(t *testing.T) {
	cases := []struct {
		name string
		dmap map[string][]string
		want string
	}{
		{"one digest", map[string][]string{"sha256:a": {"v1.0.0-1"}}, "sha256:a"},
		{"a later release", map[string][]string{"sha256:a": {"v1.30.2-1"}, "sha256:b": {"v1.30.2-3"}}, "sha256:b"},
		{"-10 after -9", map[string][]string{"sha256:a": {"v1.2.0-10"}, "sha256:b": {"v1.2.0-9"}}, "sha256:a"},
		{"a later version", map[string][]string{"sha256:a": {"v1.9.0-4"}, "sha256:b": {"v1.10.0-1"}}, "sha256:b"},
		{"the highest of several tags counts", map[string][]string{"sha256:a": {"v1.0.0-1", "v1.0.0-7"}, "sha256:b": {"v1.0.0-5"}}, "sha256:a"},
	}
	for _, c := range cases {
		if got := newest(c.dmap); got != c.want {
			t.Errorf("%s: newest = %q, want %q", c.name, got, c.want)
		}
	}
}
