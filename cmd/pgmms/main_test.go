package main

import (
	"bytes"
	"context"
	"strings"
	"testing"
)

func TestLocalCommands(t *testing.T) {
	for _, tc := range []struct {
		args string
		want string
	}{
		{"version", version}, {"help", "pgmms init"}, {"init --help", "--table"},
	} {
		var out, errs bytes.Buffer
		if code := run(context.Background(), strings.Fields(tc.args), &out, &errs); code != 0 || !strings.Contains(out.String(), tc.want) || errs.Len() != 0 {
			t.Fatalf("%q: code=%d stdout=%q stderr=%q", tc.args, code, out.String(), errs.String())
		}
	}
}
func TestInvalidInputDoesNotConnect(t *testing.T) {
	for _, args := range []string{
		"run --peers @a,@b --baseline=", "run --peers @a,@b --baseline bad",
		"baseline --peers @a", "baseline --peers @a,@a", "baseline --peers @a,@b --check=",
		"baseline --peers @a,@b --check ../private", "baseline --peers @a,@b --dir relative",
		"init --db shop --node A", "init --table public.items --db shop",
		"init --node A --db shop --table items", "init --node A --db shop --table pg_catalog.pg_class",
		"init --node A --db shop --table pgmms.outbox", "doctor --db shop --table public.t;DROP",
		"join --check --db @b --from @a --node B", "join --check --db @a --from @a",
		"join --check --db @b", "join --check --db @b --from postgresql://secret@host/db",
		"join --verify --db @b --from @a", "join --verify --check --db @b --from @a --node B",
		"join --verify --db @b --from @a --node invalid/label", "join --verify --db @a --from @a --node B",
		"join --verify --db @b --from postgresql://secret@host/db --node B",
		"status --db shop --node B", "status --db shop extra", "join --db shop",
		"archive --verify --dir /private", "archive --verify --space --dir /private",
		"archive --verify=false --db shop --dir /private", "archive --verify --db shop --dir relative",
		"archive --verify --db postgresql://secret@host/db --dir /private",
		"archive --space --dir relative", "archive --space --db shop --dir /private",
		"archive --db shop --dir relative", "archive --db shop --dir relative --peer a",
		"doctor --db postgresql://a:secret@localhost/shop", "init --db shop --node A --table public." + strings.Repeat("x", 64),
	} {
		var out, errs bytes.Buffer
		if code := run(context.Background(), strings.Fields(args), &out, &errs); code != 2 || out.Len() != 0 || errs.Len() == 0 || strings.Contains(errs.String(), "secret") {
			t.Errorf("%s: code=%d stdout=%q stderr=%q", args, code, out.String(), errs.String())
		}
	}
}
func TestParseInstall(t *testing.T) {
	req, err := parse(strings.Fields("init --node site-A --table public.items --db shop"))
	if err != nil || req.Node != "site-A" || req.Table != "public.items" || req.Database != "shop" {
		t.Fatal(req, err)
	}
}
