// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 4275eb32-ded2-486e-a8ee-91201cdf438a

// Package fsutil holds small file system durability primitives shared by the
// store and meta packages, so a fix to one cannot silently diverge from a copy.
package fsutil

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"path/filepath"
	"strings"
)

// SyncDir fsyncs a directory so a rename/create within it survives a crash
// (Linux). Best-effort: not every platform supports directory sync, and the
// service runs on Linux where it does.
func SyncDir(dir string) {
	if d, err := os.Open(dir); err == nil {
		_ = d.Sync()
		_ = d.Close()
	}
}

// AtomicCommit crash-safely publishes a file at dst: it creates a temp file
// (named from tmpPrefix, e.g. ".sidecar-*.tmp") in dst's directory, runs fill to
// write the payload, fsyncs and closes it, chmods it to perm when perm != 0
// (perm == 0 skips the chmod, keeping os.CreateTemp's 0600), renames it over dst,
// and fsyncs dst's directory so the rename itself survives a crash. The temp is
// removed on any error. Shared by store.AtomicCopyFile (io.Copy from a source)
// and meta.atomicWriteFile (write a byte slice); the payload step is the only
// difference, injected as fill.
func AtomicCommit(dst, tmpPrefix string, perm os.FileMode, fill func(w io.Writer) error) error {
	tmp, err := os.CreateTemp(filepath.Dir(dst), tmpPrefix)
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	defer func() { _ = os.Remove(tmpName) }() // no-op once renamed away
	if err := fill(tmp); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if perm != 0 {
		if err := os.Chmod(tmpName, perm); err != nil {
			return err
		}
	}
	if err := os.Rename(tmpName, dst); err != nil {
		return err
	}
	SyncDir(filepath.Dir(dst))
	return nil
}

// SyncClose flushes file data before closing and reports either writeback error.
// Close always runs, even when Sync fails, so failed uploads do not leak handles.
func SyncClose(file interface {
	Sync() error
	Close() error
}) error {
	syncErr := file.Sync()
	closeErr := file.Close()
	return errors.Join(syncErr, closeErr)
}

// UploadName uses one cross-platform basename policy for SCP, SFTP and HTTP.
func UploadName(raw string) string {
	clean := path.Base(strings.ReplaceAll(strings.TrimSpace(raw), "\\", "/"))
	if clean == "." || clean == ".." || clean == "/" || strings.ContainsRune(clean, 0) {
		return ""
	}
	return clean
}

// UniqueUploadPath preserves every file in a grouped upload, including repeated
// basenames, without truncating the earlier staged file.
func UniqueUploadPath(dir, name string) (string, error) {
	ext := filepath.Ext(name)
	stem := strings.TrimSuffix(name, ext)
	for n := 1; ; n++ {
		candidate := name
		if n > 1 {
			candidate = fmt.Sprintf("%s (%d)%s", stem, n, ext)
		}
		target := filepath.Join(dir, candidate)
		if _, err := os.Lstat(target); errors.Is(err, os.ErrNotExist) {
			return target, nil
		} else if err != nil {
			return "", err
		}
	}
}
