package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"testing"

	"github.com/cuipengdba/PGMultiMasterSync/internal/db"
)

func TestOfflinePairDoesNotBlockOthers(t *testing.T) {
	names, ok := peers("@a,@b,@c")
	if !ok {
		t.Fatal("peers")
	}
	reports, allOK := round(context.Background(), names, func(_ context.Context, a, b string) (db.Result, error) {
		if a == "@a" {
			return db.Result{}, errors.New("unavailable")
		}
		return db.Result{OK: true}, nil
	})
	if allOK || len(reports) != 3 || reports[0].State != "retry" || reports[2].State != "ok" || reports[2].Left != "@b" {
		t.Fatal(reports)
	}
}
func TestNoDSNsOrDuplicates(t *testing.T) {
	for _, s := range []string{"a", "", "a,a", "@", "a,@abc def", "a,postgres://secret@host", "@a,@b,", "@a,@b,@@c"} {
		if _, ok := peers(s); ok {
			t.Fatal(s)
		}
	}
}
func TestCancelledRound(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	result, ok := round(ctx, []string{"a", "b"}, nil)
	if ok || len(result) != 0 {
		t.Fatal(result)
	}
	var output bytes.Buffer
	if rc := supervise(ctx, []string{"--peers", "@a,@b", "--once"}, &output, io.Discard); rc != 1 || output.String() != "[]\n" {
		t.Fatalf("cancelled run returned %d with %q", rc, output.String())
	}
	if rc := supervise(ctx, []string{"--peers", "@a,@b"}, io.Discard, io.Discard); rc != 0 {
		t.Fatalf("daemon shutdown returned %d", rc)
	}
}
