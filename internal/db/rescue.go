package db

import (
	"context"
	"encoding/json"
	"errors"
	"os"
)

// Each position corresponds to an existing local receipt. A peer supplies
// bytes only, never the local decision, cursor or application state.
type recovery struct {
	donor   string
	bodies  []string
	fetched int
}

func (s *packetStore) collect(ctx context.Context, peer string, h hello, digests []string) (recovery, error) {
	var plan recovery
	if len(digests) == 0 {
		return plan, errHistory
	}
	if len(digests) > 256 {
		return plan, errArchive
	}
	remaining := archiveLimit
	var needed []string
	var slots []int
	plan.bodies = make([]string, len(digests))
	for i, digest := range digests {
		if err := ctx.Err(); err != nil {
			return plan, err
		}
		if !digestName.MatchString(digest) {
			return plan, errHistory
		}
		if s != nil {
			// Only a genuinely absent name permits fallback. A redirect,
			// permission error or corrupt file must still stop recovery.
			_, err := s.Lstat(digest + ".pgmms")
			if !errors.Is(err, os.ErrNotExist) {
				if err != nil {
					return plan, errArchive
				}
				data, err := s.read(digest, remaining)
				if err != nil {
					return plan, err
				}
				remaining -= len(data)
				plan.bodies[i] = string(data)
				continue
			}
		}
		needed = append(needed, digest)
		slots = append(slots, i)
	}
	if len(needed) == 0 {
		return plan, nil
	}
	if peer == "" {
		return plan, errArchive
	}
	request, _ := json.Marshal(map[string]any{
		"target": h.Node, "group": h.Group, "coordinator": h.Coordinator,
		"manifest": h.Manifest, "digests": needed, "budget": remaining,
	})
	data, err := exchange(ctx, peer, "rescue", request, nil)
	if err != nil {
		return plan, err
	}
	var reply struct {
		Node   string
		Bodies []json.RawMessage
	}
	if json.Unmarshal(data, &reply) != nil || reply.Node == h.Node ||
		!h.Active[reply.Node] || len(reply.Bodies) != len(needed) {
		if s != nil {
			return plan, errArchive
		}
		return plan, errHistory
	}
	for i, body := range reply.Bodies {
		if len(body) > remaining || packetHash(body) != needed[i] {
			return plan, errHistory
		}
		remaining -= len(body)
		plan.bodies[slots[i]] = string(body)
	}
	// Persist every verified replacement before changing the database.
	// A retry can reuse any complete files left by a failed attempt.
	if s != nil {
		for i, body := range reply.Bodies {
			if err := ctx.Err(); err != nil {
				return plan, err
			}
			if err := s.put(needed[i], body); err != nil {
				return plan, err
			}
		}
		if err := s.flush(); err != nil {
			return plan, err
		}
	}
	plan.donor = reply.Node
	plan.fetched = len(needed)
	return plan, nil
}
