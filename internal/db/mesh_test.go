package db

import (
	"context"
	"testing"
)

func TestRefreshRequiresConsistentHistory(t *testing.T) {
	original := hello{
		Node: "a", Group: "group", Coordinator: "a", Manifest: "m", Revision: 3,
		Through: 5, Contiguous: true, Received: map[string]int64{"b": 7},
	}
	newer := original
	newer.Through = 6
	if !original.acceptsRefresh(newer, 6) {
		t.Fatal("rejected a confirmed advance")
	}
	for name, change := range map[string]func(*hello){
		"node":        func(h *hello) { h.Node = "other" },
		"group":       func(h *hello) { h.Group = "other" },
		"coordinator": func(h *hello) { h.Coordinator = "b" },
		"manifest":    func(h *hello) { h.Manifest = "other" },
		"revision":    func(h *hello) { h.Revision++ },
		"unchanged":   func(h *hello) { h.Through = 5 },
		"gap":         func(h *hello) { h.Contiguous = false },
		"regressed":   func(h *hello) { h.Received = map[string]int64{"b": 6} },
		"missing":     func(h *hello) { h.Received = nil },
	} {
		candidate := newer
		change(&candidate)
		if original.acceptsRefresh(candidate, 6) {
			t.Errorf("accepted inconsistent %s", name)
		}
	}
	// A canceled context would fail immediately if the common path
	// performed any additional network operation.
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	for _, through := range []int64{0, 4, 5} {
		target := hello{Received: map[string]int64{"a": through}}
		if got, err := refreshIfBehind(ctx, "", original, target); err != nil || got.Through != 5 {
			t.Fatalf("unnecessary refresh at %d: %v", through, err)
		}
	}
}
