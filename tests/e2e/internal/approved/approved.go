// Package approved reads the factory's approved list (ADR-011), so payload and
// upgrade tests run the images products may ship, not tags of their choosing.
package approved

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"

	"sigs.k8s.io/yaml"
)

type list struct {
	Images []struct {
		Name       string              `json:"name"`
		Repository string              `json:"repository"`
		Dmap       map[string][]string `json:"dmap"`
	} `json:"images"`
}

// Image returns the named entry's repository at its newest approved digest
// ("repo@sha256:..."): the one whose highest tag is highest by version and
// release number, as scripts/approved.sh newest picks it. Each publish adds a
// digest, so an entry approves several, and a test runs the newest.
//
// E2E_IMAGE_<NAME> (upper case, dashes as underscores) overrides it. That is
// only for showing a test fails against a broken image (ADR-010 decision 10).
func Image(name string) (string, error) {
	if v := os.Getenv("E2E_IMAGE_" + strings.ToUpper(strings.ReplaceAll(name, "-", "_"))); v != "" {
		return v, nil
	}
	_, here, _, _ := runtime.Caller(0)
	raw, err := os.ReadFile(filepath.Join(filepath.Dir(here), "..", "..", "..", "..", "approved", "images.yaml"))
	if err != nil {
		return "", err
	}
	var l list
	if err := yaml.Unmarshal(raw, &l); err != nil {
		return "", err
	}
	for _, e := range l.Images {
		if e.Name != name {
			continue
		}
		d := newest(e.Dmap)
		if d == "" {
			return "", fmt.Errorf("%s approves no digest", name)
		}
		return e.Repository + "@" + d, nil
	}
	return "", fmt.Errorf("%s is not on the approved list", name)
}

// newest returns the digest whose highest tag is highest in version order
// (numbers compared as numbers), or "" for an empty map.
func newest(dmap map[string][]string) string {
	best, bestTag := "", ""
	digests := make([]string, 0, len(dmap))
	for d := range dmap {
		digests = append(digests, d)
	}
	sort.Strings(digests) // a tie goes the same way every run
	for _, d := range digests {
		for _, tag := range dmap[d] {
			if best == "" || versionLess(bestTag, tag) {
				best, bestTag = d, tag
			}
		}
	}
	return best
}

// versionLess orders tags as sort -V does for ours ("v1.30.2-3"): runs of
// digits compare as numbers, anything else byte by byte.
func versionLess(a, b string) bool {
	for a != "" && b != "" {
		ra, rb := run(a), run(b)
		if isDigit(ra[0]) && isDigit(rb[0]) {
			na, nb := strings.TrimLeft(ra, "0"), strings.TrimLeft(rb, "0")
			if len(na) != len(nb) {
				return len(na) < len(nb)
			}
			if na != nb {
				return na < nb
			}
		} else if ra != rb {
			return ra < rb
		}
		a, b = a[len(ra):], b[len(rb):]
	}
	return len(a) < len(b)
}

// run is the leading run of digits, or of non-digits, of a non-empty string.
func run(s string) string {
	i := 1
	for i < len(s) && isDigit(s[i]) == isDigit(s[0]) {
		i++
	}
	return s[:i]
}

func isDigit(c byte) bool { return c >= '0' && c <= '9' }
