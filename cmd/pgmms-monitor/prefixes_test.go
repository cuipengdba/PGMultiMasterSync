package main

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"
)

func proofFor(s MonitorSample, i int) prefixSample {
	return prefixSample{
		Node: s.Node, Group: s.Group, Coordinator: s.Coordinator, Owner: s.Owner, Generation: s.Generation, Manifest: s.Manifest,
		Retired: s.Retired, Retirement: s.Retirement, Active: s.Active,
		Proofs: map[int]prefixProof{i: {Original: strings.Repeat("1", 64), Shared: strings.Repeat("1", 64)}},
	}
}

func TestUnequalHistories(t *testing.T) {
	for _, tc := range []struct {
		name, state      string
		source, receiver int
		change           func(*prefixSample)
	}{
		{"normal lag", "behind", 3, 1, nil},
		{"normal rollback", "receiver-ahead", 1, 3, nil},
		{"longer source fork", "history-diverged", 3, 1, func(p *prefixSample) { v := p.Proofs[0]; v.Shared = strings.Repeat("a", 64); p.Proofs[0] = v }},
		{"longer receiver fork", "history-diverged", 1, 3, func(p *prefixSample) { v := p.Proofs[0]; v.Shared = strings.Repeat("b", 64); p.Proofs[0] = v }},
		{"missing proof", "unknown", 3, 1, func(p *prefixSample) { delete(p.Proofs, 0) }},
		{"malformed proof", "unknown", 3, 1, func(p *prefixSample) { v := p.Proofs[0]; v.Shared = strings.Repeat("x", 64); p.Proofs[0] = v }},
		{"replacement", "unknown", 3, 1, func(p *prefixSample) { p.Node = "other" }},
		{"new generation", "unknown", 1, 3, func(p *prefixSample) { p.Generation++ }},
		{"retirement changed between reads", "unknown", 1, 3, func(p *prefixSample) { p.Retirement = "secret-job" }},
		{"retired writer changed between reads", "unknown", 1, 3, func(p *prefixSample) { p.Retired = "secret-former" }},
		{"active set changed between reads", "unknown", 1, 3, func(p *prefixSample) { p.Active = nil }},
		{"history changed between reads", "unknown", 1, 3, func(p *prefixSample) { v := p.Proofs[0]; v.Original = strings.Repeat("3", 64); p.Proofs[0] = v }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			obs := []observation{{sample: fixture(t, "secret-A", tc.source)}, {sample: fixture(t, "secret-B", tc.receiver)}}
			names := []string{"secret-one", "secret-two"}
			longer := 0
			if tc.receiver > tc.source {
				longer = 1
			}
			r := evaluate(obs)
			calls := 0
			verifyPrefixes(t.Context(), names, obs, &r, func(_ context.Context, db string, cuts []prefixRequest) (prefixSample, error) {
				calls++
				if db != names[longer] || len(cuts) != 1 || cuts[0] != (prefixRequest{0, "secret-A", 1, 3}) {
					t.Error("wrong prefix request")
				}
				p := proofFor(obs[longer].sample, 0)
				if tc.change != nil {
					tc.change(&p)
				}
				return p, nil
			})
			d := r.Directions[0]
			if r.OK || calls != 1 || d.State != tc.state || r.Directions[1].State != "current" {
				t.Fatal("bad result", r)
			}
			if tc.state == "behind" {
				if d.Behind == nil || *d.Behind != 2 {
					t.Fatal("missing confirmed backlog")
				}
			} else if d.Behind != nil || strings.Contains(r.prometheus(), `pgmms_missing_deliveries{source="1",target="2"}`) {
				t.Fatal("unverified backlog published")
			}
			b, _ := json.Marshal(r)
			if strings.Contains(string(b)+r.prometheus(), "secret-") {
				t.Fatal("diagnostic leak")
			}
		})
	}
}

func TestPrefixBatchAndFailure(t *testing.T) {
	obs := []observation{{sample: fixture(t, "secret-A", 4)}, {sample: fixture(t, "secret-B", 3)}, {sample: fixture(t, "secret-C", 1)}}
	for _, o := range obs {
		o.sample.Active["secret-C"] = true
	}
	names := []string{"a", "b", "c"}
	for _, fail := range []bool{false, true} {
		r := evaluate(obs)
		calls := 0
		verifyPrefixes(t.Context(), names, obs, &r, func(_ context.Context, db string, cuts []prefixRequest) (prefixSample, error) {
			calls++
			if db != "a" || len(cuts) != 2 || cuts[0].Cutoff != 3 || cuts[1].Cutoff != 1 {
				t.Error("did not group cuts")
			}
			if fail {
				return prefixSample{}, errors.New("secret-database-error")
			}
			// A missing result for just one cut must not erase its sibling.
			return proofFor(obs[0].sample, 0), nil
		})
		if calls != 1 || r.OK || !r.Peers[0].Readable || r.Directions[1].State != "unknown" || r.Directions[1].Behind != nil {
			t.Fatal("unexpected partial result", r)
		}
		if fail && (r.Directions[0].State != "unknown" || strings.Contains(r.prometheus(), "secret-")) {
			t.Fatal("failed query reported a result")
		}
		if !fail && r.Directions[0].State != "behind" {
			t.Fatal("lost verified backlog")
		}
	}
}

func TestPrefixSkipAndDeadline(t *testing.T) {
	for _, n := range []int{0, 1, 2} {
		obs := []observation{{sample: fixture(t, "secret-A", 2)}, {sample: fixture(t, "secret-B", n)}}
		r := evaluate(obs)
		ctx, cancel := context.WithCancel(t.Context())
		if n == 1 {
			cancel()
		}
		verifyPrefixes(ctx, []string{"a", "b"}, obs, &r, nil)
		cancel()
		d := r.Directions[0]
		if n == 1 && (d.State != "unknown" || d.Behind != nil) {
			t.Fatal("canceled check published a backlog")
		}
		if n != 1 && (d.Behind == nil || *d.Behind != int64(2-n)) {
			t.Fatal("unnecessary recheck")
		}
	}
}
