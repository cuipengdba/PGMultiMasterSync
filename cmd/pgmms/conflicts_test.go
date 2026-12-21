package main

import (
	"bytes"
	"context"
	"strings"
	"testing"
)

func TestReviewInputs(t *testing.T) {
	id := strings.Repeat("a", 64)
	secret := "raw-private-value"
	for _, args := range [][]string{
		{"conflicts", "--db", "host=" + secret},
		{"conflicts", "--db", "@a", "--export", ""},
		{"conflicts", "--db", "@a", "--export", id + "0"},
		{"conflicts", "--db", "@a", "--keep", "A"},
		{"resolve", "--db", "@a", "--conflict", id},
		{"resolve", "--db", "@a", "--keep", "A"},
		{"resolve", "--db", "@a", "--conflict", id, "--keep", " " + secret},
		{"resolve", "--db", "@a", "--conflict", id, "--keep", "A", secret},
		{"resolve", "--db", "@a", "--conflict", strings.ToUpper(id), "--keep", "B"},
	} {
		var out, diag bytes.Buffer
		if code := run(context.Background(), args, &out, &diag); code != 2 || out.Len() != 0 ||
			strings.Contains(diag.String(), secret) || strings.Contains(diag.String(), id) {
			t.Fatalf("unsafe validation for %s", args[0])
		}
	}
}
