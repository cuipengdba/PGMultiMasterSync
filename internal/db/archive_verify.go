package db

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/exec"

	query "github.com/cuipengdba/PGMultiMasterSync/internal/db/sql"
)

// ArchiveVerification counts only files named by the selected database's
// receipts. An intact file can still be useful when its local packet is lost.
type ArchiveVerification struct {
	OK             bool  `json:"ok"`
	Receipts       int64 `json:"receipts"`
	Verified       int64 `json:"verified"`
	MissingFiles   int64 `json:"missing_files"`
	InvalidFiles   int64 `json:"invalid_files"`
	HistoryOK      bool  `json:"history_ok"`
	MissingPackets int64 `json:"missing_packets"`
	InvalidPackets int64 `json:"invalid_packets"`
	Unsealed       bool  `json:"unsealed"`
}

// VerifyArchive never calls inspect or restore. A successful psql exit and
// an exact receipt count are both required before publishing any totals.
func VerifyArchive(ctx context.Context, database, path string) (ArchiveVerification, error) {
	var empty ArchiveVerification
	store, err := openStore(path)
	if err != nil {
		return empty, err
	}
	defer store.Close()
	status, err := query.OpenStatus()
	if err != nil {
		return empty, err
	}
	inventory, err := script("archive_verify")
	if err != nil {
		return empty, err
	}
	var sql bytes.Buffer
	sql.Write(status)
	sql.WriteString(sessionSettings)
	if err := guardExchange(&sql, "archive_info"); err != nil {
		return empty, err
	}
	sql.Write(inventory)
	child, stop := context.WithCancel(ctx)
	defer stop()
	cmd := exec.CommandContext(child, "psql", arguments(Request{Database: database})...)
	cmd.Stdin = &sql
	// Do not expose psql diagnostics, receipt contents or local file paths.
	output, err := cmd.StdoutPipe()
	if err != nil || cmd.Start() != nil {
		return empty, errArchive
	}
	report, scanErr := store.verifyReceipts(ctx, output)
	if scanErr != nil {
		stop()
	}
	waitErr := cmd.Wait()
	if ctx.Err() != nil {
		return empty, ctx.Err()
	}
	if connectionFailed(waitErr) {
		return empty, errConnection
	}
	if scanErr != nil || waitErr != nil {
		return empty, errHistory
	}
	return report, nil
}

type archiveReceipt struct {
	ticket
	Events []int64
}

func (s *packetStore) verifyReceipts(ctx context.Context, input io.Reader) (ArchiveVerification, error) {
	var empty ArchiveVerification
	var status struct {
		HistoryOK *bool  `json:"history_ok"`
		Missing   *int64 `json:"missing_packets"`
		Invalid   *int64 `json:"invalid_packets"`
	}
	var header struct {
		Group    string
		Receipts *int64
		Unsealed *bool
	}
	dec := json.NewDecoder(input)
	if dec.Decode(&status) != nil || status.HistoryOK == nil ||
		status.Missing == nil || *status.Missing < 0 || status.Invalid == nil || *status.Invalid < 0 ||
		dec.Decode(&header) != nil || header.Group == "" || header.Receipts == nil ||
		*header.Receipts < 0 || header.Unsealed == nil {
		return empty, errHistory
	}
	report := ArchiveVerification{
		Receipts: *header.Receipts, Unsealed: *header.Unsealed,
		HistoryOK: *status.HistoryOK, MissingPackets: *status.Missing, InvalidPackets: *status.Invalid,
	}
	var origin string
	var batch int64
	for range report.Receipts {
		if err := ctx.Err(); err != nil {
			return empty, err
		}
		var r archiveReceipt
		if dec.Decode(&r) != nil || r.Origin == "" || r.Tx == "" || r.Batch < 1 ||
			r.Origin < origin || (r.Origin == origin && r.Batch <= batch) || !digestName.MatchString(r.Digest) {
			return empty, errHistory
		}
		origin, batch = r.Origin, r.Batch
		data, err := s.read(r.Digest, archiveLimit)
		if err != nil {
			if _, e := s.Lstat(r.Digest + ".pgmms"); errors.Is(e, os.ErrNotExist) {
				report.MissingFiles++
			} else {
				report.InvalidFiles++
			}
		} else if !r.matches(header.Group, data) {
			report.InvalidFiles++
		} else {
			report.Verified++
		}
	}
	if dec.Decode(new(json.RawMessage)) != io.EOF {
		return empty, errHistory
	}
	report.OK = report.HistoryOK && !report.Unsealed && report.MissingPackets == 0 &&
		report.InvalidPackets == 0 && report.Verified == report.Receipts
	return report, nil
}

// The store already verified the bytes against the receipt digest. Parse
// only the envelope and event positions. Never re-encode business values.
func (r archiveReceipt) matches(group string, data []byte) bool {
	var p struct {
		Group, Origin, Tx string
		Batch             int64
		Events            []struct{ ID int64 }
		Decision          json.RawMessage
	}
	if json.Unmarshal(data, &p) != nil || p.Group != group || p.Origin != r.Origin ||
		p.Batch != r.Batch || p.Tx != r.Tx || p.Events == nil || r.Events == nil ||
		len(p.Events) != len(r.Events) {
		return false
	}
	if len(p.Events) == 0 {
		var decision struct{ Case json.RawMessage }
		return json.Unmarshal(p.Decision, &decision) == nil && len(decision.Case) > 0 &&
			decision.Case[0] == '{' && p.Tx == "decision/"+packetHash(decision.Case)
	}
	if p.Decision != nil {
		return false
	}
	for i, event := range p.Events {
		if event.ID < 1 || event.ID != r.Events[i] {
			return false
		}
	}
	return true
}
