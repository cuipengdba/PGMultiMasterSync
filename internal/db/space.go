package db

import (
	"errors"
	"math/bits"
)

var errArchiveSpace = errors.New("archive space low or quota exceeded, check free blocks and inodes and preserve existing history")

// ArchiveSpace is about the controller's archive mount only. Do not expose
// its path, node names, row contents or connection settings in monitoring.
type ArchiveSpace struct {
	Level          string         `json:"level"`
	UsedPercent    uint64         `json:"used_percent"`
	AvailableBytes uint64         `json:"available_bytes"`
	TotalBytes     uint64         `json:"total_bytes"`
	Inodes         *ArchiveInodes `json:"inodes,omitempty"`
}

// ArchiveInodes is omitted on filesystems without a reported inode pool.
type ArchiveInodes struct {
	Total       uint64 `json:"total"`
	Available   uint64 `json:"available"`
	UsedPercent uint64 `json:"used_percent"`
}

type archiveCapacity struct {
	blocks, available, unit uint64
	inodes, freeInodes      uint64
}

func usedPercent(total, free uint64) uint64 {
	high, low := bits.Mul64(total-free, 100)
	used, _ := bits.Div64(high, low, total)
	return used
}

func (c archiveCapacity) report(incoming uint64) (ArchiveSpace, error) {
	hi, total := bits.Mul64(c.blocks, c.unit)
	if hi != 0 || total == 0 || c.available > c.blocks || (c.inodes != 0 && c.freeInodes > c.inodes) {
		return ArchiveSpace{}, errArchive
	}
	report := ArchiveSpace{
		Level: "ok", UsedPercent: usedPercent(c.blocks, c.available),
		AvailableBytes: c.available * c.unit, TotalBytes: total,
	}
	used := report.UsedPercent
	if c.inodes != 0 {
		report.Inodes = &ArchiveInodes{Total: c.inodes, Available: c.freeInodes, UsedPercent: usedPercent(c.inodes, c.freeInodes)}
		used = max(used, report.Inodes.UsedPercent)
	}
	switch {
	case used >= 95:
		report.Level = "protected"
	case used >= 85:
		report.Level = "high"
	case used >= 70:
		report.Level = "warning"
	}

	// Each new packet or baseline needs one inode and whole blocks. The
	// staging and final names refer to the same file. Quotas, metadata costs
	// and concurrent writers can still cause ENOSPC or EDQUOT during I/O.
	if incoming != 0 {
		need := 1 + (incoming-1)/c.unit
		if need > c.available || c.available-need <= c.blocks/20 ||
			(c.inodes != 0 && c.freeInodes <= 1+c.inodes/20) {
			return report, errArchiveSpace
		}
	}
	return report, nil
}

func (s *packetStore) space(incoming uint64) (ArchiveSpace, error) {
	c, err := s.capacity()
	if err != nil {
		return ArchiveSpace{}, err
	}
	return c.report(incoming)
}

// CheckArchiveSpace reads the private archive volume without creating files
// or opening a database connection.
func CheckArchiveSpace(path string) (ArchiveSpace, error) {
	s, err := openStore(path)
	if err != nil {
		return ArchiveSpace{}, err
	}
	defer s.Close()
	return s.space(0)
}
