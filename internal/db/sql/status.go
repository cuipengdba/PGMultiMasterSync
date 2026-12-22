// Package sql shares the existing status query with the standalone monitor.
package sql

import _ "embed"

//go:embed status.sql
var Status []byte
