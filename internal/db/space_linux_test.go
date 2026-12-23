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
		got, err := (archiveCapacity{blocks: 100, available: c.free, unit: 4096}).report(0)
		if err != nil || got.Level != c.level || got.UsedPercent != 100-c.free || got.TotalBytes != 409600 || got.AvailableBytes != 4096*c.free {
			t.Fatalf("free %d: %+v %v", c.free, got, err)
		}
	}
	if info, err := (archiveCapacity{blocks: math.MaxUint64, unit: 1}).report(0); err != nil || info.UsedPercent != 100 {
		t.Fatal(info, err)
	}
	for _, bad := range [][3]uint64{{0, 0, 1}, {1, 2, 1}, {1, 0, 0}, {math.MaxUint64, 1, 2}} {
		if _, err := (archiveCapacity{blocks: bad[0], available: bad[1], unit: bad[2]}).report(0); !errors.Is(err, errArchive) {
			t.Fatal(bad)
		}
	}
}

func TestInodeThresholdsAndProjection(t *testing.T) {
	c := archiveCapacity{blocks: 100, available: 80, unit: 4096, inodes: 100}
	for _, tc := range []struct {
		free    uint64
		level   string
		blocked bool
	}{
		{31, "ok", false}, {30, "warning", false}, {15, "high", false},
		{7, "high", false}, {6, "high", true}, {5, "protected", true}, {0, "protected", true},
	} {
		c.freeInodes = tc.free
		got, err := c.report(0)
		if err != nil || got.Level != tc.level || got.UsedPercent != 20 || got.Inodes == nil ||
			got.Inodes.Total != 100 || got.Inodes.Available != tc.free || got.Inodes.UsedPercent != 100-tc.free {
			t.Fatalf("free inodes %d: %+v %v", tc.free, got, err)
		}
		_, err = c.report(1)
		if (tc.blocked && err != errArchiveSpace) || (!tc.blocked && err != nil) {
			t.Fatalf("free inodes %d: write error %v", tc.free, err)
		}
	}
	c.freeInodes = 101
	if _, err := c.report(0); err != errArchive {
		t.Fatal("invalid inode counters")
	}
	c.inodes = math.MaxUint64
	c.freeInodes = 0
	if s, err := c.report(0); err != nil || s.Inodes.UsedPercent != 100 {
		t.Fatal("inode overflow")
	}
	c.inodes = 0
	if s, err := c.report(1); err != nil || s.Inodes != nil || s.Level != "ok" {
		t.Fatal("unreported inodes")
	}
	// Block pressure must still win when the inode pool has ample room.
	c.inodes, c.freeInodes = 100, 99
	c.available = 7
	if _, err := c.report(4096); err != nil {
		t.Fatal(err)
	}
	if _, err := c.report(4097); err != errArchiveSpace {
		t.Fatal("projected block usage")
	}
	c.available = 5
	if s, err := c.report(0); err != nil || s.Level != "protected" {
		t.Fatal("block pressure")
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
