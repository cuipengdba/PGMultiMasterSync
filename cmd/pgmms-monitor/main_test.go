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
	status := fmt.Sprintf(`{"ok":true,"node_id":"%s","history_ok":true,"invalid_packets":0,"local_state":"active","identity_ok":true,"membership_ok":true,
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

func TestBlockedManifest(t *testing.T) {
	for _, clear := range []bool{false, true} {
		data := fmt.Sprintf(`{"node_id":"test","no_direct_pgactive":%t}
{"group":"g","coordinator":"test","active":{},"manifest":null,"spans":{},"storagebytes":1}`, clear)
		s, err := decodeMonitor([]byte(data))
		if clear && err == nil {
			t.Fatal("accepted missing manifest without pgactive")
		}
		if !clear && (err != nil || !s.nativeReplication()) {
			t.Fatalf("lost pgactive alert: %v", err)
		}
	}
}

func TestNativeReplicationDirections(t *testing.T) {
	for _, inbound := range []bool{false, true} {
		a, b, c := fixture(t, "secret-A", 2), fixture(t, "secret-B", 1), fixture(t, "secret-C", 1)
		for _, s := range []*MonitorSample{&a, &b, &c} {
			s.Active["secret-C"] = true
		}
		a.NoDirect, a.InboundSubscription = inbound, inbound
		r := evaluate([]observation{{sample: a}, {sample: b}, {sample: c}})
		if r.OK || len(r.Peers[0].Alerts) != 1 || r.Peers[0].Alerts[0] != "native-replication" ||
			len(r.Peers[1].Alerts)+len(r.Peers[2].Alerts) != 0 || len(r.Directions) != 6 {
			t.Fatalf("unexpected replication alerts: %+v", r)
		}
		for _, d := range r.Directions {
			if d.Source == 1 || d.Target == 1 {
				if d.State != "native-replication" || d.Behind != nil {
					t.Errorf("reported progress through blocked peer: %+v", d)
				}
			} else if d.State != "current" || d.Behind == nil || *d.Behind != 0 {
				t.Errorf("lost progress between unaffected peers: %+v", d)
			}
		}
	}
}

func TestRetiredWriter(t *testing.T) {
	for _, tc := range []struct {
		name, want string
		change     func(*MonitorSample)
	}{
		{"matching", "current", nil},
		{"local state", "identity-mismatch", func(b *MonitorSample) { b.MembershipOK = false }},
		{"wrong actor", "identity-mismatch", func(b *MonitorSample) { b.Retired = "secret-D" }},
		{"other retirement", "identity-mismatch", func(b *MonitorSample) { b.Retirement = "secret-other" }},
		{"extra writer", "identity-mismatch", func(b *MonitorSample) { b.Active["secret-D"] = true }},
		{"absent", "history-gap", func(b *MonitorSample) { delete(b.Spans, b.Retired) }},
		{"short", "history-gap", func(b *MonitorSample) {
			v := b.Spans[b.Retired]
			v.Count--
			b.Spans[b.Retired] = v
		}},
		{"fork", "history-diverged", func(b *MonitorSample) {
			v := b.Spans[b.Retired]
			v.Digest = strings.Repeat("a", 64)
			b.Spans[b.Retired] = v
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			a, b := fixture(t, "secret-A", 2), fixture(t, "secret-B", 2)
			for _, s := range []*MonitorSample{&a, &b} {
				s.Owner, s.Generation = "secret-owner", 2
				s.Retired, s.Retirement = "secret-C", "secret-job"
				s.Spans[s.Retired] = s.Spans["secret-A"]
			}
			if tc.change != nil {
				tc.change(&b)
			}
			r := evaluate([]observation{{sample: a}, {sample: b}})
			if r.OK != (tc.want == "current") || len(r.Directions) != 2 {
				t.Fatal("wrong retirement status")
			}
			for _, d := range r.Directions {
				if d.State != tc.want || (d.Behind != nil) != r.OK {
					t.Fatal("incorrect retirement direction", d)
				}
			}
			data, err := json.Marshal(r)
			if err != nil || strings.Contains(string(data)+r.prometheus(), "secret-") {
				t.Fatal("private retirement data in output")
			}
		})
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
