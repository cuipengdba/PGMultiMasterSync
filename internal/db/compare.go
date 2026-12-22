package db

import (
	"encoding/json"
	"maps"
)

// Stable table ID plus the first byte of the primary-key digest. A new
// key affects one chunk, even if it sorts before every previously seen key.
type chunk struct {
	keys   map[string]keyState
	digest string
}

func partition(rows map[string]keyState) map[string]chunk {
	out := map[string]chunk{}
	for token, row := range rows {
		id := token[:39]
		if out[id].keys == nil {
			out[id] = chunk{keys: map[string]keyState{}}
		}
		out[id].keys[token] = row
	}
	for id, c := range out {
		// Keys are strings and clocks contain only integer event IDs.
		// encoding/json sorts map keys independently of database collation.
		raw, _ := json.Marshal(c.keys)
		c.digest = packetHash(raw)
		out[id] = c
	}
	return out
}

func (r *BaselineReport) compare(base map[string]keyState, views []observation) {
	original := partition(base)
	sets := make([]map[string]chunk, len(views))
	ids := map[string]bool{}
	for id := range original {
		ids[id] = true
	}
	for i, v := range views {
		sets[i] = partition(v.Rows)
		for id := range sets[i] {
			ids[id] = true
		}
	}
	r.Chunks = len(ids)
	for id := range ids {
		first := original[id]
		changed := false
		for _, s := range sets {
			if first.digest != s[id].digest {
				changed = true
				break
			}
		}
		if !changed {
			continue
		}
		r.ChangedChunks++
		keys := map[string]bool{}
		for k := range first.keys {
			keys[k] = true
		}
		for _, s := range sets {
			for k := range s[id].keys {
				keys[k] = true
			}
		}
		for k := range keys {
			r.classify(k, base[k], views)
		}
	}
}

func (x keyState) same(y keyState) bool {
	return x.Stamp == y.Stamp && x.Kind == y.Kind && maps.Equal(x.Clock, y.Clock)
}

// Even identical values are not interchangeable if their causal versions
// differ. A missing live row without a corresponding delete record is unknown.
func (r *BaselineReport) classify(token string, old keyState, views []observation) {
	var change keyState
	different, split := 0, false
	for _, v := range views {
		now := v.Rows[token]
		if now.Kind == "invalid" || (old.Kind != "" && now.Kind == "") {
			r.Unknown++
			return
		}
		if now.same(old) {
			continue
		}
		different++
		if change.Kind != "" && !now.same(change) {
			split = true
		}
		change = now
	}
	if different == 0 {
		return
	}
	if split {
		r.Conflicts++
		return
	}
	for actor, n := range old.Clock {
		if change.Clock[actor] < n {
			r.Unknown++
			return
		}
	}
	var writer string
	count := 0
	for actor, n := range change.Clock {
		if n > old.Clock[actor] {
			writer = actor
			count++
		}
	}
	if count == 0 || (old.Kind == "" && change.Kind == "deleted") {
		r.Unknown++
		return
	}
	if different == len(views) {
		r.Advanced++
		return
	}
	// Only an observed single-writer branch can be a candidate. A
	// majority of identical replicas cannot stand in for its origin.
	if count == 1 {
		for _, v := range views {
			if v.Node != writer || !v.Rows[token].same(change) {
				continue
			}
			switch {
			case change.Kind == "deleted" && old.Kind == "live":
				r.Delete++
			case change.Kind == "live" && old.Kind == "":
				r.Insert++
			case change.Kind == "live" && old.Kind == "live":
				r.Update++
			default:
				r.Unknown++
			}
			return
		}
	}
	r.Unknown++
}
