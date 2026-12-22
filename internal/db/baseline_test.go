package db

import (
	"strings"
	"testing"
)

func TestBaselineChangeEvidence(t *testing.T) {
	stamp := strings.Repeat("a", 64)
	old := keyState{stamp, "live", map[string]int64{"a": 1}}
	update := keyState{"update", "live", map[string]int64{"a": 2}}
	remove := keyState{"remove", "deleted", map[string]int64{"a": 1, "c": 4}}
	token := strings.Repeat("t", 36) + "/" + stamp
	for _, tc := range []struct {
		name     string
		rows     []keyState
		expected string
	}{
		{"one writer", []keyState{update, old, old}, "update"},
		{"majority without writer", []keyState{old, update, update}, "unknown"},
		{"explicit tombstone", []keyState{old, old, remove}, "delete"},
		{"missing everywhere", []keyState{{}, {}, {}}, "unknown"},
		{"two independent branches", []keyState{update, old, remove}, "conflict"},
		{"same clock new value", []keyState{{"unexplained", "live", old.Clock}, old, old}, "unknown"},
		{"lost ancestor", []keyState{old, old, {"r", "deleted", map[string]int64{"c": 4}}}, "unknown"},
		{"converged", []keyState{update, update, update}, "advanced"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var views []observation
			for i, row := range tc.rows {
				v := observation{Node: string(rune('a' + i)), Rows: map[string]keyState{}}
				if row.Kind != "" {
					v.Rows[token] = row
				}
				views = append(views, v)
			}
			var got BaselineReport
			got.compare(map[string]keyState{token: old}, views)
			counts := map[string]int{"update": got.Update, "unknown": got.Unknown, "delete": got.Delete, "conflict": got.Conflicts, "advanced": got.Advanced}
			if got.ChangedChunks != 1 || counts[tc.expected] != 1 || got.Update+got.Unknown+got.Delete+got.Conflicts+got.Advanced+got.Insert != 1 {
				t.Fatalf("unexpected classification %+v", got)
			}
		})
	}
}

func TestBaselinePrefixAndFence(t *testing.T) {
	scope := baselineScope{Group: "g", Coordinator: "a", Schema: "schema", Members: "ab", Fence: "1", Active: []string{"a", "b"}}
	base := baseline{Version: 1, Scope: scope, Endpoints: map[string]string{"a": "one", "b": "two"}, Rows: map[string]keyState{}, Receipts: map[string][]string{"a": {"first"}}}
	good := true
	views := []observation{
		{Node: "a", Endpoint: "one", Scope: scope, History: &good, Receipts: map[string][]string{"a": {"first", "next"}}},
		{Node: "b", Endpoint: "two", Scope: scope, History: &good, Receipts: map[string][]string{"a": {"first"}}},
	}
	if r, err := measure(base, views); err != nil || r.OK || r.Aligned {
		t.Fatalf("unexpected alignment %+v %v", r, err)
	}
	views[1].Receipts = views[0].Receipts
	if r, err := measure(base, views); err != nil || !r.OK {
		t.Fatalf("newer common boundary %+v %v", r, err)
	}
	for _, alter := range []func(*observation){
		func(v *observation) { v.Receipts = map[string][]string{"a": {"fork", "next"}} },
		func(v *observation) { v.Receipts = map[string][]string{} },
		func(v *observation) { v.Endpoint = "clone" },
		func(v *observation) { v.Scope.Fence = "2" },
		func(v *observation) { v.Scope.Schema = "changed" },
	} {
		pair := append([]observation(nil), views...)
		alter(&pair[1])
		if _, err := measure(base, pair); err == nil {
			t.Fatal("accepted a changed baseline boundary")
		}
	}
}
