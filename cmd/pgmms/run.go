package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"strings"
	"time"

	"github.com/cuipengdba/PGMultiMasterSync/internal/db"
)

type pairSync func(context.Context, string, string) (db.Result, error)

func peers(s string) ([]string, bool) {
	names := strings.Split(s, ",")
	if len(names) < 2 {
		return nil, false
	}
	seen := map[string]bool{}
	for _, v := range names {
		if !endpoint(v) || seen[v] {
			return nil, false
		}
		seen[v] = true
	}
	return names, true
}

type linkReport struct {
	Left      string     `json:"left"`
	Right     string     `json:"right"`
	State     string     `json:"state"`
	Reason    string     `json:"reason,omitempty"`
	ElapsedMS int64      `json:"elapsed_ms"`
	Result    *db.Result `json:"result,omitempty"`
}

// A failed pair cannot stop reconciliation between the other live members.
// Run the founder first so existing peers can learn about new admissions.
func round(ctx context.Context, endpoints []string, sync pairSync) ([]linkReport, bool) {
	var report []linkReport
	ok := true
	for i, left := range endpoints {
		for _, right := range endpoints[i+1:] {
			if ctx.Err() != nil {
				return report, false
			}
			c, cancel := context.WithTimeout(ctx, 2*time.Minute)
			start := time.Now()
			result, err := sync(c, left, right)
			elapsed := time.Since(start).Milliseconds()
			cancel()
			item := linkReport{Left: left, Right: right, State: "ok", ElapsedMS: elapsed}
			if err != nil {
				item.State = "retry"
				item.Reason = db.RetryReason(err)
				ok = false
			} else {
				item.Result = &result
				if !result.OK {
					item.State = "pending"
					ok = false
				}
			}
			report = append(report, item)
		}
	}
	return report, ok
}

func supervise(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	f := flag.NewFlagSet("run", flag.ContinueOnError)
	f.SetOutput(io.Discard)
	list := f.String("peers", "", "comma-separated libpq services or local databases")
	via := f.String("via", "", "corresponding pgactive transport services")
	interval := f.Duration("interval", 10*time.Second, "delay between rounds")
	once := f.Bool("once", false, "stop after one round")
	err := f.Parse(args)
	if err == flag.ErrHelp {
		fmt.Fprintln(stdout, help)
		return 0
	}
	names, valid := peers(*list)
	if err != nil || !valid || f.NArg() != 0 || *interval < time.Second {
		fmt.Fprintln(stderr, "run 需要 --peers @a,@b[,@c]，轮询间隔至少 1s")
		return 2
	}
	syncPair := db.Sync
	if *via != "" {
		relays, ok := peers(*via)
		if !ok || len(relays) != len(names) {
			fmt.Fprintln(stderr, "--via 应为每个业务库指定一个独立传输库")
			return 2
		}
		connections := map[string]string{}
		for i, n := range names {
			for _, r := range relays {
				if n == r {
					fmt.Fprintln(stderr, "业务库与传输库不能重用")
					return 2
				}
			}
			connections[n] = relays[i]
		}
		syncPair = func(ctx context.Context, a, b string) (db.Result, error) {
			return db.SyncVia(ctx, a, b, db.RelayPair{Sender: connections[a], Receiver: connections[b]})
		}
	}
	for {
		report, ok := round(ctx, names, syncPair)
		if ctx.Err() != nil && !*once {
			return 0
		}
		// Keep completed and interrupted pairs for the caller's diagnostics.
		if report == nil {
			report = []linkReport{}
		}
		if json.NewEncoder(stdout).Encode(report) != nil {
			return 1
		}
		if *once {
			if ok && ctx.Err() == nil {
				return 0
			}
			return 1
		}
		select {
		case <-ctx.Done():
			return 0
		case <-time.After(*interval):
		}
	}
}
