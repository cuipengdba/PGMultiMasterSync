package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"testing"
	"testing/synctest"
	"time"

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
	}, nil)
	if allOK || len(reports) != 3 || reports[0].State != "retry" || reports[2].State != "ok" || reports[2].Left != "@b" {
		t.Fatal(reports)
	}
}
func TestPerPairReconnect(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		schedule := make(retrySchedule)
		key := [2]string{"a", "c"}
		for _, seconds := range []int{2, 4, 8, 16, 32, 60, 60} {
			schedule.record(key, "connection")
			got := time.Until(schedule[key].after)
			maxDelay := time.Duration(seconds) * time.Second
			if got < maxDelay/2 || got >= maxDelay {
				t.Fatalf("unexpected delay %v for %v", got, maxDelay)
			}
			time.Sleep(got)
		}
		schedule.record(key, "history-gap")
		if len(schedule) != 0 {
			t.Fatal("non-connection error retained delay")
		}
		schedule.record(key, "connection")
		calls := 0
		sync := func(_ context.Context, _, _ string) (db.Result, error) {
			calls++
			return db.Result{OK: true}, nil
		}
		peers := []string{"a", "b", "c"}
		reports, ok := round(context.Background(), peers, sync, schedule)
		if ok || calls != 2 || reports[1].State != "retry" || reports[1].Reason != "connection" ||
			reports[1].RetryAfterMS < 1000 || reports[1].RetryAfterMS > 2000 || reports[1].Result != nil {
			t.Fatal(reports, calls)
		}
		time.Sleep(2 * time.Second)
		reports, ok = round(context.Background(), peers, sync, schedule)
		if !ok || calls != 5 || len(schedule) != 0 || reports[1].RetryAfterMS != 0 {
			t.Fatal(reports, calls)
		}
	})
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
	result, ok := round(ctx, []string{"a", "b"}, nil, nil)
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
