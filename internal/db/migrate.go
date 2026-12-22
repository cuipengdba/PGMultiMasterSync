package db

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"regexp"
	"strings"
)

// A deliberately small SQL grammar. Only typed operations leave the client.
// No quoting, expression, comment, psql command or raw SQL reaches a peer.
var (
	planName     = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_-]{0,62}\.sql$`)
	planSQL      = regexp.MustCompile(`^[A-Za-z0-9_.,;() \t\r\n]+$`)
	alterTable   = regexp.MustCompile(`^alter table ([a-z_][a-z0-9_]{0,62}\.[a-z_][a-z0-9_]{0,62}) (.*)$`)
	renameColumn = regexp.MustCompile(`^rename column ([a-z_][a-z0-9_]{0,62}) to ([a-z_][a-z0-9_]{0,62})$`)
	typedColumn  = regexp.MustCompile(`^(add|alter) column ([a-z_][a-z0-9_]{0,62}) (type )?(smallint|integer|bigint|text|boolean|uuid|date|varchar\([1-9][0-9]{0,6}\))$`)
	stageColumn  = regexp.MustCompile(`^alter column ([a-z_][a-z0-9_]{0,62}) (set not null|type varchar\(([1-9][0-9]{0,6})\))$`)
	retireColumn = regexp.MustCompile(`^drop column ([a-z_][a-z0-9_]{0,62})$`)
	errPlan      = errors.New("需要有效的迁移文件名和 1 至 32 条受支持的 ALTER TABLE 语句，参见迁移说明")
)

func parseMigration(name string, r io.Reader) ([]byte, error) {
	return parsePlan(name, r, false)
}

func parsePlan(name string, r io.Reader, stage bool) ([]byte, error) {
	const limit = 64 * 1024
	raw, err := io.ReadAll(io.LimitReader(r, limit+1))
	if err != nil || len(raw) > limit || !planName.MatchString(name) || !planSQL.Match(raw) {
		return nil, errPlan
	}
	sql := strings.TrimSuffix(strings.TrimSpace(strings.ToLower(string(raw))), ";")
	parts := strings.Split(sql, ";")
	if len(parts) > 32 || (stage && len(parts) != 1) {
		return nil, errPlan
	}
	var steps []map[string]string
	for _, part := range parts {
		stmt := alterTable.FindStringSubmatch(strings.Join(strings.Fields(part), " "))
		if stmt == nil {
			return nil, errPlan
		}
		step := map[string]string{"table": stmt[1]}
		if stage {
			step["op"] = "stage"
			if m := stageColumn.FindStringSubmatch(stmt[2]); m != nil {
				step["column"], step["kind"] = m[1], "required"
				if m[3] != "" {
					step["kind"], step["width"] = "narrow", m[3]
				}
			} else if m := retireColumn.FindStringSubmatch(stmt[2]); m != nil {
				step["column"], step["kind"] = m[1], "retire"
			} else {
				return nil, errPlan
			}
		} else if m := renameColumn.FindStringSubmatch(stmt[2]); m != nil && m[1] != m[2] {
			step["op"], step["column"], step["target"] = "rename", m[1], m[2]
		} else if m := typedColumn.FindStringSubmatch(stmt[2]); m != nil && (m[1] == "alter") == (m[3] != "") {
			step["op"], step["column"], step["type"] = m[1], m[2], m[4]
		} else {
			return nil, errPlan
		}
		steps = append(steps, step)
	}
	return json.Marshal(map[string]any{"name": name, "steps": steps})
}

func Migrate(ctx context.Context, database, name string, input io.Reader) (json.RawMessage, error) {
	plan, err := parseMigration(name, input)
	if err != nil {
		return nil, err
	}
	return exchange(ctx, database, "migrate", plan, nil)
}

func Stage(ctx context.Context, database, name string, input io.Reader) (json.RawMessage, error) {
	plan, err := parsePlan(name, input, true)
	if err != nil {
		return nil, err
	}
	return exchange(ctx, database, "migrate", plan, nil)
}

// A withdrawal is another ordered revision. It never erases the shadow or
// removes previous entries from the migration history.
func Withdraw(ctx context.Context, database, name string) (json.RawMessage, error) {
	if !planName.MatchString(name) {
		return nil, errPlan
	}
	plan, _ := json.Marshal(map[string]any{"name": "withdraw/" + name,
		"steps": []map[string]string{{"op": "withdraw", "plan": name}}})
	return exchange(ctx, database, "migrate", plan, nil)
}

// Only the founder supplies schema history. An ordinary member never issues
// DDL to a peer, even when it has received a later schema revision.
func catchUp(ctx context.Context, founder, peer string, a, b hello) (hello, error) {
	if a.Node != a.Coordinator || a.Node == b.Node || a.Group != b.Group || a.Coordinator != b.Coordinator ||
		!a.Active[b.Node] || !b.Active[a.Node] || a.Revision <= b.Revision || b.Revision < 0 {
		return b, errors.New("schema history mismatch, synchronize with the coordinator")
	}
	request, _ := json.Marshal(map[string]any{"node": a.Node, "peer": b.Node, "group": a.Group, "from": b.Revision, "base": b.Manifest, "target": a.Manifest})
	data, err := exchange(ctx, founder, "changes", request, nil)
	if err != nil {
		return b, err
	}
	if _, err = exchange(ctx, peer, "upgrade", data, nil); err != nil {
		return b, err
	}
	updated, err := inspect(ctx, peer, nil, "hello", "")
	if err != nil {
		return b, err
	}
	if updated.Node != b.Node || updated.Group != b.Group || updated.Coordinator != a.Node ||
		updated.Manifest != a.Manifest || updated.Revision != a.Revision {
		return b, errors.New("schema catch-up verification failed")
	}
	return updated, nil
}
