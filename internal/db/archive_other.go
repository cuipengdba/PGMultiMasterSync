//go:build !linux

package db

import "os"

// The controller's archive requires Linux ownership and directory sync.
func ownedByController(os.FileInfo) bool                       { return false }
func (*packetStore) capacity() (uint64, uint64, uint64, error) { return 0, 0, 0, errArchive }
func archiveWriteError(error) error                            { return errArchive }
