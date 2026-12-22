package db

import (
	"context"
	"encoding/json"
	"errors"
	"testing"
	"time"
)

func TestAmbiguousPublishRetry(t *testing.T) {
	for _, tc := range []struct {
		first, second, want error
		attempts            int
	}{
		{errPublishTimeout, nil, nil, 2},
		{errPublishTimeout, errPublishTimeout, errPublishTimeout, 2},
		{errPublishTimeout, errPublish, errPublish, 2},
		{errPublish, nil, errPublish, 1},
		{errPull, nil, errPull, 1},
		{errMismatch, nil, errMismatch, 1},
		{context.DeadlineExceeded, nil, context.DeadlineExceeded, 1},
	} {
		d := delivery{}
		calls := 0
		_, _, err := d.retryPublication(context.Background(), func() (json.RawMessage, string, error) {
			calls++
			if calls == 1 {
				return nil, "", tc.first
			}
			return nil, "", tc.second
		})
		if calls != tc.attempts || d.PublishRetries != tc.attempts-1 || !errors.Is(err, tc.want) {
			t.Fatalf("first %v second %v got %d attempts and %v", tc.first, tc.second, calls, err)
		}
	}
}

func TestPublicationBudgetAndCancellation(t *testing.T) {
	d := delivery{}
	calls := 0
	timeout := func() (json.RawMessage, string, error) {
		calls++
		return nil, "", errPublishTimeout
	}
	for range 2 {
		if _, _, err := d.retryPublication(context.Background(), timeout); !errors.Is(err, errPublishTimeout) {
			t.Fatal("unconfirmed delivery")
		}
	}
	if calls != 3 || d.PublishRetries != 1 {
		t.Fatal("a second page received another retry")
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	d = delivery{}
	_, _, err := d.retryPublication(ctx, func() (json.RawMessage, string, error) {
		cancel()
		return timeout()
	})
	if !errors.Is(err, context.Canceled) || calls != 4 || d.PublishRetries != 0 {
		t.Fatal("caller cancellation was retried")
	}
}

func TestPollDelay(t *testing.T) {
	for _, tc := range []struct {
		poll, left, want int
	}{
		{0, 10000, 100}, {1, 9900, 200}, {2, 9700, 400},
		{3, 9300, 800}, {4, 8500, 1000}, {12, 500, 500},
		{70, 2000, 1000}, {0, 12, 12}, {1, 0, 0}, {5, -1, 0},
	} {
		got := pollDelay(tc.poll, time.Duration(tc.left)*time.Millisecond)
		if got != time.Duration(tc.want)*time.Millisecond {
			t.Fatalf("poll %d with %dms left: got %s, want %dms", tc.poll, tc.left, got, tc.want)
		}
	}
}

func TestPublishedSubset(t *testing.T) {
	packet := func(batch int64, digest string) (p receivedPacket) {
		p.Body.Batch, p.Digest = batch, digest
		return
	}
	a, b, c := packet(11, "a"), packet(12, "b"), packet(13, "c")
	sent := []receivedPacket{a, b, c}
	for _, tc := range []struct {
		got []receivedPacket
		ok  bool
	}{
		{nil, true}, {sent, true}, {[]receivedPacket{a, c}, true},
		{[]receivedPacket{c}, true}, {[]receivedPacket{a, packet(12, "x")}, false},
		{[]receivedPacket{b, b}, false}, {[]receivedPacket{c, a}, false},
		{[]receivedPacket{packet(14, "c")}, false},
		{[]receivedPacket{packet(11, "")}, false},
	} {
		if matchesPublished(sent, tc.got) != tc.ok {
			t.Fatalf("wrong validation result for %+v", tc.got)
		}
	}
}

func TestRelayFailureBoundaries(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	data, path, err := readTimeout(ctx, []byte("packet"))
	if string(data) != "packet" || path != "direct-read-timeout" || err != nil {
		t.Fatal(path, err)
	}
	cancel()
	if data, path, err = readTimeout(ctx, []byte("packet")); data != nil || path != "" || !errors.Is(err, context.Canceled) {
		t.Fatal(path, err)
	}
	if RetryReason(errors.Join(errConnection, errors.New("private row contents"))) != "connection" {
		t.Fatal("missing connection diagnostic")
	}
	if RetryReason(errors.New("private row contents")) != "" || RetryReason(errPublishTimeout) != "relay-publish-timeout" || RetryReason(errMismatch) != "relay-mismatch" {
		t.Fatal("unexpected public reason")
	}
}
