package db

import "testing"

func TestVerifyJoin(t *testing.T) {
	a := joinIdentity{Kind: "installed", Local: "a", Founder: "a", FounderName: "A", Group: "grp", Assigned: "b", Active: true, Redeemed: true}
	b := joinIdentity{Kind: "installed", Local: "b", Founder: "a", FounderName: "A", Group: "grp", Assigned: "b", Active: true}
	if got := joinState(a, b); got != "matched" {
		t.Fatal(got)
	}
	for _, tc := range []struct {
		want   string
		change func(*joinIdentity, *joinIdentity)
	}{
		{"mismatch", func(s, d *joinIdentity) { s.Redeemed = false }},
		{"mismatch", func(s, d *joinIdentity) { s.Local = "other" }},
		{"mismatch", func(s, d *joinIdentity) { d.Founder = "other" }},
		{"mismatch", func(s, d *joinIdentity) { d.Local = "other" }},
		{"mismatch", func(s, d *joinIdentity) { d.Group = "other" }},
		{"mismatch", func(s, d *joinIdentity) { d.Assigned = "other" }},
		{"mismatch", func(s, d *joinIdentity) { d.FounderName = "other" }},
		{"mismatch", func(s, d *joinIdentity) { s.Assigned = s.Local }},
		{"inactive", func(s, d *joinIdentity) { s.Active = false }},
		{"inactive", func(s, d *joinIdentity) { d.Active = false }},
		{"unknown", func(s, d *joinIdentity) { *d = joinIdentity{} }},
		{"unknown", func(s, d *joinIdentity) { *s = joinIdentity{Kind: "absent"} }},
		{"source_only", func(s, d *joinIdentity) { *d = joinIdentity{Kind: "absent"} }},
		{"unassigned", func(s, d *joinIdentity) { s.Assigned = ""; s.Redeemed = false; *d = joinIdentity{Kind: "absent"} }},
		{"unsupported", func(s, d *joinIdentity) { s.Kind = "unsupported" }},
		{"unsupported", func(s, d *joinIdentity) { d.Kind = "unsupported" }},
	} {
		s, d := a, b
		tc.change(&s, &d)
		if got := joinState(s, d); got != tc.want {
			t.Errorf("got %s want %s for %+v and %+v", got, tc.want, s, d)
		}
	}
}
