package db

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"sync"
	"testing"
)

func TestArchiveRequiresPrivateDirectory(t *testing.T) {
	base := t.TempDir()
	path := filepath.Join(base, "archive")
	if err := os.Mkdir(path, 0700); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(base, "alias")
	if err := os.Symlink(path, link); err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{"", ".", path + "/..", link, filepath.Join(base, "missing")} {
		if _, err := openStore(bad); !errors.Is(err, errArchive) {
			t.Fatalf("accepted %q", bad)
		}
	}
	if err := os.Chmod(path, 0755); err != nil {
		t.Fatal(err)
	}
	if _, err := openStore(path); !errors.Is(err, errArchive) {
		t.Fatal("accepted non-private directory")
	}
}

func TestArchivePublishesOnceAndNeverReplaces(t *testing.T) {
	dir := t.TempDir()
	if err := os.Chmod(dir, 0700); err != nil {
		t.Fatal(err)
	}
	store, err := openStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	body := []byte(`{"tx": "43", "group": "g", "batch": 9, "origin": "a", "qty": 123456789123456789.123400}`)
	digest := packetHash(body)
	page := []json.RawMessage{[]byte(`{"digest":"` + digest + `","body":` + string(body) + `}`)}
	var wg sync.WaitGroup
	for range 8 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if err := store.save(context.Background(), page, "g", "a", 8); err != nil {
				t.Error(err)
			}
		}()
	}
	wg.Wait()
	names, err := os.ReadDir(dir)
	if err != nil || len(names) != 1 || names[0].Name() != digest+".pgmms" {
		t.Fatal(names, err)
	}
	saved, err := store.read(digest, len(body))
	if err != nil || string(saved) != string(body) {
		t.Fatal("packet bytes changed")
	}
	if _, err := store.read(digest, len(body)-1); !errors.Is(err, errArchive) {
		t.Fatal("limit bypassed")
	}
	if _, err := store.read("../file", 100); !errors.Is(err, errArchive) {
		t.Fatal("accepted invalid digest")
	}
	if err := store.save(context.Background(), page, "wrong", "a", 8); !errors.Is(err, errArchive) {
		t.Fatal("wrong group")
	}
	if err := store.save(context.Background(), page, "g", "a", 9); !errors.Is(err, errArchive) {
		t.Fatal("wrong batch")
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := store.save(ctx, page, "g", "a", 8); !errors.Is(err, context.Canceled) {
		t.Fatal("ignored cancellation")
	}
	name := digest + ".pgmms"
	if err := store.WriteFile(name, []byte("damaged"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := store.put(digest, body); !errors.Is(err, errArchive) {
		t.Fatal("overwrote conflicting file")
	}
	if data, err := store.ReadFile(name); err != nil || string(data) != "damaged" {
		t.Fatal("file not preserved")
	}
	if err := store.Remove(name); err != nil {
		t.Fatal(err)
	}
	if err := store.WriteFile("other", body, 0600); err != nil {
		t.Fatal(err)
	}
	if err := store.Symlink("other", name); err != nil {
		t.Fatal(err)
	}
	if err := store.put(digest, body); !errors.Is(err, errArchive) {
		t.Fatal("followed symlink")
	}
}
