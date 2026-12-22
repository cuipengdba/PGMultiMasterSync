package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"math/rand/v2"
	"os"
	"path/filepath"
	"slices"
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
	RetryAfterMS  int64      `json:"retry_after_ms,omitempty"`
	BaselineRetry bool       `json:"baseline_retry,omitempty"`
	Left          string     `json:"left"`
	Right         string     `json:"right"`
	State         string     `json:"state"`
	Reason        string     `json:"reason,omitempty"`
	ElapsedMS     int64      `json:"elapsed_ms"`
	Result        *db.Result `json:"result,omitempty"`
}

type reconnect struct {
	limit time.Duration
	after time.Time
}

type retrySchedule map[[2]string]reconnect

// Defer only the affected pair. The next ordinary poll after the deadline
// attempts the connection again. A one-shot run has no persistent schedule.
func (s retrySchedule) record(key [2]string, reason string) {
	if s == nil {
		return
	}
	if reason != "connection" {
		delete(s, key)
		return
	}
	limit := min(time.Minute, max(2*time.Second, 2*s[key].limit))
	delay := limit/2 + rand.N(limit/2)
	s[key] = reconnect{limit, time.Now().Add(delay)}
}

// A failed pair cannot stop reconciliation between the other live members.
// Run the founder first so existing peers can learn about new admissions.
func round(ctx context.Context, endpoints []string, sync pairSync, schedule retrySchedule) ([]linkReport, bool) {
	var report []linkReport
	ok := true
	for i, left := range endpoints {
		for _, right := range endpoints[i+1:] {
			if ctx.Err() != nil {
				return report, false
			}
			key := [2]string{left, right}
			if pending, exists := schedule[key]; exists {
				if remaining := time.Until(pending.after); remaining > 0 {
					report = append(report, linkReport{
						Left: left, Right: right, State: "retry", Reason: "connection",
						RetryAfterMS: (remaining + time.Millisecond - 1).Milliseconds(),
					})
					ok = false
					continue
				}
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
			schedule.record(key, item.Reason)
			report = append(report, item)
		}
	}
	return report, ok
}

// Keep the first round's successful and pending links visible. A successful
// retry must not conceal a direct fallback on an earlier relay connection.
func repairRound(ctx context.Context, peers []string, id string, reports []linkReport, syncPair pairSync, stderr io.Writer) bool {
	needs := func(r linkReport) bool {
		return r.State == "retry" && (r.Reason == "history-gap" || r.Reason == "archive-unavailable")
	}
	if !slices.ContainsFunc(reports, needs) {
		return false
	}
	work, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()
	n, err := db.PrepareRecovery(work, peers, os.Getenv("PGMMS_ARCHIVE"), id)
	if err != nil {
		if db.RetryReason(err) == "archive-space" {
			for i, r := range reports {
				if needs(r) {
					reports[i].Reason = "archive-space"
				}
			}
			fmt.Fprintln(stderr, "归档空间不足，已保留历史，等待重试")
			return false
		}
		fmt.Fprintln(stderr, "基线证据不足或不可用，保留缺口并等待重试")
		return false
	}
	fmt.Fprintf(stderr, "已按基线核验并归档 %d 个原始事务包\n", n)
	ok := true
	for i, r := range reports {
		if needs(r) {
			retry, success := round(ctx, []string{r.Left, r.Right}, syncPair, nil)
			if !success {
				ok = false
			}
			if len(retry) == 1 {
				reports[i] = retry[0]
				reports[i].ElapsedMS += r.ElapsedMS
				reports[i].BaselineRetry = true
			}
		} else if r.State != "ok" {
			ok = false
		}
	}
	return ok && ctx.Err() == nil
}

func supervise(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	f := flag.NewFlagSet("run", flag.ContinueOnError)
	f.SetOutput(io.Discard)
	list := f.String("peers", "", "comma-separated libpq services or local databases")
	via := f.String("via", "", "corresponding pgactive transport services")
	interval := f.Duration("interval", 10*time.Second, "delay between rounds")
	once := f.Bool("once", false, "stop after one round")
	base := f.String("baseline", os.Getenv("PGMMS_BASELINE"), "baseline digest for verified recovery")
	err := f.Parse(args)
	if err == flag.ErrHelp {
		fmt.Fprintln(stdout, help)
		return 0
	}
	names, valid := peers(*list)
	requested := *base != ""
	f.Visit(func(field *flag.Flag) {
		if field.Name == "baseline" {
			requested = true
		}
	})
	if requested && (!inviteToken.MatchString(*base) || !filepath.IsAbs(os.Getenv("PGMMS_ARCHIVE"))) {
		fmt.Fprintln(stderr, "基线恢复需要 64 位小写基线摘要和 PGMMS_ARCHIVE 私有目录")
		return 2
	}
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
	var schedule retrySchedule
	if !*once {
		schedule = make(retrySchedule)
	}
	for {
		report, ok := round(ctx, names, syncPair, schedule)
		if !ok && *base != "" && ctx.Err() == nil {
			ok = repairRound(ctx, names, *base, report, syncPair, stderr)
		}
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
