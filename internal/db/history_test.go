package db

import (
	"context"
	"errors"
	"strings"
	"testing"
)

func TestRetiredHistory(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel() // Comparing a retired origin must not need a prefix query.
	member := func(node string) hello {
		return hello{Node: node, Coordinator: "a", Group: "group", Retired: "c", Retirement: "job",
			Active: map[string]bool{"a": true, "b": true}, Contiguous: true,
			History: map[string]string{"c": strings.Repeat("a", 64)}, Received: map[string]int64{"c": 2}}
	}
	for _, tc := range []struct {
		name, reason string
		change       func(*hello)
	}{
		{"matching", "", nil},
		{"job", "retirement-mismatch", func(b *hello) { b.Retirement = "other" }},
		{"target", "retirement-mismatch", func(b *hello) { b.Retired = "d" }},
		{"active", "retirement-mismatch", func(b *hello) { b.Active["c"] = true }},
		{"tail", "retired-history-gap", func(b *hello) { b.Received["c"]-- }},
		{"absent", "retired-history-gap", func(b *hello) { delete(b.History, "c"); delete(b.Received, "c") }},
		{"fork", "history-diverged", func(b *hello) { b.History["c"] = strings.Repeat("b", 64) }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			a, b := member("a"), member("b")
			if tc.change != nil {
				tc.change(&b)
			}
			for _, pair := range [][2]hello{{a, b}, {b, a}} {
				_, _, err := verifyPair(ctx, "", "", pair[0], pair[1])
				if (err != nil) != (tc.reason != "") || RetryReason(err) != tc.reason {
					t.Fatal("wrong retirement result", err)
				}
			}
		})
	}
	a, fresh := member("a"), member("a")
	fresh.Retirement = "other"
	if a.acceptsRefresh(fresh, 0) {
		t.Fatal("retirement changed between reads")
	}
	fresh = member("a")
	fresh.Received["c"]++
	if a.acceptsRefresh(fresh, 0) {
		t.Fatal("retired history changed between reads")
	}
}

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
