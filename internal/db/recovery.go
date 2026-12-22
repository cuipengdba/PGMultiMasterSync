package db

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"slices"
)

// A witness is an ephemeral row image. It is never a license to overwrite
// an observed row. Only an exactly matching transaction may enter the archive.
type witness struct {
	Stamp   string           `json:"stamp"`
	Op      string           `json:"op,omitempty"`
	Parents map[string]int64 `json:"parents"`
	Before  string           `json:"before,omitempty"`
}

func evidence(ctx context.Context, peer, action string, v observation, wanted map[string]witness, missing []ticket) ([]byte, error) {
	req, err := json.Marshal(map[string]any{
		"node": v.Node, "endpoint": v.Endpoint, "coordinator": v.Scope.Coordinator,
		"group": v.Scope.Group, "schema": v.Scope.Schema, "members": v.Scope.Members,
		"fence": v.Scope.Fence, "wanted": wanted, "missing": missing,
	})
	if err != nil || len(req) > archiveLimit {
		return nil, errBaseline
	}
	raw, err := exchange(ctx, peer, action, req, nil)
	if err != nil {
		return nil, err
	}
	if len(raw) > archiveLimit {
		return nil, errBaseline
	}
	return raw, nil
}

// Only a single local writer may have advanced from the agreed row.
// The old live image must still be available on a member at the exact
// baseline version. Unrelated new writes are filtered by the origin query.
func candidate(old, now keyState, writer string) (witness, bool) {
	if now.Kind != "live" && now.Kind != "deleted" || now.Clock[writer] <= old.Clock[writer] {
		return witness{}, false
	}
	for actor, n := range old.Clock {
		if actor != writer && now.Clock[actor] != n {
			return witness{}, false
		}
	}
	for actor, n := range now.Clock {
		if actor != writer && old.Clock[actor] != n {
			return witness{}, false
		}
	}
	w := witness{Stamp: now.Stamp, Parents: old.Clock}
	if w.Parents == nil {
		w.Parents = map[string]int64{}
	}
	switch {
	case old.Kind == "live" && now.Kind == "deleted":
		w.Op = "DELETE"
	case old.Kind == "live" && now.Kind == "live":
		w.Op = "UPDATE"
	case (old.Kind == "" || old.Kind == "deleted") && now.Kind == "live":
		w.Op = "INSERT"
	default:
		return witness{}, false
	}
	return w, true
}

func collectWitnesses(ctx context.Context, peers []string, views []observation, base baseline, source observation) (map[string]witness, error) {
	wanted := map[string]witness{}
	var prior = map[string]witness{}
	for key, row := range source.Rows {
		w, ok := candidate(base.Rows[key], row, source.Node)
		if !ok {
			continue
		}
		wanted[key] = w
		if w.Op != "INSERT" {
			prior[key] = witness{Stamp: base.Rows[key].Stamp}
		}
	}
	budget := archiveLimit
	for i, v := range views {
		if len(prior) == 0 {
			break
		}
		request := map[string]witness{}
		for key, w := range prior {
			if v.Rows[key].same(base.Rows[key]) {
				request[key] = w
			}
		}
		if len(request) == 0 {
			continue
		}
		raw, err := evidence(ctx, peers[i], "before", v, request, nil)
		if err != nil {
			return nil, err
		}
		var images map[string]string
		if json.Unmarshal(raw, &images) != nil || images == nil {
			return nil, errBaseline
		}
		for key, image := range images {
			if _, ok := request[key]; !ok || image == "" || len(image) > budget {
				return nil, errBaseline
			}
			budget -= len(image)
			w := wanted[key]
			w.Before = image
			wanted[key] = w
			delete(prior, key)
		}
	}
	// An incomplete transaction will fail the receipt check, even if
	// all of its other rows have unambiguous before/after images.
	for key := range prior {
		delete(wanted, key)
	}
	return wanted, nil
}

// Never cover a hole in the original baseline, replace an existing packet,
// or use a damaged file as a reason to regenerate it.
func (s *packetStore) gaps(base baseline, views []observation) (map[string][]ticket, error) {
	unique := map[string]ticket{}
	for _, v := range views {
		if len(v.Missing) > 256 || (!*v.History && len(v.Missing) == 0) {
			return nil, errHistory
		}
		for _, t := range v.Missing {
			if !digestName.MatchString(t.Digest) || t.Batch <= int64(len(base.Receipts[t.Origin])) ||
				t.Batch > int64(len(v.Receipts[t.Origin])) || base.Endpoints[t.Origin] == "" {
				return nil, errHistory
			}
			if other, ok := unique[t.Digest]; ok && other != t {
				return nil, errHistory
			}
			unique[t.Digest] = t
		}
	}
	if len(unique) > 256 {
		return nil, errHistory
	}
	result := map[string][]ticket{}
	for _, v := range views {
		for _, t := range v.Missing {
			if v.Node != t.Origin {
				continue
			}
			if _, err := s.Lstat(t.Digest + ".pgmms"); !errors.Is(err, os.ErrNotExist) {
				if err != nil {
					return nil, errArchive
				}
				if _, err := s.read(t.Digest, archiveLimit); err != nil {
					return nil, err
				}
				delete(unique, t.Digest)
				continue
			}
			for _, other := range views {
				if int64(len(other.Receipts[t.Origin])) >= t.Batch &&
					(!slices.Contains(other.Missing, t) ||
						other.Receipts[t.Origin][t.Batch-1] != v.Receipts[t.Origin][t.Batch-1]) {
					return nil, errHistory
				}
			}
			result[v.Node] = append(result[v.Node], t)
			delete(unique, t.Digest)
		}
	}
	if len(unique) != 0 {
		return nil, errHistory
	}
	return result, nil
}

// PrepareRecovery runs only after ordinary archive, peer and outbox
// recovery failed. The complete proof set is checked before publication.
// Durable files are the restart point. Database changes go through the
// normal receipt restoration, transactional apply and conflict handling.
func PrepareRecovery(ctx context.Context, peers []string, path, id string) (int, error) {
	store, err := openStore(path)
	if err != nil {
		return 0, err
	}
	defer store.Close()
	base, err := store.loadBaseline(id)
	if err != nil {
		return 0, err
	}
	views, err := observations(ctx, peers)
	if err != nil {
		return 0, err
	}
	if _, err := measure(base, views); err != nil {
		return 0, err
	}
	gaps, err := store.gaps(base, views)
	if err != nil {
		return 0, err
	}
	var verified []json.RawMessage
	budget := archiveLimit
	for i, v := range views {
		missing := gaps[v.Node]
		if len(missing) == 0 {
			continue
		}
		wanted, err := collectWitnesses(ctx, peers, views, base, v)
		if err != nil {
			return 0, err
		}
		if len(wanted) == 0 {
			return 0, errHistory
		}
		raw, err := evidence(ctx, peers[i], "prove", v, wanted, missing)
		if err != nil {
			return 0, err
		}
		var bodies []json.RawMessage
		if json.Unmarshal(raw, &bodies) != nil || len(bodies) != len(missing) {
			return 0, errHistory
		}
		for j, body := range bodies {
			if len(body) > budget || packetHash(body) != missing[j].Digest {
				return 0, errHistory
			}
			budget -= len(body)
			verified = append(verified, body)
		}
	}
	if len(verified) == 0 {
		return 0, errHistory
	}
	for _, body := range verified {
		if err := ctx.Err(); err != nil {
			return 0, err
		}
		if err := store.put(packetHash(body), body); err != nil {
			return 0, err
		}
	}
	if err := store.flush(); err != nil {
		return 0, err
	}
	return len(verified), nil
}
