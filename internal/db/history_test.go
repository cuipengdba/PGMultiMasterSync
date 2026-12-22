package db

import (
	"context"
	"errors"
	"strings"
	"testing"
)

func TestSharedHistory(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel() // Equal inventories and empty overlaps need no extra read.
	digest := strings.Repeat("a", 64)
	a := hello{Node: "a", Group: "g", Coordinator: "a", Through: 1,
		Received: map[string]int64{"c": 2}, History: map[string]string{"a": digest, "c": digest}}
	b := hello{Node: "b", Group: "g", Coordinator: "a", Through: 1,
		Received: map[string]int64{"a": 1, "c": 2}, History: map[string]string{"a": digest, "b": digest, "c": digest}}
	if !a.hasDigests() || !b.hasDigests() {
		t.Fatal("valid proofs rejected")
	}
	if _, _, err := verifyPair(ctx, "", "", a, b); err != nil {
		t.Fatal(err)
	}
	for _, origin := range []string{"a", "c"} {
		b.History[origin] = strings.Repeat("b", 64)
		if _, _, err := verifyPair(ctx, "", "", a, b); !errors.Is(err, errDiverged) || RetryReason(err) != "history-diverged" {
			t.Fatalf("missed divergent origin %s: %v", origin, err)
		}
		delete(b.History, origin)
		if b.hasDigests() {
			t.Fatalf("missing proof accepted for %s", origin)
		}
		b.History[origin] = digest
	}
	b.History["extra"] = digest
	if b.hasDigests() {
		t.Fatal("proof with no corresponding inventory accepted")
	}
	if RetryReason(errRegressed) != "history-regressed" {
		t.Fatal("regressed history must be distinct from a repairable gap")
	}
}
