package db

import (
	"context"
	"encoding/json"
	"errors"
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
	report, _, err := checkJoin(ctx, target, source)
	return report, err
}

func checkJoin(ctx context.Context, target, source string) (JoinReport, []string, error) {
	var dst joinTarget
	var scope joinScope
	// Compare locally so neither database learns the other's schema list.
	raw, err := exchange(ctx, target, "empty", nil, nil)
	if err != nil {
		return JoinReport{}, nil, errors.New("cannot check join target, verify connectivity and permissions")
	}
	if json.Unmarshal(raw, &dst) != nil || dst.Restricted == nil {
		return JoinReport{}, nil, errors.New("invalid join target response")
	}
	raw, err = exchange(ctx, source, "join_scope", nil, nil)
	if err != nil {
		return JoinReport{}, nil, errors.New("cannot check join source, verify the founder and permissions")
	}
	if json.Unmarshal(raw, &scope) != nil || scope.Schemas == nil {
		return JoinReport{}, nil, errors.New("invalid join source response")
	}
	return dst.report(scope), scope.Schemas, nil
}
