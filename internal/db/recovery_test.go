package db

import "testing"

func TestSingleWriterEvidence(t *testing.T) {
	live := keyState{"value", "live", map[string]int64{"a": 1, "b": 2}}
	deleted := keyState{"gone", "deleted", map[string]int64{"a": 3, "b": 2}}
	for _, tc := range []struct {
		old, now   keyState
		writer, op string
	}{
		{live, deleted, "a", "DELETE"},
		{live, deleted, "b", ""},
		{live, keyState{}, "a", ""},
		{live, keyState{"different", "live", map[string]int64{"a": 4, "b": 2}}, "a", "UPDATE"},
		{live, keyState{"different", "live", map[string]int64{"a": 4, "b": 3}}, "a", ""},
		{live, keyState{"regressed", "live", map[string]int64{"a": 4}}, "a", ""},
		{keyState{}, keyState{"new", "live", map[string]int64{"a": 7}}, "a", "INSERT"},
		{keyState{}, keyState{"none", "deleted", map[string]int64{"a": 7}}, "a", ""},
	} {
		got, ok := candidate(tc.old, tc.now, tc.writer)
		if ok != (tc.op != "") || got.Op != tc.op || (ok && got.Parents == nil) {
			t.Errorf("wrong proof for %v: %v", tc, got)
		}
	}
}
