package db

import (
	"bytes"
	"encoding/json"
	"slices"
	"testing"
)

func TestDecisionInstall(t *testing.T) {
	b, err := script("init")
	if err != nil || bytes.Contains(b, []byte("-- include ")) ||
		bytes.Count(b, []byte("CREATE FUNCTION pgmms.record_version(")) != 1 ||
		bytes.Count(b, []byte("CREATE OR REPLACE FUNCTION pgmms.apply_decision(")) != 1 ||
		!bytes.Contains(b, []byte("CREATE OR REPLACE FUNCTION pgmms.drain()")) {
		t.Fatal("incomplete decision upgrade script", err)
	}
}

func TestHistoryBeforeSeal(t *testing.T) {
	for _, name := range []string{"invite", "snapshot", "export", "resolve"} {
		b, err := script(name)
		check := bytes.Index(b, []byte("RAISE EXCEPTION 'missing transaction history'"))
		seal := bytes.Index(b, []byte("PERFORM pgmms.seal()"))
		if err != nil || bytes.Contains(b, []byte("-- include ")) || check < 0 ||
			(name != "invite" && seal < check) {
			t.Errorf("missing history guard in %s: %v", name, err)
		}
	}
}

func TestPSQLInvocation(t *testing.T) {
	r := Request{Command: "init", Node: "A", Database: "shop", Table: "public.test"}
	args := arguments(r)
	for _, a := range []string{"-X", "-w", "ON_ERROR_STOP=1", "table=public.test", "node=A", "shop", "-"} {
		if !slices.Contains(args, a) {
			t.Errorf("missing %s", a)
		}
	}
	for _, name := range []string{"init", "doctor", "status"} {
		if b, e := queries.ReadFile("sql/" + name + ".sql"); e != nil || len(b) == 0 {
			t.Errorf("missing SQL for %s", name)
		}
	}
}
func TestDecode(t *testing.T) {
	for _, tc := range []struct {
		command, reply string
		ok, malformed  bool
	}{
		{"init", `{"initialized":false}`, true, false},
		{"init", `{"initialized":true}`, true, false},
		{"doctor", `{"ok":false}`, false, false},
		{"status", `{"ok":true}`, true, false},
		{"init", `{}`, false, true},
		{"status", `{"ok":null}`, false, true},
		{"doctor", "not JSON", false, true},
	} {
		b, ok, e := decode(tc.command, []byte(tc.reply))
		if ok != tc.ok || (e != nil) != tc.malformed || (e == nil && !json.Valid(b)) {
			t.Errorf("%+v: result=%s ok=%v err=%v", tc, string(b), ok, e)
		}
	}
}
