package db

import (
	"errors"
	"os"
	"syscall"
)

func ownedByController(info os.FileInfo) bool {
	st, ok := info.Sys().(*syscall.Stat_t)
	return ok && st.Uid == uint32(os.Geteuid())
}

// Query the same open directory as the object writer, even if its original
// path was renamed or a volume was mounted over it.
func (s *packetStore) capacity() (uint64, uint64, uint64, error) {
	f, err := s.Open(".")
	if err != nil {
		return 0, 0, 0, errArchive
	}
	defer f.Close()
	var fs syscall.Statfs_t
	if syscall.Fstatfs(int(f.Fd()), &fs) != nil || fs.Frsize <= 0 {
		return 0, 0, 0, errArchive
	}
	return fs.Blocks, fs.Bavail, uint64(fs.Frsize), nil
}

func archiveWriteError(err error) error {
	if errors.Is(err, syscall.ENOSPC) || errors.Is(err, syscall.EDQUOT) {
		return errArchiveSpace
	}
	return errArchive
}
