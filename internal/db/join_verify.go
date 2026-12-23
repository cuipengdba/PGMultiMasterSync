package db

import (
	"context"
	"encoding/json"
)

// JoinVerification describes the observed logical membership only. Neither
// the two snapshots nor the installation itself form a distributed transaction.
type JoinVerification struct {
	OK    bool   `json:"ok"`
	State string `json:"state"`
}

type joinIdentity struct {
	Kind, Group, Local, Founder, Assigned string
	FounderName                           string `json:"founder_name"`
	Active, Redeemed                      bool
}

func readJoinIdentity(ctx context.Context, database, label string) joinIdentity {
	raw, ok, err := Execute(ctx, Request{Command: "join_verify", Database: database, Node: label})
	var id joinIdentity
	// Errors may include server or service details. Only a successful
	// catalog lookup can distinguish a missing installation from a failed read.
	if err != nil || !ok || json.Unmarshal(raw, &id) != nil {
		return joinIdentity{}
	}
	return id
}

func joinState(src, dst joinIdentity) string {
	if src.Kind == "unsupported" || dst.Kind == "unsupported" {
		return "unsupported"
	}
	if src.Kind != "installed" || (dst.Kind != "installed" && dst.Kind != "absent") ||
		src.Local == "" || src.Group == "" || src.FounderName == "" {
		return "unknown"
	}
	if src.Local != src.Founder || src.Assigned == src.Local {
		return "mismatch"
	}
	if !src.Active || (dst.Kind == "installed" && !dst.Active) {
		return "inactive"
	}
	if src.Assigned == "" && dst.Kind == "absent" {
		return "unassigned"
	}
	if src.Assigned == "" || !src.Redeemed {
		return "mismatch"
	}
	if dst.Kind == "absent" {
		return "source_only"
	}
	if dst.Group != src.Group || dst.Founder != src.Local || dst.FounderName != src.FounderName ||
		dst.Local != src.Assigned || dst.Assigned != dst.Local {
		return "mismatch"
	}
	return "matched"
}

// VerifyJoin compares the founder's redemption and both membership records.
// Never print a label, a database identifier or the private query results.
func VerifyJoin(ctx context.Context, target, source, label string) JoinVerification {
	src := readJoinIdentity(ctx, source, label)
	dst := readJoinIdentity(ctx, target, label)
	state := joinState(src, dst)
	return JoinVerification{OK: state == "matched", State: state}
}
