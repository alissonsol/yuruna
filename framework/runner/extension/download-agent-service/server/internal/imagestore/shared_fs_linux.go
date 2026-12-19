// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 4280b7d6-f174-41fa-a486-736529f472b2

package imagestore

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

func imagesMounted(dir, want string) bool {
	f, err := os.Open("/proc/self/mountinfo")
	if err != nil {
		return false
	}
	defer f.Close()
	return matchesImagesMount(f, dir, want)
}

func matchesImagesMount(info io.Reader, dir, want string) bool {
	want = normalizeShare(want)
	if !strings.HasPrefix(want, "//") {
		return false
	}
	unescape := strings.NewReplacer("\134040", " ", "\134011", "\t", "\134012", "\n", "\134134", "\134")
	mounted := false
	scanner := bufio.NewScanner(info)
	for scanner.Scan() {
		before, after, found := strings.Cut(scanner.Text(), " - ")
		fields, fs := strings.Fields(before), strings.Fields(after)
		if !found || len(fields) < 6 || len(fs) < 3 || unescape.Replace(fields[4]) != filepath.Clean(dir) {
			continue
		}
		source := normalizeShare(unescape.Replace(fs[1]))
		root := strings.Trim(unescape.Replace(fields[3]), "/")
		_, slash, _ := strings.Cut(strings.TrimPrefix(want, "//"), "/")
		_, subdir, _ := strings.Cut(slash, "/")
		mounted = (fs[0] == "cifs" || fs[0] == "smb3") &&
			!strings.Contains(","+fs[2]+",", ",nobrl,") &&
			strings.Contains(","+fields[5]+",", ",rw,") &&
			(source == want && (root == "" || strings.EqualFold(root, subdir)) ||
				root != "" && normalizeShare(source+"/"+root) == want)
	}
	return scanner.Err() == nil && mounted
}

func normalizeShare(value string) string {
	return strings.ToLower(strings.TrimRight(strings.ReplaceAll(strings.TrimSpace(value), "\134", "/"), "/"))
}

func lockImagesKey(ctx context.Context, path string) (*os.File, error) {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	f, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0o644)
	if err != nil {
		return nil, err
	}
	var contention error
	for {
		if err = ctx.Err(); err != nil {
			break
		}
		err = unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB)
		if err == nil {
			return f, nil
		}
		if errors.Is(err, unix.EINTR) {
			continue
		}
		// CIFS can report SMB lock conflicts as EACCES. Bound the wait
		// so a persistent lock permission error still stops the attempt.
		if !errors.Is(err, unix.EWOULDBLOCK) && !errors.Is(err, unix.EACCES) {
			break
		}
		contention = err
		timer := time.NewTimer(20 * time.Millisecond)
		select {
		case <-timer.C:
		case <-ctx.Done():
		}
		timer.Stop()
	}
	f.Close()
	if ctx.Err() != nil && contention != nil {
		return nil, fmt.Errorf("image lock %s: %w (last lock error: %v)", path, ctx.Err(), contention)
	}
	return nil, err
}

func renameImagesNoReplace(source, destination string) error {
	return unix.Renameat2(unix.AT_FDCWD, source, unix.AT_FDCWD, destination, unix.RENAME_NOREPLACE)
}

func unchangedImageFile(before, after os.FileInfo) bool {
	first, firstOK := before.Sys().(*syscall.Stat_t)
	second, secondOK := after.Sys().(*syscall.Stat_t)
	return firstOK && secondOK && first.Ctim == second.Ctim &&
		os.SameFile(before, after) && before.Size() == after.Size() && before.ModTime().Equal(after.ModTime())
}
