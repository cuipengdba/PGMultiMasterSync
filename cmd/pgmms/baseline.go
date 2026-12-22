package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"time"

	"github.com/cuipengdba/PGMultiMasterSync/internal/db"
)

func baseline(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	f := flag.NewFlagSet("baseline", flag.ContinueOnError)
	f.SetOutput(io.Discard)
	list := f.String("peers", "", "all active members")
	dir := f.String("dir", os.Getenv("PGMMS_ARCHIVE"), "private directory")
	check := f.String("check", "", "saved baseline digest")
	err := f.Parse(args)
	if err == flag.ErrHelp {
		fmt.Fprintln(stdout, help)
		return 0
	}
	requested := false
	f.Visit(func(field *flag.Flag) {
		if field.Name == "check" {
			requested = true
		}
	})
	group, ok := peers(*list)
	if err != nil || f.NArg() != 0 || !ok || !filepath.IsAbs(*dir) || (requested && !inviteToken.MatchString(*check)) {
		fmt.Fprintln(stderr, "baseline 需要全部活动成员和私有目录，--check 需要已有基线的 SHA-256")
		return 2
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()
	report, err := db.Baseline(ctx, group, *dir, *check)
	if err != nil {
		fmt.Fprintln(stderr, err)
		return 1
	}
	if json.NewEncoder(stdout).Encode(report) != nil || !report.OK {
		return 1
	}
	return 0
}
