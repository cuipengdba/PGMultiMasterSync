package db

import (
	"errors"
	"math/bits"
)

var errArchiveSpace = errors.New("archive space low or quota exceeded; keep existing history and retry after freeing space")

// ArchiveSpace is about the controller's archive mount only. Do not expose
// its path, node names, row contents or connection settings in monitoring.
type ArchiveSpace struct {
	Level          string `json:"level"`
	UsedPercent    uint64 `json:"used_percent"`
	AvailableBytes uint64 `json:"available_bytes"`
	TotalBytes     uint64 `json:"total_bytes"`
}

func spaceReport(blocks, available, unit uint64) (ArchiveSpace, error) {
	hi, total := bits.Mul64(blocks, unit)
	if hi != 0 || total == 0 || available > blocks {
		return ArchiveSpace{}, errArchive
	}
	high, low := bits.Mul64(blocks-available, 100)
	used, _ := bits.Div64(high, low, blocks)
	level := "ok"
	switch {
	case used >= 95:
		level = "protected"
	case used >= 85:
		level = "high"
	case used >= 70:
		level = "warning"
	}
	return ArchiveSpace{level, used, available * unit, total}, nil
}

// Exclude blocks reserved for privileged users. Check projected usage before
// creating any staging file. Races and filesystem quotas can still reject I/O.
func (s *packetStore) space(incoming uint64) (ArchiveSpace, error) {
	blocks, available, unit, err := s.capacity()
	if err != nil || unit == 0 {
		return ArchiveSpace{}, errArchive
	}
	report, err := spaceReport(blocks, available, unit)
	if err != nil || incoming == 0 {
		return report, err
	}
	need := 1 + (incoming-1)/unit
	if need > available || available-need <= blocks/20 {
		return report, errArchiveSpace
	}
	return report, nil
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
