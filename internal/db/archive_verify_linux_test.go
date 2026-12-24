//go:build linux

package db

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strings"
	"testing"
)

func TestVerifyReceipts(t *testing.T) {
	dir := t.TempDir()
	if err := os.Chmod(dir, 0700); err != nil {
		t.Fatal(err)
	}
	store, err := openStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	const status = `{"history_ok":true,"missing_packets":0,"invalid_packets":0}`
	const header = `{"group":"g","receipts":1,"unsealed":false}`
	body := []byte(`{"group":"g","origin":"a","batch":1,"tx":"12","events":[{"id":5,"new":{"qty":123456789123456789.123400}},{"id":9}]}`)
	digest := packetHash(body)
	entry := fmt.Sprintf(`{"origin":"a","batch":1,"tx":"12","digest":"%s","events":[5,9]}`, digest)
	input := status + "\n" + header + "\n" + entry
	scan := func(data string) ArchiveVerification {
		t.Helper()
		got, err := store.verifyReceipts(context.Background(), strings.NewReader(data))
		if err != nil {
			t.Fatal(err)
		}
		return got
	}
	if got := scan(input); got.OK || got.Verified != 0 || got.MissingFiles != 1 {
		t.Fatal(got)
	}
	if names, err := os.ReadDir(dir); err != nil || len(names) != 0 {
		t.Fatal("verification created files")
	}
	if err := store.put(digest, body); err != nil {
		t.Fatal(err)
	}
	if got := scan(input); !got.OK || got.Verified != 1 || !got.HistoryOK {
		t.Fatal(got)
	}
	for _, data := range []string{
		strings.Replace(input, `"g"`, `"other"`, 1),
		strings.Replace(input, `"a"`, `"b"`, 1),
		strings.Replace(input, `"12"`, `"13"`, 1),
		strings.Replace(input, `"batch":1`, `"batch":2`, 1),
		strings.Replace(input, "[5,9]", "[9,5]", 1),
		strings.Replace(input, "[5,9]", "[5]", 1),
	} {
		if got := scan(data); got.OK || got.InvalidFiles != 1 || got.Verified != 0 {
			t.Fatal(got)
		}
	}
	for _, data := range []string{
		strings.Replace(input, "false", "true", 1),
		strings.Replace(input, "true", "false", 1),
	} {
		if got := scan(data); got.OK || got.Verified != 1 {
			t.Fatal(got)
		}
	}
	for _, data := range []string{
		"", "{}", header + entry, status + header, input + "x", input + entry,
		strings.Replace(input, `"receipts":1`, `"receipts":2`, 1) + entry,
		strings.Replace(input, digest, "../private", 1),
	} {
		if got, err := store.verifyReceipts(context.Background(), strings.NewReader(data)); !errors.Is(err, errHistory) || got != (ArchiveVerification{}) {
			t.Fatal("accepted incomplete or malformed receipt stream")
		}
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := store.verifyReceipts(ctx, strings.NewReader(input)); !errors.Is(err, context.Canceled) {
		t.Fatal("ignored cancellation")
	}
}
