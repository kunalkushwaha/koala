package publicsuffix

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	upstream "golang.org/x/net/publicsuffix"
)

// rule is one node of the copied table, with its full name.
type rule struct {
	name      string
	kind      uint32 // nodeTypeNormal, nodeTypeException or nodeTypeParentOnly
	wildcard  bool
	hasChilds bool
}

// walk lists every node of the table, depth first.
func walk(t *testing.T) []rule {
	t.Helper()
	var out []rule
	var visit func(lo, hi uint32, parent string)
	visit = func(lo, hi uint32, parent string) {
		for f := lo; f < hi; f++ {
			name := nodeLabel(f)
			if parent != "" {
				name += "." + parent
			}
			u := uint32(nodes.get(f) >> (nodesBitsTextOffset + nodesBitsTextLength))
			u >>= nodesBitsICANN
			u = children.get(u & (1<<nodesBitsChildren - 1))
			clo := u & (1<<childrenBitsLo - 1)
			u >>= childrenBitsLo
			chi := u & (1<<childrenBitsHi - 1)
			u >>= childrenBitsHi
			kind := u & (1<<childrenBitsNodeType - 1)
			u >>= childrenBitsNodeType
			out = append(out, rule{name, kind, u&1 != 0, clo < chi})
			visit(clo, chi, name)
		}
	}
	visit(0, numTLD, "")
	if len(out) < 5000 {
		t.Fatalf("the table walk found %d nodes; expected the full list", len(out))
	}
	return out
}

// The copy answers exactly as golang.org/x/net/publicsuffix does: for every
// name in the list, a name under it, and a sample of other names.
func TestMatchesUpstream(t *testing.T) {
	if Version() != upstreamVersion(t) {
		t.Fatalf("copied table %q, upstream %q: copy table.go and data/ again", Version(), upstreamVersion(t))
	}
	names := []string{"pypi.org", "files.pythonhosted.org", "co.uk", "amazon.co.uk", "github.io",
		"user.github.io", "cromulent", "a.cromulent", "www.ck", "foo.ck", "a.b.foo.ck", "xn--fiqs8s",
		"a.xn--fiqs8s", "s3.amazonaws.com", "x.s3.amazonaws.com", "1.2.3.4", "example.com"}
	for _, node := range walk(t) {
		names = append(names, node.name, "koala."+node.name, "a.b."+node.name)
	}
	for _, name := range names {
		gotSuffix, gotICANN := PublicSuffix(name)
		wantSuffix, wantICANN := upstream.PublicSuffix(name)
		if gotSuffix != wantSuffix || gotICANN != wantICANN {
			t.Fatalf("PublicSuffix(%q) = %q %v, upstream %q %v", name, gotSuffix, gotICANN, wantSuffix, wantICANN)
		}
	}
}

func upstreamVersion(t *testing.T) string {
	t.Helper()
	// upstream.List's String() is the table's version.
	s, ok := upstream.List.(interface{ String() string })
	if !ok {
		t.Fatal("upstream List has no String")
	}
	return s.String()
}

// HasRuleBelow agrees with a plain scan of every rule in the table.
func TestHasRuleBelowMatchesAScan(t *testing.T) {
	all := walk(t)
	var rules []string // every rule name; "*.x" for a wildcard
	for _, node := range all {
		if node.kind != nodeTypeParentOnly {
			rules = append(rules, node.name)
		}
		if node.wildcard {
			rules = append(rules, "*."+node.name)
		}
	}
	below := func(domain string) bool {
		for _, r := range rules {
			if strings.HasSuffix(r, "."+domain) {
				return true
			}
		}
		return false
	}
	candidates := map[string]bool{"pypi.org": true, "example.com": true, "cromulent": true, "a.cromulent": true}
	for i, node := range all {
		if i%7 == 0 || node.wildcard || node.kind == nodeTypeException {
			candidates[node.name] = true
			candidates["koala."+node.name] = true
		}
	}
	for name := range candidates {
		if got, want := HasRuleBelow(name), below(name); got != want {
			t.Errorf("HasRuleBelow(%q) = %v, the scan says %v", name, got, want)
		}
	}
}

func TestKnownNames(t *testing.T) {
	for _, tc := range []struct {
		name         string
		suffix       bool // the name is itself a public suffix
		ruleBelow    bool
		wantedSuffix string
	}{
		{"co.uk", true, true, "co.uk"},                  // private rules below it
		{"github.io", true, false, "github.io"},         // private section
		{"amazonaws.com", false, true, "com"},           // s3.amazonaws.com and others below
		{"pypi.org", false, false, "org"},               // a host, nothing below
		{"pythonhosted.org", false, false, "org"},       // files.pythonhosted.org is a host
		{"xn--fiqs8s", true, false, "xn--fiqs8s"},       // 中国
		{"xn--55qx5d.cn", true, false, "xn--55qx5d.cn"}, // 公司.cn
		{"example.xn--fiqs8s", false, false, "xn--fiqs8s"},
	} {
		suffix, _ := PublicSuffix(tc.name)
		if (suffix == tc.name) != tc.suffix || suffix != tc.wantedSuffix {
			t.Errorf("PublicSuffix(%q) = %q", tc.name, suffix)
		}
		if got := HasRuleBelow(tc.name); got != tc.ruleBelow {
			t.Errorf("HasRuleBelow(%q) = %v, want %v", tc.name, got, tc.ruleBelow)
		}
	}
}

// W19B F1: testdata/agreement.json is the fixture the Swift copy
// (Sources/KoalaSystem/PublicSuffixList.swift) is checked against too, so
// the manager and koala-net refuse the same grants. KOALA_PSL_FIXTURE=write
// regenerates it from this copy.
type agreement struct {
	Name         string `json:"name"`
	Suffix       string `json:"suffix"`
	HasRuleBelow bool   `json:"hasRuleBelow"`
}

func TestAgreementFixture(t *testing.T) {
	path := filepath.Join("testdata", "agreement.json")
	if os.Getenv("KOALA_PSL_FIXTURE") == "write" {
		names := []string{"pypi.org", "files.pythonhosted.org", "co.uk", "example.co.uk", "github.io",
			"user.github.io", "githubusercontent.com", "amazonaws.com", "s3.amazonaws.com",
			"bucket.s3.amazonaws.com", "xn--55qx5d.cn", "example.xn--55qx5d.cn", "xn--fiqs8s",
			"example.xn--fiqs8s", "foo.ck", "www.ck", "a.b.foo.ck", "cromulent", "a.cromulent", "example.com"}
		for i, node := range walk(t) {
			if i%10 == 0 || node.wildcard || node.kind == nodeTypeException {
				names = append(names, node.name, "koala."+node.name)
			}
		}
		var out []agreement
		seen := map[string]bool{}
		for _, name := range names {
			if seen[name] {
				continue
			}
			seen[name] = true
			suffix, _ := PublicSuffix(name)
			out = append(out, agreement{name, suffix, HasRuleBelow(name)})
		}
		var data []byte
		for i, e := range out {
			line, err := json.Marshal(e)
			if err != nil {
				t.Fatal(err)
			}
			data = append(data, map[bool]string{true: "[\n", false: ",\n"}[i == 0]...)
			data = append(data, line...)
		}
		data = append(data, "\n]"...)
		if err := os.MkdirAll("testdata", 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, append(data, '\n'), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var entries []agreement
	if err := json.Unmarshal(data, &entries); err != nil {
		t.Fatal(err)
	}
	if len(entries) < 1500 {
		t.Fatalf("the fixture has %d entries", len(entries))
	}
	for _, e := range entries {
		if suffix, _ := PublicSuffix(e.Name); suffix != e.Suffix || HasRuleBelow(e.Name) != e.HasRuleBelow {
			t.Errorf("%q: suffix %q below %v, the fixture says %q %v", e.Name, suffix, HasRuleBelow(e.Name),
				e.Suffix, e.HasRuleBelow)
		}
	}
}
