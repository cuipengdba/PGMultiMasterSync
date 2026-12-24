package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"maps"
	"os"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/cuipengdba/PGMultiMasterSync/internal/db"
)

const usage = `pgmms-monitor | 只读巡检

  pgmms-monitor [--peers @a,@b,@c] [--format json|prometheus] [--timeout 15s]
  pgmms-monitor --help

使用 PGMMS_PEERS 或默认 @a,@b,@c，连接配置沿用 PGSERVICEFILE 和 PGPASSFILE。
设置 PGMMS_ARCHIVE 时同时检查归档盘。编号从 1 开始，与服务顺序一致。
退出码 0 表示本次采样未发现异常，1 表示有告警或检查不完整，2 表示参数错误。
本命令不启动同步，不修复数据，不能仅凭空闲状态证明工作进程存活。`

type peer struct {
	Index    int      `json:"index"`
	Readable bool     `json:"readable"`
	Alerts   []string `json:"alerts"`
	Stats    *stats   `json:"stats,omitempty"`
}

type stats struct {
	Generation      int64  `json:"generation"`
	Conflicts       int64  `json:"conflicts"`
	Waiting         int64  `json:"waiting"`
	SchemaHolds     int64  `json:"schema_holds"`
	ConversionHolds int64  `json:"conversion_holds"`
	Unrepresentable int64  `json:"unrepresentable"`
	Missing         int64  `json:"missing_packets"`
	Invalid         *int64 `json:"invalid_packets"`
	Unsealed        int64  `json:"unsealed_transactions"`
	OldestSeconds   int64  `json:"oldest_unsealed_seconds"`
	StorageBytes    int64  `json:"metadata_bytes"`
	Events          int64  `json:"outbox_events"`
}

type direction struct {
	Source int    `json:"source"`
	Target int    `json:"target"`
	State  string `json:"state"`
	Behind *int64 `json:"missing_deliveries,omitempty"`
}

type report struct {
	OK           bool             `json:"ok"`
	Timestamp    int64            `json:"timestamp_seconds"`
	Peers        []peer           `json:"peers"`
	Directions   []direction      `json:"directions"`
	ArchiveState string           `json:"archive_state"`
	Archive      *db.ArchiveSpace `json:"archive,omitempty"`
}

type observation struct {
	sample MonitorSample
	err    error
}

func (s MonitorSample) nativeReplication() bool {
	return !s.NoDirect || s.InboundSubscription
}

func inspectPeer(index int, o observation, total int) peer {
	p := peer{Index: index + 1, Alerts: []string{}}
	if o.err != nil {
		reason := "query-failed"
		switch {
		case errors.Is(o.err, errConnection):
			reason = "connection"
		case errors.Is(o.err, context.DeadlineExceeded):
			reason = "timeout"
		case errors.Is(o.err, context.Canceled):
			reason = "canceled"
		}
		p.Alerts = append(p.Alerts, reason)
		return p
	}
	s := o.sample
	p.Readable = true
	p.Stats = &stats{
		Generation: s.Generation, Conflicts: s.Conflicts, Waiting: s.Waiting, SchemaHolds: s.SchemaHolds,
		ConversionHolds: s.ConversionHolds, Unrepresentable: s.Unrepresentable, Missing: s.Missing, Invalid: s.Invalid,
		Unsealed: s.Unsealed, OldestSeconds: s.OldestSeconds, StorageBytes: s.StorageBytes, Events: s.Events,
	}
	alert := func(b bool, name string) {
		if b {
			p.Alerts = append(p.Alerts, name)
		}
	}
	alert(s.nativeReplication(), "native-replication")
	alert(!s.IdentityOK || !s.MembershipOK || s.State != "active" || len(s.Active) != total || !s.Active[s.Node] || !s.Active[s.Coordinator], "membership")
	alert(!s.LayoutOK || !s.MigrationsOK, "schema")
	alert(!s.HistoryOK || s.Through != s.Spans[s.Node].Count, "history-gap")
	alert(s.Conflicts > 0, "conflict")
	alert(s.Waiting > 0, "waiting")
	alert(s.Unrepresentable > 0, "conversion")
	alert(!s.OK && len(p.Alerts) == 0, "local-check")
	alert(s.Unsealed > 0, "unsealed")
	return p
}

// Compare sealed positions only. Local unsealed commits are counted once
// per writer. A receipt may still be waiting for a decision at the target.
func compare(a, b observation) (string, *int64) {
	if a.err != nil || b.err != nil {
		return "unknown", nil
	}
	x, y := a.sample, b.sample
	if x.Node == y.Node || x.Group != y.Group || x.Coordinator != y.Coordinator ||
		!x.IdentityOK || !y.IdentityOK || !x.Active[y.Node] || !y.Active[x.Node] ||
		!x.MembershipOK || !y.MembershipOK || !maps.Equal(x.Active, y.Active) ||
		x.Owner != y.Owner || x.Generation != y.Generation ||
		x.Retired != y.Retired || x.Retirement != y.Retirement {
		return "identity-mismatch", nil
	}
	if x.nativeReplication() || y.nativeReplication() {
		return "native-replication", nil
	}
	if x.Manifest != y.Manifest {
		return "schema-mismatch", nil
	}
	if !x.HistoryOK || !y.HistoryOK || x.Through != x.Spans[x.Node].Count || y.Through != y.Spans[y.Node].Count {
		return "history-gap", nil
	}
	// A retired writer no longer has its own direction. Its history was
	// frozen before retirement and must match on both surviving writers.
	if x.Retired != "" {
		a, b := x.Spans[x.Retired], y.Spans[x.Retired]
		if a.Count != b.Count {
			return "history-gap", nil
		}
		if a.Digest != b.Digest {
			return "history-diverged", nil
		}
	}
	from, received := x.Spans[x.Node], y.Spans[x.Node]
	delta := from.Count - received.Count
	switch {
	case delta < 0:
		return "receiver-ahead", nil
	case delta > 0:
		return "behind", &delta
	case from.Digest != received.Digest:
		return "history-diverged", nil
	default:
		return "current", &delta
	}
}

func evaluate(obs []observation) report {
	r := report{OK: true, Timestamp: time.Now().Unix(), ArchiveState: "disabled"}
	for i, o := range obs {
		p := inspectPeer(i, o, len(obs))
		if len(p.Alerts) > 0 {
			r.OK = false
		}
		r.Peers = append(r.Peers, p)
		for j, t := range obs {
			if i == j {
				continue
			}
			state, delta := compare(o, t)
			if state != "current" {
				r.OK = false
			}
			r.Directions = append(r.Directions, direction{i + 1, j + 1, state, delta})
		}
	}
	return r
}

func (r *report) archive(path string) {
	space, err := db.CheckArchiveSpace(path)
	if err != nil {
		r.OK = false
		r.ArchiveState = "unavailable"
		return
	}
	r.Archive = &space
	r.ArchiveState = space.Level
	if space.Level != "ok" {
		r.OK = false
	}
}

type reader func(context.Context, string) (MonitorSample, error)

func parallel(count int, work func(int)) {
	jobs := make(chan int, count)
	for i := range count {
		jobs <- i
	}
	close(jobs)
	var wg sync.WaitGroup
	for range min(4, count) {
		wg.Go(func() {
			for i := range jobs {
				work(i)
			}
		})
	}
	wg.Wait()
}

func collect(ctx context.Context, peers []string, read reader) []observation {
	out := make([]observation, len(peers))
	parallel(len(peers), func(i int) {
		if err := ctx.Err(); err != nil {
			out[i].err = err
			return
		}
		out[i].sample, out[i].err = read(ctx, peers[i])
	})
	return out
}

var endpoint = regexp.MustCompile("^@?[a-zA-Z_][a-zA-Z0-9_-]{0,62}$")

func run(ctx context.Context, args []string, stdout, stderr io.Writer, read reader) int {
	def, configured := os.LookupEnv("PGMMS_PEERS")
	if !configured {
		def = "@a,@b,@c"
	}
	f := flag.NewFlagSet("pgmms-monitor", flag.ContinueOnError)
	f.SetOutput(io.Discard)
	list := f.String("peers", def, "peer list")
	format := f.String("format", "json", "json or prometheus")
	limit := f.Duration("timeout", 15*time.Second, "database sampling deadline")
	err := f.Parse(args)
	if errors.Is(err, flag.ErrHelp) {
		fmt.Fprintln(stdout, usage)
		return 0
	}
	names := strings.Split(*list, ",")
	valid := err == nil && f.NArg() == 0 && len(names) >= 2 && *limit >= time.Second &&
		(*format == "json" || *format == "prometheus")
	seen := map[string]bool{}
	for _, name := range names {
		if !endpoint.MatchString(name) || seen[name] {
			valid = false
		}
		seen[name] = true
	}
	if !valid {
		fmt.Fprintln(stderr, "参数错误。请使用 pgmms-monitor --help 查看服务名、格式和超时设置。")
		return 2
	}
	ctx, cancel := context.WithTimeout(ctx, *limit)
	defer cancel()
	obs := collect(ctx, names, read)
	result := evaluate(obs)
	verifyPrefixes(ctx, names, obs, &result, readPrefixes)
	if path, ok := os.LookupEnv("PGMMS_ARCHIVE"); ok {
		result.archive(path)
	}
	if *format == "prometheus" {
		_, err = io.WriteString(stdout, result.prometheus())
	} else {
		err = json.NewEncoder(stdout).Encode(result)
	}
	if err != nil || !result.OK {
		return 1
	}
	return 0
}

func main() {
	os.Exit(run(context.Background(), os.Args[1:], os.Stdout, os.Stderr, ReadMonitorSample))
}
