// Package sql shares the existing status query with the standalone monitor.
package sql

import (
	"bytes"
	_ "embed"
	"errors"
)

//go:embed status.sql
var status []byte

// OpenStatus returns the read-only status query without its final commit.
// A caller can append more queries to the same snapshot before committing.
func OpenStatus() ([]byte, error) {
	body, ok := bytes.CutSuffix(bytes.TrimSpace(status), []byte("COMMIT;"))
	if !ok || !bytes.HasPrefix(body, []byte("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;")) {
		return nil, errors.New("unexpected status transaction")
	}
	return body, nil
}
