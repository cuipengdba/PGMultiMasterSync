package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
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
	var peer, label string
	if args[0] == "join" {
		f.StringVar(&peer, "from", "", "source database")
		f.StringVar(&label, "node", "", "new member name")
	} else if args[0] == "sync" {
		f.StringVar(&peer, "peer", "", "peer database")
	}
	if err := f.Parse(args[1:]); err != nil || f.NArg() != 0 || !endpoint(*local) ||
		(args[0] != "invite" && (!endpoint(peer) || peer == *local)) || (args[0] == "join" && !nodeName.MatchString(label)) {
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
	case "invite":
		var token string
		token, err = db.Invite(ctx, *local)
		if err == nil {
			fmt.Fprintln(stdout, token)
		}
	case "join":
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
