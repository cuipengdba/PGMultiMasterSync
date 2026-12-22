package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"time"

	"github.com/cuipengdba/PGMultiMasterSync/internal/db"
)

func migrate(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	f := flag.NewFlagSet("migrate", flag.ContinueOnError)
	f.SetOutput(io.Discard)
	local := f.String("db", "", "coordinator")
	stage := f.Bool("stage", false, "keep the source column while checking incompatible values")
	withdraw := f.Bool("withdraw", false, "withdraw a staged plan by name")
	if err := f.Parse(args); err != nil || f.NArg() != 1 || !endpoint(*local) || (*stage && *withdraw) {
		if err == flag.ErrHelp {
			fmt.Fprintln(stdout, help)
			return 0
		}
		fmt.Fprintln(stderr, "用法 pgmms migrate --db @a [--stage | --withdraw] 001-items.sql")
		return 2
	}
	var input io.Reader
	if !*withdraw {
		file, err := os.Open(f.Arg(0))
		if err != nil {
			fmt.Fprintln(stderr, "无法打开迁移文件")
			return 1
		}
		defer file.Close()
		input = file
	}
	ctx, cancel := context.WithTimeout(ctx, 60*time.Second)
	defer cancel()
	var report []byte
	var err error
	name := filepath.Base(f.Arg(0))
	switch {
	case *stage:
		report, err = db.Stage(ctx, *local, name, input)
	case *withdraw:
		report, err = db.Withdraw(ctx, *local, name)
	default:
		report, err = db.Migrate(ctx, *local, name, input)
	}
	if err != nil {
		fmt.Fprintln(stderr, err)
		return 1
	}
	fmt.Fprintln(stdout, string(report))
	return 0
}
