package main

import (
	"context"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"maps"
	"strings"
	"time"
)

//go:embed prefixes.sql
var prefixSQL string

type prefixRequest struct {
	Index   int    `json:"idx"`
	Origin  string `json:"origin"`
	Cutoff  int64  `json:"cutoff"`
	Through int64  `json:"through"`
}

type prefixProof struct {
	Shared, Original string
}

type prefixSample struct {
	Node, Group, Coordinator, Owner, Manifest string
	Retired, Retirement                       string
	Active                                    map[string]bool
	Generation                                int64
	Proofs                                    map[int]prefixProof
}

type prefixReader func(context.Context, string, []prefixRequest) (prefixSample, error)

func readPrefixes(ctx context.Context, database string, cuts []prefixRequest) (prefixSample, error) {
	data, err := json.Marshal(cuts)
	if err != nil {
		return prefixSample{}, err
	}
	// Pass only hex digits to psql's variable parser, via standard input.
	input := "\\set cuts " + hex.EncodeToString(data) + "\n" + prefixSQL
	output, err := queryMonitor(ctx, database, strings.NewReader(input))
	if err != nil {
		return prefixSample{}, err
	}
	var sample prefixSample
	err = json.Unmarshal(output, &sample)
	return sample, err
}

// Only unequal, nonempty histories need another query. Group all cuts by
// the member holding the longer history, even when that is the receiver.
func verifyPrefixes(ctx context.Context, names []string, obs []observation, r *report, read prefixReader) {
	groups := make([][]prefixRequest, len(obs))
	for i, d := range r.Directions {
		if d.State != "behind" && d.State != "receiver-ahead" {
			continue
		}
		source, target := d.Source-1, d.Target-1
		origin := obs[source].sample.Node
		longer, shorter := source, target
		if d.State == "receiver-ahead" {
			longer, shorter = target, source
		}
		cutoff := obs[shorter].sample.Spans[origin].Count
		if cutoff == 0 {
			continue
		}
		groups[longer] = append(groups[longer], prefixRequest{i, origin, cutoff, obs[longer].sample.Spans[origin].Count})
	}
	parallel(len(groups), func(i int) {
		if len(groups[i]) == 0 {
			return
		}
		prev := obs[i].sample
		var now prefixSample
		var err error
		if ctx.Err() == nil {
			now, err = read(ctx, names[i], groups[i])
		}
		valid := err == nil && ctx.Err() == nil && now.Node == prev.Node && now.Group == prev.Group &&
			now.Coordinator == prev.Coordinator && now.Owner == prev.Owner && now.Generation == prev.Generation &&
			now.Manifest == prev.Manifest && maps.Equal(now.Active, prev.Active) &&
			now.Retired == prev.Retired && now.Retirement == prev.Retirement
		// Each direction is owned by exactly one group. A failed recheck
		// leaves the first snapshot readable but the backlog indeterminate.
		for _, cut := range groups[i] {
			d := &r.Directions[cut.Index]
			remote := d.Target - 1
			if remote == i {
				remote = d.Source - 1
			}
			proof, ok := now.Proofs[cut.Index]
			if !valid || !ok || proof.Original != prev.Spans[cut.Origin].Digest || !validDigest(proof.Shared) {
				d.State, d.Behind = "unknown", nil
			} else if proof.Shared != obs[remote].sample.Spans[cut.Origin].Digest {
				d.State, d.Behind = "history-diverged", nil
			}
		}
	})
	r.Timestamp = time.Now().Unix()
}

func validDigest(s string) bool {
	if len(s) != 64 {
		return false
	}
	_, err := hex.DecodeString(s)
	return err == nil
}
