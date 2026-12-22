package db

import (
	"context"
	"encoding/json"
	"sort"
)

type ArchiveReport struct {
	Verified int64 `json:"verified"`
	Restored int   `json:"restored"`
	Pending  bool  `json:"unsealed"`
}

// Preserve the PostgreSQL JSONB spelling. Re-encoding business numbers or
// maps in Go would change the bytes covered by pgmms.digest.
func (s *packetStore) save(ctx context.Context, packets []json.RawMessage, group, origin string, after int64) error {
	for i, raw := range packets {
		if err := ctx.Err(); err != nil {
			return err
		}
		var p struct {
			Digest string
			Body   json.RawMessage
		}
		var header struct {
			Group, Origin, Tx string
			Batch             int64
		}
		if json.Unmarshal(raw, &p) != nil || json.Unmarshal(p.Body, &header) != nil ||
			header.Group != group || header.Origin != origin || header.Tx == "" ||
			header.Batch != after+int64(i)+1 {
			return errArchive
		}
		if err := s.put(p.Digest, p.Body); err != nil {
			return err
		}
	}
	return s.flush()
}

// Recovery uses the local receipt, never an archive-supplied acknowledgement.
// Load and verify the complete missing set before opening a write transaction.
func (s *packetStore) restore(ctx context.Context, database string, h hello) (int, error) {
	data, err := exchange(ctx, database, "missing", nil, nil)
	if err != nil {
		return 0, err
	}
	var missing []string
	if json.Unmarshal(data, &missing) != nil || len(missing) == 0 {
		return 0, errHistory
	}
	if len(missing) > 256 {
		return 0, errArchive
	}
	bodies := make([]string, 0, len(missing))
	remaining := archiveLimit
	for _, digest := range missing {
		if err := ctx.Err(); err != nil {
			return 0, err
		}
		body, err := s.read(digest, remaining)
		if err != nil {
			return 0, err
		}
		remaining -= len(body)
		bodies = append(bodies, string(body))
	}
	request, err := json.Marshal(map[string]any{"node": h.Node, "group": h.Group, "manifest": h.Manifest, "bodies": bodies})
	if err != nil {
		return 0, errArchive
	}
	raw, err := exchange(ctx, database, "restore", request, nil)
	if err != nil {
		return 0, err
	}
	var out struct{ Restored int }
	if json.Unmarshal(raw, &out) != nil || out.Restored != len(missing) {
		return 0, errArchive
	}
	return out.Restored, nil
}

// Archive backfills sealed history that predates archive-enabled transport.
// Freeze each source's upper bound so a busy writer cannot extend this scan.
func Archive(ctx context.Context, database, path string) (ArchiveReport, error) {
	var result ArchiveReport
	store, err := openStore(path)
	if err != nil {
		return result, err
	}
	defer store.Close()
	h, err := inspect(ctx, database, store, "archive_info")
	if err != nil {
		return result, err
	}
	result.Restored = h.restored
	result.Pending = *h.Pending
	h.Received[h.Node] = h.Through
	origins := make([]string, 0, len(h.Received))
	for id := range h.Received {
		origins = append(origins, id)
	}
	sort.Strings(origins)
	for _, id := range origins {
		through := h.Received[id]
		for after := int64(0); after < through; {
			req, _ := json.Marshal(map[string]any{"node": h.Node, "group": h.Group, "origin": id, "after": after, "through": through})
			raw, err := exchange(ctx, database, "archive", req, nil)
			if err != nil {
				return result, err
			}
			var page []json.RawMessage
			if json.Unmarshal(raw, &page) != nil || len(page) == 0 || int64(len(page)) > through-after {
				return result, errHistory
			}
			if err := store.save(ctx, page, h.Group, id, after); err != nil {
				return result, err
			}
			after += int64(len(page))
			result.Verified += int64(len(page))
		}
	}
	return result, nil
}
