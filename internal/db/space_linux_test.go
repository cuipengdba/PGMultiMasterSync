package db

import (
	"errors"
	"math"
	"os"
	"syscall"
	"testing"
)

func TestSpaceBoundaries(t *testing.T) {
	for _, c := range []struct {
		free  uint64
		level string
	}{{100, "ok"}, {31, "ok"}, {30, "warning"}, {16, "warning"}, {15, "high"}, {6, "high"}, {5, "protected"}, {0, "protected"}} {
		got, err := spaceReport(100, c.free, 4096)
		if err != nil || got.Level != c.level || got.UsedPercent != 100-c.free || got.TotalBytes != 409600 || got.AvailableBytes != 4096*c.free {
			t.Fatalf("free %d: %+v %v", c.free, got, err)
		}
	}
	if info, err := spaceReport(math.MaxUint64, 0, 1); err != nil || info.UsedPercent != 100 {
		t.Fatal(info, err)
	}
	for _, bad := range [][3]uint64{{0, 0, 1}, {1, 2, 1}, {1, 0, 0}, {math.MaxUint64, 1, 2}} {
		if _, err := spaceReport(bad[0], bad[1], bad[2]); !errors.Is(err, errArchive) {
			t.Fatal(bad)
		}
	}
}

func TestSpaceErrorsAndProjection(t *testing.T) {
	for _, cause := range []error{syscall.EDQUOT, syscall.ENOSPC} {
		err := archiveWriteError(&os.PathError{Op: "write", Path: "private", Err: cause})
		if err != errArchiveSpace || RetryReason(err) != "archive-space" {
			t.Fatal(err)
		}
	}
	if archiveWriteError(syscall.EACCES) != errArchive {
		t.Fatal("wrong error class")
	}
	dir := t.TempDir()
	if err := os.Chmod(dir, 0700); err != nil {
		t.Fatal(err)
	}
	store, err := openStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	if _, err := store.space(math.MaxUint64); err != errArchiveSpace {
		t.Fatal(err)
	}
	if report, err := CheckArchiveSpace(dir); err != nil || report.TotalBytes == 0 {
		t.Fatal(report, err)
	}
}
