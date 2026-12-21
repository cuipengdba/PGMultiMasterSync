package db

import (
	"context"
	"encoding/json"
	"errors"
	"time"
)

type RelayPair struct{ Sender, Receiver string }

type receivedPacket struct {
	Digest string
	Body   struct{ Batch int64 }
}

func route(ctx context.Context, pair RelayPair, data json.RawMessage) (json.RawMessage, string, error) {
	if pair.Sender == "" && pair.Receiver == "" {
		return data, "direct", nil
	}
	var header struct {
		Node, Group string
		Packets     []receivedPacket
	}
	if json.Unmarshal(data, &header) != nil || len(header.Packets) == 0 {
		return nil, "", errors.New("empty transport batch")
	}
	relayCtx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	reply, err := exchange(relayCtx, pair.Sender, "publish", data, nil)
	var sent struct{ Published, Lost bool }
	if err != nil || json.Unmarshal(reply, &sent) != nil || !sent.Published {
		return nil, "", errors.New("transport publisher unavailable or packet rejected")
	}
	if sent.Lost {
		return data, "direct-slot-lost", nil
	}
	req, _ := json.Marshal(map[string]any{"group": header.Group, "origin": header.Node, "first": header.Packets[0].Body.Batch, "last": header.Packets[len(header.Packets)-1].Body.Batch})
	for attempt := 0; attempt < 12; attempt++ {
		got, err := exchange(relayCtx, pair.Receiver, "pull", req, nil)
		var block struct {
			Transport bool
			Packets   []receivedPacket
		}
		if err != nil || json.Unmarshal(got, &block) != nil || !block.Transport {
			return nil, "", errors.New("transport subscriber unavailable")
		}
		if len(block.Packets) == len(header.Packets) {
			for j, p := range block.Packets {
				if p.Digest != header.Packets[j].Digest || p.Body.Batch != header.Packets[j].Body.Batch {
					return nil, "", errors.New("transport returned a different packet")
				}
			}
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
		select {
		case <-relayCtx.Done():
			return nil, "", relayCtx.Err()
		case <-time.After(150 * time.Millisecond):
		}
	}
	return data, "direct-lag", nil
}
