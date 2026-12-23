package db

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"testing"
)

func TestJoinTransaction(t *testing.T) {
	first, install, err := joinScripts()
	if err != nil {
		t.Fatal(err)
	}
	lock := []byte("hashtextextended('PGMultiMasterSync/init', 0)")
	_, after, ok := bytes.Cut(first, lock)
	if !ok || !bytes.Contains(after, []byte("to_regnamespace('pgmms')")) || !bytes.Contains(install, lock) {
		t.Fatal("join must acquire the init lock before checking the catalog")
	}
	if !bytes.Contains(first, []byte("BEGIN ISOLATION LEVEL READ COMMITTED;")) ||
		bytes.Contains(first, []byte("COMMIT;")) || bytes.Contains(install, []byte("\nBEGIN;")) ||
		bytes.Count(install, []byte("\nCOMMIT;")) != 1 {
		t.Fatal("target check and install must share a single transaction")
	}
}

func TestCopyInput(t *testing.T) {
	raw := bytes.Repeat([]byte("a'\\.\n业务数据"), 8193)
	var buf bytes.Buffer
	if err := copyInput(&buf, raw); err != nil {
		t.Fatal(err)
	}
	_, rest, ok := bytes.Cut(buf.Bytes(), []byte("FROM STDIN;\n"))
	encoded, _, end := bytes.Cut(rest, []byte("\n\\.\n"))
	if !ok || !end || string(encoded) != base64.StdEncoding.EncodeToString(raw) || bytes.Contains(buf.Bytes(), []byte("业务数据")) {
		t.Fatal("COPY must receive one intact base64 payload")
	}
}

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
