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
	if err := f.Parse(args); err != nil || f.NArg() != 1 || !endpoint(*local) {
		if err == flag.ErrHelp {
			fmt.Fprintln(stdout, help)
			return 0
		}
		fmt.Fprintln(stderr, "用法 pgmms migrate --db @a 001-items.sql")
		return 2
	}
	file, err := os.Open(f.Arg(0))
	if err != nil {
		fmt.Fprintln(stderr, "无法打开迁移文件")
		return 1
	}
	defer file.Close()
	ctx, cancel := context.WithTimeout(ctx, 60*time.Second)
	defer cancel()
	report, err := db.Migrate(ctx, *local, filepath.Base(f.Arg(0)), file)
	if err != nil {
		fmt.Fprintln(stderr, err)
		return 1
	}
	fmt.Fprintln(stdout, string(report))
	return 0
}
