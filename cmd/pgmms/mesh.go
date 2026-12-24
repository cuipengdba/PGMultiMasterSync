package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/cuipengdba/PGMultiMasterSync/internal/db"
)

var inviteToken = regexp.MustCompile("^[a-f0-9]{64}$")

func endpoint(name string) bool { return dbName.MatchString(strings.TrimPrefix(name, "@")) }
func network(ctx context.Context, args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	f := flag.NewFlagSet(args[0], flag.ContinueOnError)
	f.SetOutput(io.Discard)
	local := f.String("db", "", "local database")
	var peer, label, directory string
	var space, check, verify bool
	if args[0] == "join" {
		f.StringVar(&peer, "from", "", "source database")
		f.StringVar(&label, "node", "", "new member name")
		f.BoolVar(&check, "check", false, "check both databases without reading an invitation")
		f.BoolVar(&verify, "verify", false, "compare membership records after a join without reading an invitation")
	} else if args[0] == "sync" {
		f.StringVar(&peer, "peer", "", "peer database")
	} else if args[0] == "archive" {
		f.BoolVar(&space, "space", false, "report archive filesystem headroom without connecting to a database")
		// Never fall through to the writing command on an explicit false value.
		f.BoolFunc("verify", "check sealed receipts and files without recovery or writes", func(value string) error {
			if value != "true" {
				return fmt.Errorf("use --verify without a value")
			}
			verify = true
			return nil
		})
		f.StringVar(&directory, "dir", os.Getenv("PGMMS_ARCHIVE"), "private archive directory")
	}
	if err := f.Parse(args[1:]); err != nil || f.NArg() != 0 || (!space && !endpoint(*local)) || (space && (*local != "" || verify)) ||
		((args[0] == "join" || args[0] == "sync") && (!endpoint(peer) || peer == *local)) ||
		(args[0] == "archive" && !filepath.IsAbs(directory)) || (args[0] == "join" && !check && !nodeName.MatchString(label)) ||
		(check && (verify || label != "")) {
		if err == flag.ErrHelp {
			fmt.Fprintln(stdout, help)
			return 0
		}
		fmt.Fprintln(stderr, "请检查数据库、节点和对端参数，参见 pgmms help")
		return 2
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()
	var err error
	switch args[0] {
	case "archive":
		if space {
			report, err := db.CheckArchiveSpace(directory)
			if err != nil {
				fmt.Fprintln(stderr, err)
				return 1
			}
			if json.NewEncoder(stdout).Encode(report) != nil || report.Level == "protected" {
				return 1
			}
			return 0
		}
		if verify {
			report, err := db.VerifyArchive(ctx, *local, directory)
			if err != nil {
				fmt.Fprintln(stderr, err)
				return 1
			}
			if json.NewEncoder(stdout).Encode(report) != nil || !report.OK {
				return 1
			}
			return 0
		}
		var report db.ArchiveReport
		report, err = db.Archive(ctx, *local, directory)
		if err == nil && json.NewEncoder(stdout).Encode(report) != nil {
			return 1
		}
	case "invite":
		var token string
		token, err = db.Invite(ctx, *local)
		if err == nil {
			fmt.Fprintln(stdout, token)
		}
	case "join":
		if verify {
			report := db.VerifyJoin(ctx, *local, peer, label)
			if json.NewEncoder(stdout).Encode(report) != nil || !report.OK {
				return 1
			}
			return 0
		}
		if check {
			report, err := db.CheckJoin(ctx, *local, peer)
			if err != nil {
				fmt.Fprintln(stderr, err)
				return 1
			}
			if json.NewEncoder(stdout).Encode(report) != nil || !report.OK {
				return 1
			}
			return 0
		}
		data, e := io.ReadAll(io.LimitReader(stdin, 128))
		token := strings.TrimSpace(string(data))
		if e != nil || len(data) >= 128 || !inviteToken.MatchString(token) {
			fmt.Fprintln(stderr, "请从标准输入提供一次性邀请")
			return 2
		}
		var result json.RawMessage
		result, err = db.Join(ctx, *local, peer, label, token)
		if err == nil {
			fmt.Fprintln(stdout, string(result))
		}
	case "sync":
		var result db.Result
		result, err = db.Sync(ctx, *local, peer)
		if err == nil {
			if json.NewEncoder(stdout).Encode(result) != nil || !result.OK {
				return 1
			}
		}
	}
	if err != nil {
		fmt.Fprintln(stderr, err)
		return 1
	}
	return 0
}
