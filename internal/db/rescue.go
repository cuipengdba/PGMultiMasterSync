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
	donor            string
	bodies           []string
	fetched, rebuilt int
}

// The receipt and original transaction order are immutable. A missing body
// may be reconstructed only on its source, and only to the same digest.
type ticket struct {
	Origin string `json:"origin"`
	Batch  int64  `json:"batch"`
	Tx     string `json:"tx"`
	Digest string `json:"digest"`
}

func fetchBodies(ctx context.Context, database, action, source string, h hello, needed []ticket, budget int) (string, []json.RawMessage, error) {
	request, _ := json.Marshal(map[string]any{
		"target": h.Node, "group": h.Group, "coordinator": h.Coordinator,
		"manifest": h.Manifest, "needed": needed, "budget": budget, "source": source,
	})
	data, err := exchange(ctx, database, action, request, nil)
	if err != nil {
		return "", nil, err
	}
	var reply struct {
		Node   string
		Bodies []json.RawMessage
	}
	if json.Unmarshal(data, &reply) != nil || !h.Active[reply.Node] ||
		(source == "" && reply.Node == h.Node) || (source != "" && reply.Node != source) ||
		len(reply.Bodies) != len(needed) {
		return "", nil, errHistory
	}
	for i, body := range reply.Bodies {
		if action == "rescue" && string(body) == "null" {
			continue
		}
		if len(body) > budget || packetHash(body) != needed[i].Digest {
			return "", nil, errHistory
		}
		budget -= len(body)
	}
	return reply.Node, reply.Bodies, nil
}

func (p *recovery) fill(ctx context.Context, database, peer string, h hello, needed []ticket, slots []int, remaining int) error {
	donor, bodies, err := fetchBodies(ctx, peer, "rescue", "", h, needed, remaining)
	if err != nil {
		return err
	}
	p.donor = donor
	for i, body := range bodies {
		if string(body) == "null" {
			if needed[i].Origin != h.Node && needed[i].Origin != donor {
				return errHistory
			}
			continue
		}
		p.bodies[slots[i]] = string(body)
		p.fetched++
		remaining -= len(body)
	}
	// In either direction only the original writer can supply outbox
	// events. Require all requested bodies before writing even one file.
	for _, side := range []struct{ id, db string }{{h.Node, database}, {donor, peer}} {
		var absent []ticket
		var positions []int
		for i, t := range needed {
			if t.Origin == side.id && p.bodies[slots[i]] == "" {
				absent = append(absent, t)
				positions = append(positions, slots[i])
			}
		}
		if len(absent) == 0 {
			continue
		}
		_, rebuilt, err := fetchBodies(ctx, side.db, "rebuild", side.id, h, absent, remaining)
		if err != nil {
			return err
		}
		for i, body := range rebuilt {
			p.bodies[positions[i]] = string(body)
			p.rebuilt++
			remaining -= len(body)
		}
	}
	return nil
}

func (s *packetStore) collect(ctx context.Context, database, peer string, h hello, digests []ticket) (recovery, error) {
	var plan recovery
	if len(digests) == 0 {
		return plan, errHistory
	}
	if len(digests) > 256 {
		return plan, errArchive
	}
	remaining := archiveLimit
	var needed []ticket
	var slots []int
	plan.bodies = make([]string, len(digests))
	for i, receipt := range digests {
		digest := receipt.Digest
		if err := ctx.Err(); err != nil {
			return plan, err
		}
		if !digestName.MatchString(digest) || receipt.Origin == "" || receipt.Batch <= 0 || receipt.Tx == "" {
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
		needed = append(needed, receipt)
		slots = append(slots, i)
	}
	if len(needed) == 0 {
		return plan, nil
	}
	if peer == "" {
		return plan, errArchive
	}
	if err := plan.fill(ctx, database, peer, h, needed, slots, remaining); err != nil {
		if s != nil && errors.Is(err, errHistory) {
			return plan, errArchive
		}
		return plan, err
	}
	// Persist every verified replacement before changing the database.
	// A retry can reuse any complete files left by a failed attempt.
	if s != nil {
		for i, item := range needed {
			if err := ctx.Err(); err != nil {
				return plan, err
			}
			if err := s.put(item.Digest, []byte(plan.bodies[slots[i]])); err != nil {
				return plan, err
			}
		}
		if err := s.flush(); err != nil {
			return plan, err
		}
	}
	return plan, nil
}
