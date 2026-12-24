package main

import (
	"bytes"
	"context"
	_ "embed"
	"encoding/json"
	"errors"
	"io"
	"os/exec"
	"strings"

	query "github.com/cuipengdba/PGMultiMasterSync/internal/db/sql"
)

var errConnection = errors.New("database connection failed")

// MonitorSample contains internal identifiers for comparison only. The monitor
// projects it onto numbered peers and never serializes the raw status response.
type MonitorSample struct {
	OK                                             bool
	Node                                           string `json:"node_id"`
	IdentityOK                                     bool   `json:"identity_ok"`
	HistoryOK                                      bool   `json:"history_ok"`
	LayoutOK                                       bool   `json:"layout_ok"`
	MigrationsOK                                   bool   `json:"migrations_ok"`
	NoDirect                                       bool   `json:"no_direct_pgactive"`
	InboundSubscription                            bool   `json:"inbound_subscription"`
	State                                          string `json:"local_state"`
	Generation                                     int64
	Conflicts, Waiting, Unrepresentable, Events    int64
	Missing                                        int64  `json:"missing_packets"`
	Invalid                                        *int64 `json:"invalid_packets"`
	SchemaHolds                                    int64  `json:"schema_holds"`
	ConversionHolds                                int64  `json:"conversion_holds"`
	Group, Coordinator, Owner, Manifest            string
	Active                                         map[string]bool
	Unsealed, OldestSeconds, StorageBytes, Through int64
	Spans                                          map[string]struct {
		Count  int64
		Digest string
	}
}

//go:embed monitor.sql
var monitorSQL []byte

func ReadMonitorSample(ctx context.Context, database string) (MonitorSample, error) {
	// Splice both SELECTs into the same read-only snapshot. Refuse a changed
	// transaction boundary rather than accidentally polling in autocommit.
	status := query.Status
	body, ok := bytes.CutSuffix(bytes.TrimSpace(status), []byte("COMMIT;"))
	if !ok || !bytes.HasPrefix(body, []byte("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;")) {
		return MonitorSample{}, errors.New("unexpected status transaction")
	}
	data, err := queryMonitor(ctx, database, io.MultiReader(bytes.NewReader(body), bytes.NewReader(monitorSQL)))
	if err != nil {
		return MonitorSample{}, err
	}
	return decodeMonitor(data)
}

func queryMonitor(ctx context.Context, database string, input io.Reader) ([]byte, error) {
	if strings.HasPrefix(database, "@") {
		database = "service=" + database[1:]
	}
	cmd := exec.CommandContext(ctx, "psql", "-X", "-w", "-qAt", "-v", "ON_ERROR_STOP=1", "-d", database, "-f", "-")
	cmd.Stdin = input
	// Discard psql diagnostics even on SQL errors. They may include row data.
	cmd.Stderr = io.Discard
	data, err := cmd.Output()
	if err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		var exit *exec.ExitError
		if errors.As(err, &exit) && exit.ExitCode() == 2 {
			return nil, errConnection
		}
		return nil, errors.New("monitor query failed")
	}
	return data, nil
}

func decodeMonitor(data []byte) (MonitorSample, error) {
	dec := json.NewDecoder(bytes.NewReader(data))
	var sample MonitorSample
	if dec.Decode(&sample) != nil || dec.Decode(&sample) != nil || dec.Decode(new(any)) != io.EOF ||
		sample.Node == "" || sample.Group == "" || sample.Coordinator == "" ||
		sample.Manifest == "" || sample.Active == nil || sample.Spans == nil ||
		sample.StorageBytes <= 0 || sample.Unsealed < 0 || sample.OldestSeconds < 0 ||
		sample.Through < 0 || sample.Invalid != nil && *sample.Invalid < 0 {
		return MonitorSample{}, errors.New("invalid monitoring response")
	}
	if sample.Invalid == nil || *sample.Invalid != 0 {
		sample.HistoryOK = false
	}
	for _, span := range sample.Spans {
		if span.Count < 1 || !validDigest(span.Digest) {
			return MonitorSample{}, errors.New("invalid packet inventory")
		}
	}
	return sample, nil
}
