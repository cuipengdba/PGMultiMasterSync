package main

import (
	"context"
	"io"
	"testing"
)

func TestInvalidRelayMap(t *testing.T) {
	for _, via := range []string{"@ta", "@ta,@ta", "@a,@tb", "@ta,@tb,@tc", "@ta,postgres://secret"} {
		if code := supervise(context.Background(), []string{"--peers", "@a,@b", "--via", via, "--once"}, io.Discard, io.Discard); code != 2 {
			t.Fatal("expected usage error")
		}
	}
}
