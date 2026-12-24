package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strings"
	"testing"
)

func fixture(t *testing.T, id string, count int) MonitorSample {
	t.Helper()
	status := fmt.Sprintf(`{"ok":true,"node_id":"%s","history_ok":true,"invalid_packets":0,"local_state":"active","identity_ok":true,
    "no_direct_pgactive":true,"layout_ok":true,"migrations_ok":true,"database":"secret-db","tables":[{"name":"secret-row"}]}`, id)
	position := 0
	if id == "secret-A" {
		position = count
	}
	spans := "{}"
	if count > 0 {
		spans = fmt.Sprintf(`{"secret-A":{"count":%d,"digest":"%s"}}`, count, strings.Repeat("1", 64))
	}
	more := fmt.Sprintf(`{"group":"secret-group","coordinator":"secret-A","active":{"secret-A":true,"secret-B":true},"manifest":"secret-schema","through":%d,"storagebytes":8192,"spans":%s}`, position, spans)
	got, err := decodeMonitor([]byte(status + "\n" + more + "\n"))
	if err != nil {
		t.Fatal(err)
	}
	return got
}

func TestPacketIntegritySample(t *testing.T) {
	for _, count := range []string{"0", "2", "null", "-1"} {
		data := fmt.Sprintf(`{"ok":true,"history_ok":true,"node_id":"test","invalid_packets":%s}
{"group":"g","coordinator":"test","active":{},"manifest":"digest","spans":{},"storagebytes":1}`, count)
		s, err := decodeMonitor([]byte(data))
		if count == "-1" {
			if err == nil {
				t.Fatal("accepted negative invalid packet count")
			}
			continue
		}
		if err != nil || s.HistoryOK != (count == "0") {
			t.Fatalf("invalid_packets=%s history=%v err=%v", count, s.HistoryOK, err)
		}
		metrics := evaluate([]observation{{sample: s}}).prometheus()
		prefix := `pgmms_invalid_packets{peer="1"} `
		if count == "null" {
			if strings.Contains(metrics, prefix) {
				t.Fatal("reported an unknown count")
			}
		} else if !strings.Contains(metrics, prefix+count+"\n") {
			t.Fatalf("missing count %s", count)
		}
	}
}

func TestStates(t *testing.T) {
	for _, tc := range []struct {
		state          string
		source, target int
		change         func(*MonitorSample)
	}{
		{"current", 1, 1, nil},
		{"behind", 2, 1, nil},
		{"receiver-ahead", 0, 1, nil},
		{"history-gap", 1, 1, func(b *MonitorSample) { b.HistoryOK = false }},
		{"history-diverged", 1, 1, func(b *MonitorSample) {
			s := b.Spans["secret-A"]
			s.Digest = strings.Repeat("2", 64)
			b.Spans["secret-A"] = s
		}},
		{"schema-mismatch", 1, 1, func(b *MonitorSample) { b.Manifest = "other" }},
		{"identity-mismatch", 1, 1, func(b *MonitorSample) { b.Generation = 2 }},
		{"identity-mismatch", 1, 1, func(b *MonitorSample) { b.Group = "other" }},
		{"identity-mismatch", 1, 1, func(b *MonitorSample) { b.Node = "secret-A" }},
		{"identity-mismatch", 1, 1, func(b *MonitorSample) { delete(b.Active, "secret-A") }},
	} {
		a, b := fixture(t, "secret-A", tc.source), fixture(t, "secret-B", tc.target)
		if tc.change != nil {
			tc.change(&b)
		}
		result := evaluate([]observation{{sample: a}, {sample: b}})
		d := result.Directions[0]
		if d.State != tc.state || result.OK != (tc.state == "current") {
			t.Errorf("want %s, got %v", tc.state, d)
		}
		switch d.State {
		case "current", "behind":
			if d.Behind == nil || *d.Behind != int64(tc.source-tc.target) {
				t.Error("wrong backlog")
			}
		default:
			if d.Behind != nil {
				t.Error("invented backlog")
			}
		}
	}
}

func TestPrivacyAndFailure(t *testing.T) {
	a, b := fixture(t, "secret-A", 1), fixture(t, "secret-B", 1)
	a.Unsealed = 2
	a.Conflicts = 1
	a.Waiting = 3
	for _, obs := range [][]observation{
		{{sample: a}, {sample: b}},
		{{sample: a}, {err: errors.New("secret-server: secret-credential")}},
		{{sample: a}, {err: errConnection}},
		{{sample: a}, {err: context.DeadlineExceeded}},
	} {
		r := evaluate(obs)
		enc, err := json.Marshal(r)
		if err != nil || r.OK || strings.Contains(string(enc)+r.prometheus(), "secret-") {
			t.Fatal("unsafe or falsely healthy output")
		}
		if obs[1].err != nil && (r.Peers[1].Stats != nil || r.Directions[0].Behind != nil ||
			strings.Contains(r.prometheus(), `pgmms_missing_deliveries{`)) {
			t.Fatal("offline target reported zero lag")
		}
	}
}

func TestCLI(t *testing.T) {
	t.Setenv("PGMMS_PEERS", "@secret-a,@secret-b")
	if old, set := os.LookupEnv("PGMMS_ARCHIVE"); set {
		if err := os.Unsetenv("PGMMS_ARCHIVE"); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { os.Setenv("PGMMS_ARCHIVE", old) })
	}
	peers := map[string]MonitorSample{"@secret-a": fixture(t, "secret-A", 1), "@secret-b": fixture(t, "secret-B", 1)}
	read := func(_ context.Context, name string) (MonitorSample, error) { return peers[name], nil }
	for _, tc := range []struct {
		args  []string
		code  int
		match string
	}{
		{nil, 0, `"ok":true`},
		{[]string{"--format", "prometheus"}, 0, `pgmms_missing_deliveries{source="1",target="2"} 0`},
		{[]string{"--help"}, 0, "PGMMS_PEERS"},
		{[]string{"--peers", "@secret-a,@secret-a"}, 2, ""},
		{[]string{"--peers", "@secret-a,postgresql://secret-password@host"}, 2, ""},
		{[]string{"--timeout", "0s"}, 2, ""},
		{[]string{"--format", "invalid"}, 2, ""},
	} {
		var out, diag bytes.Buffer
		code := run(context.Background(), tc.args, &out, &diag, read)
		if code != tc.code || !strings.Contains(out.String(), tc.match) || strings.Contains(out.String()+diag.String(), "secret-") {
			t.Errorf("invalid CLI result for %v: exit %d", tc.args, code)
		}
	}
	t.Setenv("PGMMS_ARCHIVE", "relative-secret-dir")
	var out bytes.Buffer
	if run(context.Background(), nil, &out, &out, read) != 1 || !strings.Contains(out.String(), `"archive_state":"unavailable"`) {
		t.Fatal("archive check")
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	result := collect(ctx, []string{"a", "b"}, nil)
	if len(result) != 2 || result[0].err != context.Canceled || result[1].err != context.Canceled {
		t.Fatal("incomplete cancellation report")
	}
}

func TestMalformedInputs(t *testing.T) {
	for _, bad := range []string{"", "null", "{} {}", "{} []", "[] {}", "{}", "invalid JSON"} {
		if _, err := decodeMonitor([]byte(bad)); err == nil {
			t.Errorf("accepted %q", bad)
		}
	}
}
