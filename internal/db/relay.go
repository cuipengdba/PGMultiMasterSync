package db

import (
	"context"
	"encoding/json"
	"errors"
	"time"
)

type RelayPair struct{ Sender, Receiver string }

var (
	errConnection     = errors.New("database connection failed")
	errRegressed      = errors.New("receiver ahead of sender history")
	errRetirement     = errors.New("survivors disagree on retirement or active membership")
	errRetiredHistory = errors.New("retired writer history length differs between survivors")
	errDiverged       = errors.New("shared transaction history diverged, isolate the restored node")
	errPublishTimeout = errors.New("transport publish acknowledgement timed out")
	errPublish        = errors.New("transport publisher unavailable or packet rejected")
	errPull           = errors.New("transport subscriber unavailable")
	errMismatch       = errors.New("transport returned a different packet")
)

// RetryReason exposes a closed set of diagnostics, never libpq error text.
func RetryReason(err error) string {
	switch {
	case errors.Is(err, errConnection):
		return "connection"
	case errors.Is(err, errArchiveSpace):
		return "archive-space"
	case errors.Is(err, errArchive):
		return "archive-unavailable"
	case errors.Is(err, errRetirement):
		return "retirement-mismatch"
	case errors.Is(err, errRetiredHistory):
		return "retired-history-gap"
	case errors.Is(err, errRegressed):
		return "history-regressed"
	case errors.Is(err, errDiverged):
		return "history-diverged"
	case errors.Is(err, errHistory):
		return "history-gap"
	case errors.Is(err, errPublishTimeout):
		return "relay-publish-timeout"
	case errors.Is(err, errPublish):
		return "relay-publish"
	case errors.Is(err, errPull):
		return "relay-read"
	case errors.Is(err, errMismatch):
		return "relay-mismatch"
	case errors.Is(err, context.DeadlineExceeded):
		return "deadline"
	case errors.Is(err, context.Canceled):
		return "canceled"
	}
	return ""
}

type receivedPacket struct {
	Digest string
	Body   struct{ Batch int64 }
}

// A lagging subscriber can return a subset. Do not treat a divergent
// partial reply as lag, even when fewer rows arrived than were requested.
func matchesPublished(sent, got []receivedPacket) bool {
	next := 0
	for _, p := range got {
		for next < len(sent) && sent[next].Body.Batch < p.Body.Batch {
			next++
		}
		if next == len(sent) || p.Digest == "" || p != sent[next] {
			return false
		}
		next++
	}
	return true
}

// This path is available only after a verified publication. Never convert
// cancellation of the caller, a rejected publish or bad data into delivery.
func readTimeout(ctx context.Context, data json.RawMessage) (json.RawMessage, string, error) {
	if err := ctx.Err(); err != nil {
		return nil, "", err
	}
	return data, "direct-read-timeout", nil
}

// Give asynchronous apply time to catch up without opening a connection
// every 150ms for the whole window. Always read again after a successful
// wait, including the final shortened wait at the edge of the window.
func pollDelay(poll int, remaining time.Duration) time.Duration {
	if remaining <= 0 {
		return 0
	}
	delay := 100 * time.Millisecond << min(poll, 4)
	return min(delay, time.Second, remaining)
}

func (d *delivery) route(ctx context.Context, pair RelayPair, data json.RawMessage) (json.RawMessage, string, error) {
	if pair.Sender == "" && pair.Receiver == "" {
		return data, "direct", nil
	}
	return d.retryPublication(ctx, func() (json.RawMessage, string, error) {
		// Retry exactly the same sealed bytes on the same pair. Never
		// re-export, reseal or acknowledge an ambiguous publication.
		return d.relayPage(ctx, pair, data)
	})
}

// One extra attempt per direction per round, shared by all of its pages.
// The two-minute pair deadline and caller cancellation still apply.
func (d *delivery) retryPublication(ctx context.Context, attempt func() (json.RawMessage, string, error)) (json.RawMessage, string, error) {
	for {
		if err := ctx.Err(); err != nil {
			return nil, "", err
		}
		data, path, err := attempt()
		if ctx.Err() != nil {
			return nil, "", ctx.Err()
		}
		if !errors.Is(err, errPublishTimeout) || d.PublishRetries != 0 {
			return data, path, err
		}
		d.PublishRetries++
	}
}

func (d *delivery) relayPage(ctx context.Context, pair RelayPair, data json.RawMessage) (json.RawMessage, string, error) {
	var header struct {
		Node, Group string
		Packets     []receivedPacket
	}
	if json.Unmarshal(data, &header) != nil || len(header.Packets) == 0 {
		return nil, "", errors.New("empty transport batch")
	}
	// The publication shares the same budget. Reserve the last two
	// seconds for the final read. The caller's shorter deadline still wins.
	pollUntil := time.Now().Add(10 * time.Second)
	relayCtx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	reply, err := exchange(relayCtx, pair.Sender, "publish", data)
	if ctx.Err() != nil {
		return nil, "", ctx.Err()
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return nil, "", errPublishTimeout
	}
	var sent struct{ Published, Lost bool }
	if err != nil || json.Unmarshal(reply, &sent) != nil || !sent.Published {
		return nil, "", errPublish
	}
	if sent.Lost {
		return data, "direct-slot-lost", nil
	}
	req, _ := json.Marshal(map[string]any{"group": header.Group, "origin": header.Node, "first": header.Packets[0].Body.Batch, "last": header.Packets[len(header.Packets)-1].Body.Batch})
	for attempt := 0; ; attempt++ {
		d.RelayPolls++
		got, err := exchange(relayCtx, pair.Receiver, "pull", req)
		if ctx.Err() != nil {
			return nil, "", ctx.Err()
		}
		if errors.Is(err, context.DeadlineExceeded) {
			return readTimeout(ctx, data)
		}
		var block struct {
			Transport bool
			Packets   *[]receivedPacket
		}
		if err != nil || json.Unmarshal(got, &block) != nil || !block.Transport || block.Packets == nil {
			return nil, "", errPull
		}
		if !matchesPublished(header.Packets, *block.Packets) {
			return nil, "", errMismatch
		}
		if len(*block.Packets) == len(header.Packets) {
			// Use the published receiver-independent payload plus the current
			// group, schema and addressee. receive.sql verifies each body.
			var src, dst map[string]json.RawMessage
			if json.Unmarshal(data, &src) != nil || json.Unmarshal(got, &dst) != nil {
				return nil, "", errors.New("invalid transport response")
			}
			src["packets"] = dst["packets"]
			forwarded, err := json.Marshal(src)
			return forwarded, "pgactive", err
		}
		delay := pollDelay(attempt, time.Until(pollUntil))
		if delay == 0 {
			if err := ctx.Err(); err != nil {
				return nil, "", err
			}
			return data, "direct-lag", nil
		}
		select {
		case <-relayCtx.Done():
			return readTimeout(ctx, data)
		case <-time.After(delay):
		}
	}
}
