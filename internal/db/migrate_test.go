package db

import (
	"strings"
	"testing"
)

func TestStageGrammar(t *testing.T) {
	const prefix = "alter table public.items "
	for syntax, kind := range map[string]string{"alter column note type varchar(40)": "narrow", "ALTER COLUMN note SET NOT NULL": "required", "drop column note": "retire"} {
		raw, err := parsePlan("003.sql", strings.NewReader(prefix+syntax+";"), true)
		if err != nil || !strings.Contains(string(raw), `"kind":"`+kind+`"`) {
			t.Fatal(syntax, err)
		}
	}
	for _, syntax := range []string{"alter column note type varchar(0)", "drop column note cascade", "add column x text", "drop column a; alter table public.items drop column b", "drop column note; select 1"} {
		if _, err := parsePlan("003.sql", strings.NewReader(prefix+syntax), true); err == nil {
			t.Fatal(syntax)
		}
	}
}

func TestMigrationGrammar(t *testing.T) {
	plan, err := parseMigration("001-items.sql", strings.NewReader("ALTER TABLE public.items RENAME COLUMN note TO descr;\nALTER TABLE public.items ADD COLUMN extra text; ALTER TABLE public.items ALTER COLUMN descr TYPE varchar(80);"))
	if err != nil || string(plan) != `{"name":"001-items.sql","steps":[{"column":"note","op":"rename","table":"public.items","target":"descr"},{"column":"extra","op":"add","table":"public.items","type":"text"},{"column":"descr","op":"alter","table":"public.items","type":"varchar(80)"}]}` {
		t.Fatalf("bad migration: %s %v", plan, err)
	}
	const add = "alter table public.items add column x text"
	for _, bad := range []string{"", "select 1", add + ";;", add + ";drop table public.items", add + " default null", add + " not null", add + " --comment", add + "\n\\q", "alter table items add column x text", "alter table public.items drop column name", "alter table public.items add column x type text", "alter table public.items alter column x text", strings.Repeat(add+";", 33), strings.Repeat(" ", 65537) + add} {
		if _, err = parseMigration("items.sql", strings.NewReader(bad)); err == nil {
			t.Fatal("unsupported SQL accepted")
		}
	}
	for _, bad := range []string{"../a.sql", "a", "a.sql.sql", "x\n.sql", "a-b;.sql"} {
		if _, err = parseMigration(bad, strings.NewReader(add)); err == nil {
			t.Fatal("bad filename accepted")
		}
	}
}
