// Package db embeds SQL so one executable and psql are sufficient on the target.
package db

import (
	"bytes"
	"context"
	"embed"
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"strings"
)

//go:embed sql/*.sql
var queries embed.FS

type Request struct {
	Command, Database, Node, Table string
}

func arguments(r Request) []string {
	// Ignore psql startup files, never prompt for a password or invoke a shell.
	if strings.HasPrefix(r.Database, "@") {
		r.Database = "service=" + r.Database[1:]
	}
	return []string{"-X", "-w", "-qAt", "-v", "ON_ERROR_STOP=1", "-v", "VERBOSITY=terse", "-v", "node=" + r.Node, "-v", "table=" + r.Table, "-d", r.Database, "-f", "-"}
}

// Noninteractive psql uses status 2 for connection failures. Its first
// diagnostic line can contain a host, port, socket path or service details.
func connectionFailed(err error) bool {
	var exit *exec.ExitError
	return errors.As(err, &exit) && exit.ExitCode() == 2
}

func Execute(ctx context.Context, r Request) ([]byte, bool, error) {
	script, err := script(r.Command)
	if err != nil {
		return nil, false, err
	}
	var out, errout bytes.Buffer
	cmd := exec.CommandContext(ctx, "psql", arguments(r)...)
	cmd.Stdin = bytes.NewReader(script)
	cmd.Stdout = &out
	cmd.Stderr = &errout
	if err := cmd.Run(); err != nil {
		if ctx.Err() != nil {
			return nil, false, fmt.Errorf("操作已取消或超时，请用 status 核对实际状态: %w", ctx.Err())
		}
		if connectionFailed(err) {
			return nil, false, errConnection
		}
		if errors.Is(err, exec.ErrNotFound) {
			return nil, false, errors.New("未找到 psql，请安装 PostgreSQL 18 客户端并加入 PATH")
		}
		msg, _, _ := strings.Cut(strings.TrimSpace(errout.String()), "\n")
		if msg == "" {
			msg = err.Error()
		}
		return nil, false, fmt.Errorf("psql: %s", msg)
	}
	return decode(r.Command, out.Bytes())
}

func decode(command string, data []byte) ([]byte, bool, error) {
	var state struct {
		OK          *bool `json:"ok"`
		Initialized *bool `json:"initialized"`
	}
	if err := json.Unmarshal(data, &state); err != nil {
		return nil, false, errors.New("数据库没有返回有效的状态 JSON")
	}
	ok := state.OK
	if command == "init" {
		if state.Initialized == nil {
			return nil, false, errors.New("缺少初始化回执")
		}
		// initialized=false means this node and table were already registered.
		good := true
		ok = &good
	}
	if ok == nil {
		return nil, false, errors.New("缺少检查结果")
	}
	var formatted bytes.Buffer
	if err := json.Indent(&formatted, bytes.TrimSpace(data), "", "  "); err != nil {
		return nil, false, err
	}
	return formatted.Bytes(), *ok, nil
}
