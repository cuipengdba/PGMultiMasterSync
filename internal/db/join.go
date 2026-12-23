package db

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os/exec"
)

// JoinReport is the public projection. Never expose schema names, connection
// settings, membership IDs or invitation material through this report.
type JoinReport struct {
	OK             bool `json:"ok"`
	SourceOK       bool `json:"source_ok"`
	Empty          bool `json:"empty"`
	VersionOK      bool `json:"version_ok"`
	UTF8           bool `json:"utf8"`
	Writable       bool `json:"writable"`
	NoDirect       bool `json:"no_direct_pgactive"`
	DatabaseCreate bool `json:"database_create"`
	Temporary      bool `json:"temporary"`
	SchemaUsage    bool `json:"schema_usage"`
	SchemaCreate   bool `json:"schema_create"`
}

type joinScope struct {
	Eligible bool
	Schemas  []string
}

type joinTarget struct {
	JoinReport
	Restricted map[string]struct{ Usage, Create bool }
}

func (t joinTarget) report(scope joinScope) JoinReport {
	r := t.JoinReport
	r.SourceOK = scope.Eligible && len(scope.Schemas) > 0
	r.SchemaCreate, r.SchemaUsage = true, true
	// Missing schemas are created by bootstrap. Only the existing ones
	// required by this founder need separate USAGE and CREATE checks.
	for _, name := range scope.Schemas {
		if acl, ok := t.Restricted[name]; ok {
			r.SchemaCreate = r.SchemaCreate && acl.Create
			r.SchemaUsage = r.SchemaUsage && acl.Usage
		}
	}
	r.OK = r.SourceOK && r.Empty && r.VersionOK && r.UTF8 && r.Writable &&
		r.NoDirect && r.DatabaseCreate && r.Temporary && r.SchemaCreate && r.SchemaUsage
	return r
}

// CheckJoin checks both services without creating or consuming an invitation.
func CheckJoin(ctx context.Context, target, source string) (JoinReport, error) {
	raw, err := exchange(ctx, target, "empty", nil)
	if err != nil {
		return JoinReport{}, errJoinTarget
	}
	report, _, err := checkJoin(ctx, raw, source)
	return report, err
}

var errJoinTarget = errors.New("cannot check join target, verify connectivity and permissions")

// Compare locally so neither database learns the other's schema list.
func checkJoin(ctx context.Context, targetInfo []byte, source string) (JoinReport, []string, error) {
	var dst joinTarget
	var scope joinScope
	if json.Unmarshal(targetInfo, &dst) != nil || dst.Restricted == nil {
		return JoinReport{}, nil, errors.New("invalid join target response")
	}
	raw, err := exchange(ctx, source, "join_scope", nil)
	if err != nil {
		return JoinReport{}, nil, errors.New("cannot check join source, verify the founder and permissions")
	}
	if json.Unmarshal(raw, &scope) != nil || scope.Schemas == nil {
		return JoinReport{}, nil, errors.New("invalid join source response")
	}
	return dst.report(scope), scope.Schemas, nil
}

// Acquire the same database-local lock as init before checking emptiness.
// A separate statement under READ COMMITTED sees a preceding join's commit
// even if it completed after the lock statement obtained its snapshot.
func joinScripts() ([]byte, []byte, error) {
	lock, err := script("join_lock")
	if err != nil {
		return nil, nil, err
	}
	init, err := script("init")
	if err != nil {
		return nil, nil, err
	}
	pre, post, found := bytes.Cut(init, []byte("BEGIN;"))
	if !found {
		return nil, nil, errors.New("invalid init script")
	}
	var start bytes.Buffer
	start.Write(pre)
	start.WriteString("BEGIN ISOLATION LEVEL READ COMMITTED;\n")
	start.WriteString(sessionSettings)
	start.Write(lock)
	start.WriteByte('\n')
	return start.Bytes(), post, nil
}

// Join keeps one psql connection and transaction from the initial target
// check through bootstrap. Only the founder receives the invitation.
func Join(ctx context.Context, target, source, label, token string) (json.RawMessage, error) {
	start, install, err := joinScripts()
	if err != nil {
		return nil, err
	}
	cmd := exec.CommandContext(ctx, "psql", arguments(Request{Database: target, Node: label})...)
	in, err := cmd.StdinPipe()
	if err != nil {
		return nil, errJoinTarget
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		in.Close()
		return nil, errJoinTarget
	}
	if err = cmd.Start(); err != nil {
		in.Close()
		out.Close()
		return nil, errJoinTarget
	}
	waited := false
	defer func() {
		if !waited {
			// EOF without COMMIT rolls back the target and releases its lock.
			in.Close()
			out.Close()
			cmd.Wait()
		}
	}()
	if _, err = in.Write(start); err != nil {
		return nil, errJoinTarget
	}
	reader := bufio.NewReader(out)
	info, err := reader.ReadBytes('\n')
	if err != nil {
		return nil, errJoinTarget
	}
	if string(bytes.TrimSpace(info)) == "busy" {
		return nil, errors.New("join target busy, no invitation redeemed by this attempt")
	}
	pre, schemas, err := checkJoin(ctx, info, source)
	if err != nil {
		return nil, err
	}
	if !pre.OK {
		return nil, errors.New("join preflight failed before invitation redemption, run pgmms join --check with --db and --from")
	}
	req, _ := json.Marshal(map[string]any{"label": label, "token": token, "schemas": schemas})
	raw, err := exchange(ctx, source, "snapshot", req)
	if err != nil {
		return nil, err
	}

	// After source commit, a lost target session requires inspection.
	incomplete := errors.New("join installation unconfirmed after snapshot, inspect membership on both databases before retrying. Run pgmms join --verify --db TARGET --from FOUNDER --node NAME")
	if err = copyInput(in, raw); err != nil {
		return nil, incomplete
	}
	if _, err = in.Write(install); err != nil {
		return nil, incomplete
	}
	if err = in.Close(); err != nil {
		return nil, incomplete
	}
	reply, err := io.ReadAll(reader)
	if err != nil {
		return nil, incomplete
	}
	err = cmd.Wait()
	waited = true
	if err != nil || !json.Valid(reply) {
		return nil, incomplete
	}
	return bytes.TrimSpace(reply), nil
}
