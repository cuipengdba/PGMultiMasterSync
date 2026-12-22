package db

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"path/filepath"
	"regexp"
)

const archiveLimit = 64 << 20

var (
	errArchive = errors.New("archive unavailable or unverified, check private directory and packet history")
	errHistory = errors.New("missing transaction history or incomplete inventory")
	digestName = regexp.MustCompile("^[0-9a-f]{64}$")
)

type packetStore struct {
	*os.Root
}

func openStore(path string) (*packetStore, error) {
	// Never create a replacement directory when an archive volume is offline.
	if !filepath.IsAbs(path) || filepath.Clean(path) != path {
		return nil, errArchive
	}
	real, err := filepath.EvalSymlinks(path)
	if err != nil || real != path {
		return nil, errArchive
	}
	info, err := os.Lstat(path)
	if err != nil || !info.IsDir() || info.Mode().Perm() != 0700 || !ownedByController(info) {
		return nil, errArchive
	}
	root, err := os.OpenRoot(path)
	if err != nil {
		return nil, errArchive
	}
	actual, err := root.Stat(".")
	if err != nil || !os.SameFile(info, actual) {
		root.Close()
		return nil, errArchive
	}
	return &packetStore{root}, nil
}

func packetHash(data []byte) string {
	h := sha256.Sum256(data)
	return hex.EncodeToString(h[:])
}

// Read only the exact bytes named by the independent database receipt.
// Never accept symlinks, partial files, unexpectedly large objects or a digest
// supplied solely by the filesystem.
func (s *packetStore) read(digest string, limit int) ([]byte, error) {
	return s.readObject(digest, ".pgmms", limit)
}

func (s *packetStore) readObject(digest, suffix string, limit int) ([]byte, error) {
	if !digestName.MatchString(digest) {
		return nil, errArchive
	}
	name := digest + suffix
	info, err := s.Lstat(name)
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0600 ||
		!ownedByController(info) || info.Size() < 1 || info.Size() > int64(limit) {
		return nil, errArchive
	}
	f, err := s.Open(name)
	if err != nil {
		return nil, errArchive
	}
	defer f.Close()
	actual, err := f.Stat()
	if err != nil || !os.SameFile(info, actual) {
		return nil, errArchive
	}
	data, err := io.ReadAll(io.LimitReader(f, int64(limit)+1))
	if err != nil || len(data) > limit || packetHash(data) != digest {
		return nil, errArchive
	}
	return data, nil
}

// Publish without replacement. A crash can leave a private staging name,
// but the final name can only refer to a fully written and flushed packet.
func (s *packetStore) put(digest string, data []byte) error {
	return s.putObject(digest, ".pgmms", data)
}

func (s *packetStore) putObject(digest, suffix string, data []byte) error {
	if len(data) == 0 || len(data) > archiveLimit || packetHash(data) != digest {
		return errArchive
	}
	name := digest + suffix
	if _, err := s.Lstat(name); errors.Is(err, os.ErrNotExist) {
		if _, err := s.space(uint64(len(data))); err != nil {
			return err
		}
		tmp := ".pending-" + rand.Text()
		f, err := s.OpenFile(tmp, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
		if err != nil {
			return archiveWriteError(err)
		}
		defer s.Remove(tmp)
		n, err := f.Write(data)
		if err == nil {
			err = f.Sync()
		}
		if closeErr := f.Close(); err != nil || closeErr != nil || n != len(data) {
			return archiveWriteError(errors.Join(err, closeErr))
		}
		if err = s.Link(tmp, name); err != nil && !errors.Is(err, os.ErrExist) {
			return archiveWriteError(err)
		}
	} else if err != nil {
		return errArchive
	}
	if _, err := s.readObject(digest, suffix, len(data)); err != nil {
		return err
	}
	return nil
}

func (s *packetStore) flush() error {
	dir, err := s.Open(".")
	if err != nil {
		return errArchive
	}
	defer dir.Close()
	if err := dir.Sync(); err != nil {
		return archiveWriteError(err)
	}
	return nil
}
