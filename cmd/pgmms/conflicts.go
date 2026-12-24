package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"regexp"
	"time"

	"github.com/cuipengdba/PGMultiMasterSync/internal/db"
)

var caseID = regexp.MustCompile("^[a-f0-9]{64}$")

func review(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	f := flag.NewFlagSet(args[0], flag.ContinueOnError)
	f.SetOutput(io.Discard)
	database := f.String("db", "", "business database")
	var id, keep string
	resolve := args[0] == "resolve"
	if resolve {
		f.StringVar(&id, "conflict", "", "case ID")
		f.StringVar(&keep, "keep", "", "branch label")
	} else {
		f.StringVar(&id, "export", "", "export conflict branches, a held transaction or one quarantined packet")
	}
	if err := f.Parse(args[1:]); err == flag.ErrHelp {
		fmt.Fprintln(stdout, help)
		return 0
	} else if err != nil || !endpoint(*database) || f.NArg() != 0 ||
		(resolve && !nodeName.MatchString(keep)) || ((resolve || f.NFlag() > 1) && !caseID.MatchString(id)) {
		fmt.Fprintln(stderr, "请检查 --db、冲突编号和保留的节点名称，参见 pgmms help")
		return 2
	}
	ctx, cancel := context.WithTimeout(ctx, time.Minute)
	defer cancel()
	result, err := db.Review(ctx, *database, id, keep)
	if err != nil {
		fmt.Fprintln(stderr, "操作未确认。请检查节点、权限和版本，再用 conflicts 核对当前分支。只有发起节点可裁决。")
		return 1
	}
	if _, err = fmt.Fprintln(stdout, string(result)); err != nil {
		return 1
	}
	return 0
}
