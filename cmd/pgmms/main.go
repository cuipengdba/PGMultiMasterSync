// pgmms manages PostgreSQL 18 change capture.
package main

import (
	"context"

	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"regexp"
	"strings"
	"syscall"
	"time"

	"github.com/cuipengdba/PGMultiMasterSync/internal/db"
)

const version = "1.0.0-dev"
const help = `PGMultiMasterSync | 多主同步预览版

  pgmms doctor --db shop [--table public.items]
  pgmms init   --db shop --node A --table public.items
  pgmms status --db shop
  pgmms join --check --db replica --from shop
  pgmms invite --db shop
  pgmms join --db replica --from shop --node B < invite.txt
  pgmms join --verify --db replica --from shop --node B
  pgmms sync --db shop --peer replica
  pgmms migrate --db @a [--stage] 001-items.sql
  pgmms migrate --db @a --withdraw 001-items.sql
  pgmms archive --db @a [--verify] [--dir /private/archive]
  pgmms archive --space [--dir /private/archive]
  pgmms baseline --peers @a,@b,@c [--dir /private/baselines] [--check SHA256]
  pgmms run --peers @a,@b,@c [--via @ta,@tb,@tc] [--baseline SHA256] [--once] [--interval 10s]
  pgmms conflicts --db @a [--export CASE_ID_OR_HOLD_ID_OR_PACKET_ID]
  pgmms resolve --db @a --conflict CASE_ID --keep NODE
  pgmms version

使用 psql 和标准 PGHOST、PGPORT、PGUSER、PGPASSFILE 连接参数。
join 需要空库。sync 执行一轮双向同步，远端可使用 @服务名。
设置 PGMMS_ARCHIVE 指向已有私有目录，sync 和 run 将归档新传输并尝试修复缺包。
run 可用 --baseline 或 PGMMS_BASELINE 指定归档目录中的共同基线，用于核验缺失事务。
archive 校验并补存已有封包。目录绝对路径，权限 0700，仅支持 Linux。
archive --verify 只读核对回执和归档文件，不补写或恢复。
archive --space 仅读取归档盘容量。块或 inode 预计使用率达到 95% 时暂停创建新文件。
托管组用 deploy/pgactive/managed.sh 统一运行。status 可检查成员状态和控制器代次。
仅发起节点可裁决。--export 会输出敏感原始事务与相关结构，请重定向至受保护文件。`

var (
	dbName    = regexp.MustCompile(`^[a-zA-Z_][a-zA-Z0-9_-]{0,62}$`)
	nodeName  = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,62}$`)
	qualified = regexp.MustCompile(`^[a-z_][a-z0-9_]{0,62}\.[a-z_][a-z0-9_]{0,62}$`)
)

func parse(args []string) (db.Request, error) {
	r := db.Request{Command: args[0]}
	f := flag.NewFlagSet("pgmms "+r.Command, flag.ContinueOnError)
	f.SetOutput(io.Discard)
	f.StringVar(&r.Database, "db", "", "database")
	if r.Command == "init" || r.Command == "doctor" {
		f.StringVar(&r.Table, "table", "", "schema.table")
	}
	if r.Command == "init" {
		f.StringVar(&r.Node, "node", "", "node name")
	}
	if err := f.Parse(args[1:]); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return r, flag.ErrHelp
		}
		return r, errors.New("不支持的参数或缺少参数值，请查看 pgmms help")
	}
	if f.NArg() != 0 {
		return r, errors.New("存在多余参数，请查看 pgmms help")
	}
	if !endpoint(r.Database) {
		return r, errors.New("--db 需要简单数据库名或 @服务名，不接受连接串")
	}
	if r.Command == "init" && !nodeName.MatchString(r.Node) {
		return r, errors.New("--node 需要 1 至 63 位节点名称，以字母或数字开头")
	}
	if r.Table != "" || r.Command == "init" {
		schema, _, _ := strings.Cut(r.Table, ".")
		if !qualified.MatchString(r.Table) || strings.HasPrefix(schema, "pg_") || schema == "pgactive" || schema == "pgmms" || schema == "information_schema" {
			return r, errors.New("--table 需要小写、带业务模式的表名，例如 public.items")
		}
	}
	return r, nil
}

func run(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		fmt.Fprintln(stdout, help)
		return 0
	}
	switch args[0] {
	case "help", "-h", "--help":
		fmt.Fprintln(stdout, help)
		return 0
	case "version", "--version":
		fmt.Fprintln(stdout, "pgmms", version)
		return 0
	case "baseline":
		return baseline(ctx, args[1:], stdout, stderr)
	case "migrate":
		return migrate(ctx, args[1:], stdout, stderr)
	case "run":
		return supervise(ctx, args[1:], stdout, stderr)
	case "conflicts", "resolve":
		return review(ctx, args, stdout, stderr)
	case "invite", "join", "sync", "archive":
		return network(ctx, args, os.Stdin, stdout, stderr)
	case "doctor", "init", "status":
	default:
		fmt.Fprintln(stderr, "未知命令，请查看 pgmms help")
		return 2
	}
	r, err := parse(args)
	if errors.Is(err, flag.ErrHelp) {
		fmt.Fprintln(stdout, help)
		return 0
	}
	if err != nil {
		fmt.Fprintln(stderr, err)
		return 2
	}
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	result, ok, err := db.Execute(ctx, r)
	if err != nil {
		fmt.Fprintln(stderr, err)
		return 1
	}
	fmt.Fprintln(stdout, string(result))
	if !ok {
		return 1
	}
	return 0
}

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	code := run(ctx, os.Args[1:], os.Stdout, os.Stderr)
	stop()
	os.Exit(code)
}
