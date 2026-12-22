package db

import (
	"context"
	"encoding/json"
	"errors"
	"maps"
	"slices"
)

var errBaseline = errors.New("cannot verify common baseline, check members, schema, history and private directory")

type baselineScope struct {
	Group, Coordinator, Schema, Members, Fence string
	Active                                     []string
}

type keyState struct {
	Stamp, Kind string
	Clock       map[string]int64
}

type observation struct {
	Missing        []ticket
	Node, Endpoint string
	Scope          baselineScope
	History        *bool
	Unresolved     int
	Pending        map[string]string
	Receipts       map[string][]string
	Rows           map[string]keyState
}

// A baseline contains no row images, key text, passwords or connection
// parameters. The ID covers the exact membership and receipt prefixes.
type baseline struct {
	Version   int
	Scope     baselineScope
	Endpoints map[string]string
	Receipts  map[string][]string
	Rows      map[string]keyState
}

type BaselineReport struct {
	OK            bool   `json:"ok"`
	ID            string `json:"baseline"`
	Nodes         int    `json:"nodes"`
	Keys          int    `json:"keys"`
	Tombstones    int    `json:"tombstones"`
	Chunks        int    `json:"chunks"`
	ChangedChunks int    `json:"changed_chunks"`
	Pending       int    `json:"pending_transactions"`
	Unresolved    int    `json:"unresolved"`
	HistoryGaps   int    `json:"history_gap_nodes"`
	Aligned       bool   `json:"receipts_aligned"`
	Advanced      int    `json:"advanced_keys"`
	Insert        int    `json:"insert_candidates"`
	Update        int    `json:"update_candidates"`
	Delete        int    `json:"delete_candidates"`
	Conflicts     int    `json:"conflicts"`
	Unknown       int    `json:"unknown"`
}

func (s baselineScope) matches(other baselineScope) bool {
	return s.Group != "" && s.Group == other.Group && s.Coordinator == other.Coordinator &&
		s.Schema == other.Schema && s.Members == other.Members && s.Fence == other.Fence &&
		slices.Equal(s.Active, other.Active) && slices.Contains(s.Active, s.Coordinator)
}

func validKeys(rows map[string]keyState) bool {
	if rows == nil || len(rows) > 16384 {
		return false
	}
	for token, row := range rows {
		if len(token) != 101 || token[36] != '/' || !digestName.MatchString(token[37:]) ||
			!digestName.MatchString(row.Stamp) || row.Clock == nil ||
			(row.Kind != "live" && row.Kind != "deleted" && row.Kind != "invalid") ||
			(row.Kind == "deleted" && len(row.Clock) == 0) {
			return false
		}
		for actor, event := range row.Clock {
			if actor == "" || event <= 0 {
				return false
			}
		}
	}
	return true
}

func observations(ctx context.Context, peers []string) ([]observation, error) {
	if len(peers) < 2 {
		return nil, errBaseline
	}
	var views []observation
	ids, endpoints := map[string]bool{}, map[string]bool{}
	for _, peer := range peers {
		raw, err := exchange(ctx, peer, "baseline", nil, nil)
		if err != nil {
			return nil, err
		}
		var v observation
		if len(raw) > archiveLimit || json.Unmarshal(raw, &v) != nil || v.History == nil ||
			v.Pending == nil || len(v.Pending) > 16384 || v.Receipts == nil || !validKeys(v.Rows) ||
			len(v.Scope.Active) != len(peers) || !slices.Contains(v.Scope.Active, v.Node) ||
			v.Node == "" || ids[v.Node] || !digestName.MatchString(v.Endpoint) || endpoints[v.Endpoint] {
			return nil, errBaseline
		}
		ids[v.Node], endpoints[v.Endpoint] = true, true
		views = append(views, v)
		if !v.Scope.matches(views[0].Scope) {
			return nil, errBaseline
		}
	}
	return views, nil
}

func extends(history, prefix map[string][]string) bool {
	for origin, start := range prefix {
		actual := history[origin]
		if len(actual) < len(start) || !slices.Equal(start, actual[:len(start)]) {
			return false
		}
	}
	return true
}

// A check accepts a newer common boundary but never a rewritten prefix.
func measure(base baseline, views []observation) (BaselineReport, error) {
	r := BaselineReport{Nodes: len(views), Keys: len(base.Rows), Aligned: true}
	if base.Version != 1 || len(base.Endpoints) != len(views) || base.Receipts == nil || !validKeys(base.Rows) {
		return r, errBaseline
	}
	for _, v := range views {
		if !base.Scope.matches(v.Scope) || base.Endpoints[v.Node] != v.Endpoint ||
			!extends(v.Receipts, base.Receipts) {
			return r, errBaseline
		}
		if !*v.History {
			r.HistoryGaps++
		}
		r.Pending += len(v.Pending)
		r.Unresolved += v.Unresolved
		r.Aligned = r.Aligned && maps.EqualFunc(views[0].Receipts, v.Receipts, slices.Equal[[]string])
	}
	for _, row := range base.Rows {
		if row.Kind == "invalid" {
			return r, errBaseline
		}
		if row.Kind == "deleted" {
			r.Tombstones++
		}
	}
	r.compare(base.Rows, views)
	r.OK = r.HistoryGaps == 0 && r.Pending == 0 && r.Unresolved == 0 && r.Aligned &&
		r.Insert+r.Update+r.Delete+r.Conflicts+r.Unknown == 0
	return r, nil
}

func (s *packetStore) loadBaseline(id string) (baseline, error) {
	var base baseline
	raw, err := s.readObject(id, ".baseline", archiveLimit)
	if err != nil || json.Unmarshal(raw, &base) != nil {
		return baseline{}, errBaseline
	}
	return base, nil
}

// Baseline publishes a content-addressed agreement only if every active
// member supplied the same clean state. With an ID it only reads and compares.
func Baseline(ctx context.Context, peers []string, path, id string) (BaselineReport, error) {
	var base baseline
	var empty BaselineReport
	store, err := openStore(path)
	if err != nil {
		return empty, err
	}
	defer store.Close()
	if id != "" {
		base, err = store.loadBaseline(id)
		if err != nil {
			return empty, err
		}
	}
	views, err := observations(ctx, peers)
	if err != nil {
		return empty, err
	}
	if id == "" {
		v := views[0]
		base = baseline{Version: 1, Scope: v.Scope, Endpoints: map[string]string{}, Receipts: v.Receipts, Rows: v.Rows}
		for _, view := range views {
			base.Endpoints[view.Node] = view.Endpoint
		}
	}
	report, err := measure(base, views)
	if err != nil {
		return empty, err
	}
	if id == "" {
		if !report.OK || report.ChangedChunks != 0 {
			return empty, errBaseline
		}
		raw, err := json.Marshal(base)
		if err != nil || len(raw) > archiveLimit {
			return empty, errBaseline
		}
		if err := ctx.Err(); err != nil {
			return empty, err
		}
		id = packetHash(raw)
		if err := store.putObject(id, ".baseline", raw); err != nil {
			return empty, err
		}
		if err := store.flush(); err != nil {
			return empty, err
		}
	}
	report.ID = id
	return report, nil
}
