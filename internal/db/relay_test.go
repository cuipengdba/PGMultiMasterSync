package db

import (
	"context"
	"errors"
	"testing"
)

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
	if RetryReason(errors.New("private row contents")) != "" || RetryReason(errPublishTimeout) != "relay-publish-timeout" || RetryReason(errMismatch) != "relay-mismatch" {
		t.Fatal("unexpected public reason")
	}
}
