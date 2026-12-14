//go:build !linux

// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 42dde9dd-9eb6-4747-9f40-6c5c5045cbd2

package imagestore

import (
	"context"
	"errors"
	"os"
)

var errSharedLinux = errors.New("shared image storage requires the Linux download-agent guest")

func imagesMounted(_, _ string) bool { return false }

func lockImagesKey(_ context.Context, _ string) (*os.File, error) {
	return nil, errSharedLinux
}

func renameImagesNoReplace(_, _ string) error { return errSharedLinux }

func unchangedImageFile(_, _ os.FileInfo) bool { return false }
