//go:build !linux

package db

import "os"

// The controller's archive requires Linux ownership and directory sync.
func ownedByController(os.FileInfo) bool                { return false }
func (*packetStore) capacity() (archiveCapacity, error) { return archiveCapacity{}, errArchive }
func archiveWriteError(error) error                     { return errArchive }
