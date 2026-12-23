package db

import (
	"bytes"
	"encoding/json"
	"testing"
)

func TestJoinReport(t *testing.T) {
	var target joinTarget
	if err := json.Unmarshal([]byte(`{"empty":true,"version_ok":true,"utf8":true,
        "writable":true,"no_direct_pgactive":true,"database_create":true,"temporary":true,
        "restricted":{"private_a":{"usage":true,"create":false},"private_b":{"usage":false,"create":true}}}`), &target); err != nil {
		t.Fatal(err)
	}
	scope := joinScope{Eligible: true, Schemas: []string{"new_schema"}}
	if r := target.report(scope); !r.OK {
		t.Fatalf("unrelated schema blocked join: %+v", r)
	}
	scope.Schemas = append(scope.Schemas, "private_a", "private_b")
	r := target.report(scope)
	if r.OK || r.SchemaCreate || r.SchemaUsage || !r.SourceOK {
		t.Fatalf("did not combine restrictions: %+v", r)
	}
	public, err := json.Marshal(r)
	if err != nil || bytes.Contains(public, []byte("private_")) || bytes.Contains(public, []byte("new_schema")) {
		t.Fatal("invalid public report")
	}
	for _, s := range []joinScope{{Eligible: true}, {Schemas: []string{"new_schema"}}} {
		if r := target.report(s); r.OK || r.SourceOK {
			t.Fatalf("ineligible source accepted: %+v", r)
		}
	}
}

func TestJoinScopeBeforeRedemption(t *testing.T) {
	sql, err := script("snapshot")
	if err != nil {
		t.Fatal(err)
	}
	before, _, ok := bytes.Cut(sql, []byte("UPDATE pgmms.invites"))
	if !ok || !bytes.Contains(before, []byte("request->'schemas' IS DISTINCT FROM")) {
		t.Fatal("snapshot must recheck the registered schemas before redeeming a ticket")
	}
}
