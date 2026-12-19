// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 42a3739e-3607-4e89-8e80-431f069fc6a9

package imagestore

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

const sharedGroupsDir = ".downloads"

var (
	errSharedPending       = errors.New("shared image download pending")
	errSharedChanged       = errors.New("shared image result changed")
	errSharedPeerReady     = errors.New("peer published a verified image")
	errSharedIntegrity     = errors.New("shared image integrity failure")
	errInvalidSharedResult = errors.New("invalid shared image result")
	errSharedVerifying     = errors.New("shared image verification in progress")
	attemptPattern         = regexp.MustCompile("^[A-Z2-7]{26}$")
)

// A key reflects the upstream recipe and its verification, independent of the
// requesting hypervisor. Amazon's platform can select a different artifact.
func acquisitionKey(id ImageID, variant string) string {
	family := FamilyOf(id.ImageKey)
	var recipe string
	switch family {
	case FamilyUbuntuISO:
		codename, _ := CodenameFor(id.ImageKey)
		urls := ubuntuManifest(codename, id.Arch)
		recipe = urls.StableReleaseURL
		if variant == VariantDaily {
			recipe = urls.DailyBaseURL
		}
		recipe += "/SHA256SUMS"
	case FamilyUbuntuCloudImg:
		codename, _ := CodenameFor(id.ImageKey)
		recipe = "https://cloud-images.ubuntu.com/" + codename + "/current/SHA256SUMS"
	case FamilyAmazonLinux:
		dir, suffix, _ := al2023PlatformDir(id.HostPlatform, id.Arch)
		recipe = "https://cdn.amazonlinux.com/al2023/os-images/latest/" + dir + "/" + suffix + ".sha256"
	case FamilyWindows11:
		recipe = windows11Page(id.Arch) + "/" + strings.Join(windows11Selections(id.Arch), "/")
	case FamilyVirtioWin:
		recipe = virtioWinURL
	}
	raw, _ := json.Marshal([]string{family, id.ImageKey, id.Arch, variant, recipe})
	return fmt.Sprintf("%s.%s.%s.%x", id.ImageKey, id.Arch, variant, sha256.Sum256(raw))
}

func sharedKeys(id ImageID) []string {
	keys := []string{acquisitionKey(id, id.Variant)}
	if FamilyOf(id.ImageKey) == FamilyUbuntuISO {
		alternate := VariantDaily
		if id.Variant == VariantDaily {
			alternate = VariantStable
		}
		keys = append(keys, acquisitionKey(id, alternate))
	}
	return keys
}

type sharedStore struct {
	store *Store
	base  context.Context
	poll  time.Duration
	mu    sync.Mutex
	// Recheck a generation whenever its file identity, time, or size changes.
	checked     map[string]verifiedFile
	checking    map[string]*verification
	verifySlots chan struct{}
}

type verifiedFile struct {
	info os.FileInfo
	err  error
	hashMeasurement
}

// Measurements stay with the verified file in memory. A cache hit retains
// the original completion time; it did no new storage work.
type hashMeasurement struct {
	QueueDurationMs *int64 `json:"queueDurationMs,omitempty"`
	HashDurationMs  *int64 `json:"hashDurationMs,omitempty"`
	HashBytes       int64  `json:"hashBytes,omitempty"`
	HashPhase       string `json:"hashPhase,omitempty"`
	HashCompletedAt string `json:"hashCompletedAt,omitempty"`
}

func measuredHash(phase string, n int64, started time.Time) hashMeasurement {
	end := time.Now()
	ms := end.Sub(started).Milliseconds()
	return hashMeasurement{HashPhase: phase, HashDurationMs: &ms, HashBytes: n, HashCompletedAt: end.UTC().Format(time.RFC3339Nano)}
}

type verification struct {
	queued   time.Time
	wait     *int64
	progress Progress
}

// Separate stop records leave the first claim's server-assigned timestamp
// immutable, including when another Syzygy replaces a failed primary.
type sharedClaim struct {
	Host         string `json:"host"`
	Attempt      string `json:"attempt"`
	LimitSeconds int64  `json:"limitSeconds"`
}

type sharedReservation struct {
	sharedClaim
	path      string
	stoppedAt time.Time
	cutoff    time.Time
}

type sharedGroup struct {
	dir         string
	index       uint64
	primary     *sharedReservation
	backup      *sharedReservation
	primarySeq  int
	cutoff      time.Time
	failedHosts map[string]time.Time
	results     []sharedResult
}

type sharedResult struct {
	Key        string  `json:"key"`
	Attempt    string  `json:"attempt"`
	Generation string  `json:"generation"`
	Replaces   string  `json:"replaces,omitempty"`
	Sidecar    Sidecar `json:"metadata"`
	record     string
	group      string
}

func (r sharedResult) payload() string {
	return filepath.Join(r.group, r.Attempt, r.Generation)
}

func (s *sharedStore) dir(key string) string {
	return filepath.Join(s.store.ImagesDir(), sharedGroupsDir, key)
}

func (s *sharedStore) withKey(ctx context.Context, key string, fn func() error) error {
	if err := s.store.checkMount(); err != nil {
		return err
	}
	dir := s.dir(key)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	f, err := lockImagesKey(ctx, filepath.Join(dir, "lock"))
	if err != nil {
		return err
	}
	defer f.Close()
	if err := s.store.checkMount(); err != nil {
		return err
	}
	return fn()
}

func (s *sharedStore) groups(key string) ([]string, error) {
	if err := s.store.checkMount(); err != nil {
		return nil, err
	}
	dir := s.dir(key)
	files, err := os.ReadDir(dir)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var groups []string
	for _, f := range files {
		if _, ok := recordIndex(f.Name(), "group-", ""); f.IsDir() && ok {
			groups = append(groups, filepath.Join(dir, f.Name()))
		}
	}
	slices.Reverse(groups)
	return groups, nil
}

func recordIndex(name, prefix, suffix string) (uint64, bool) {
	n, ok := strings.CutPrefix(name, prefix)
	n, end := strings.CutSuffix(n, suffix)
	if !ok || !end || len(n) != 12 {
		return 0, false
	}
	index, err := strconv.ParseUint(n, 10, 64)
	return index, err == nil && index > 0
}

func sharedRecord(prefix string, i uint64, suffix string) string {
	return fmt.Sprintf("%s%012d%s", prefix, i, suffix)
}

func decodeShared(path string, dst any) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	d := json.NewDecoder(io.LimitReader(f, 64<<10))
	if err := d.Decode(dst); err != nil {
		return fmt.Errorf("%s: %w", path, err)
	}
	var extra any
	if err := d.Decode(&extra); err != io.EOF {
		return fmt.Errorf("%s: trailing coordination data", path)
	}
	return nil
}

// Claim files are exclusive creates. If an SMB response is lost, the
// outstanding or incomplete file still blocks admission.
func writeClaim(path string, claim any) error {
	f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	err = json.NewEncoder(f).Encode(claim)
	if err == nil {
		err = f.Sync()
	}
	return errors.Join(err, f.Close())
}

func (g *sharedGroup) readClaim(path string) (*sharedReservation, time.Time, error) {
	r := &sharedReservation{path: path}
	if err := decodeShared(path, &r.sharedClaim); err != nil {
		return nil, time.Time{}, err
	}
	if r.Host == "" || !attemptPattern.MatchString(r.Attempt) ||
		r.LimitSeconds <= 0 || r.LimitSeconds > int64((1<<63-1)/time.Second) {
		return nil, time.Time{}, fmt.Errorf("%s: invalid shared image claim", path)
	}
	info, err := os.Stat(path)
	if err != nil {
		return nil, time.Time{}, err
	}
	stop, err := os.Stat(path + "." + r.Attempt + ".stopped")
	if err == nil {
		r.stoppedAt = stop.ModTime()
		g.failedHosts[r.Host] = r.stoppedAt
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, time.Time{}, err
	}
	return r, info.ModTime(), nil
}

func readResults(group, key string, files []os.DirEntry) ([]sharedResult, error) {
	var results []sharedResult
	for _, f := range files {
		i, ok := recordIndex(f.Name(), "result-", ".json")
		if !ok {
			if strings.HasPrefix(f.Name(), "result-") && strings.HasSuffix(f.Name(), ".json") {
				return nil, fmt.Errorf("%s: invalid result file %q", group, f.Name())
			}
			continue
		}
		path := filepath.Join(group, f.Name())
		r := sharedResult{record: path, group: group}
		if err := decodeShared(path, &r); err != nil {
			return nil, err
		}
		var previous string
		if len(results) > 0 {
			previous = filepath.Base(results[len(results)-1].record)
		}
		id := ImageID{HostPlatform: r.Sidecar.HostPlatform, ImageKey: r.Sidecar.ImageKey, Arch: r.Sidecar.Arch, Variant: r.Sidecar.Variant}
		if i != uint64(len(results)+1) || r.Key != key || r.Replaces != previous || !attemptPattern.MatchString(r.Attempt) ||
			!ValidGenerationName(r.Generation) || !ValidGenerationName(r.Sidecar.UpstreamFilename) ||
			!isHex64(r.Sidecar.SHA256) || r.Sidecar.ByteCount <= 0 ||
			r.Sidecar.SchemaVersion != SchemaVersion || !Supported(id) ||
			acquisitionKey(id, r.Sidecar.ResolvedVariant) != key ||
			r.Generation != GenerationName(r.Sidecar.UpstreamFilename, r.Sidecar.SHA256)+"."+r.Attempt {
			return nil, fmt.Errorf("%s: %w", path, errInvalidSharedResult)
		}
		results = append(results, r)
	}
	slices.Reverse(results)
	return results, nil
}

func loadSharedGroup(dir, key string) (sharedGroup, error) {
	idx, _ := recordIndex(filepath.Base(dir), "group-", "")
	g := sharedGroup{dir: dir, index: idx, failedHosts: make(map[string]time.Time)}
	files, err := os.ReadDir(dir)
	if err != nil {
		return g, err
	}
	for _, f := range files {
		if i, ok := recordIndex(f.Name(), "primary-", ".json"); ok {
			if i != uint64(g.primarySeq+1) || (g.primary != nil && g.primary.stoppedAt.IsZero()) {
				return g, fmt.Errorf("%s: inconsistent primary image claims", dir)
			}
			r, stamp, err := g.readClaim(filepath.Join(dir, f.Name()))
			if err != nil {
				return g, err
			}
			if g.primarySeq == 0 {
				g.cutoff = stamp.Add(time.Duration(r.LimitSeconds) * time.Second)
				// A whole-second stamp can be a NAS rounding down its clock.
				if stamp.Nanosecond() == 0 {
					g.cutoff = g.cutoff.Add(time.Second)
				}
			}
			g.primary, g.primarySeq = r, g.primarySeq+1
		} else if strings.HasPrefix(f.Name(), "primary-") && strings.HasSuffix(f.Name(), ".json") {
			return g, fmt.Errorf("%s: invalid primary file %q", dir, f.Name())
		}
	}
	if r, _, err := g.readClaim(filepath.Join(dir, "backup.json")); err == nil {
		if g.primary == nil || r.Host == g.primary.Host {
			return g, fmt.Errorf("%s: inconsistent backup image claim", dir)
		}
		g.backup = r
	} else if !errors.Is(err, os.ErrNotExist) {
		return g, err
	}
	g.results, err = readResults(dir, key, files)
	return g, err
}

func (s *sharedStore) results(key string) ([]sharedResult, error) {
	groups, err := s.groups(key)
	if err != nil {
		return nil, err
	}
	return appendResults(nil, groups, key)
}

func appendResults(all []sharedResult, groups []string, key string) ([]sharedResult, error) {
	for _, group := range groups {
		files, err := os.ReadDir(group)
		if err != nil {
			return nil, err
		}
		results, err := readResults(group, key, files)
		if err != nil {
			return nil, err
		}
		all = append(all, results...)
	}
	return all, nil
}

func serverTime(dir string) (time.Time, error) {
	f, err := os.CreateTemp(dir, ".clock-")
	if err != nil {
		return time.Time{}, err
	}
	defer os.Remove(f.Name())
	_, err = f.Write([]byte{1})
	if err == nil {
		err = f.Sync()
	}
	if err = errors.Join(err, f.Close()); err != nil {
		return time.Time{}, err
	}
	info, err := os.Stat(f.Name())
	if err != nil {
		return time.Time{}, err
	}
	return info.ModTime(), nil
}

func (s *sharedStore) snapshot(key string) (sharedGroup, error) {
	groups, err := s.groups(key)
	if err != nil || len(groups) == 0 {
		return sharedGroup{}, err
	}
	return loadSharedGroup(groups[0], key)
}

func (s *sharedStore) admit(ctx context.Context, key, host, baseline string, limit time.Duration) (*sharedReservation, error) {
	var admitted *sharedReservation
	err := s.withKey(ctx, key, func() error {
		results, err := s.results(key)
		if err != nil {
			return err
		}
		if len(results) != 0 && results[0].record != baseline {
			return errSharedChanged
		}
		g, err := s.snapshot(key)
		if err != nil {
			return err
		}
		var name string
		switch {
		case g.primary == nil:
			// An empty group can be reused after an interrupted directory create.
		case g.primary.stoppedAt.IsZero():
			if g.primary.Host == host || g.backup != nil || len(g.results) != 0 {
				return errSharedPending
			}
			now, err := serverTime(g.dir)
			if err != nil {
				return err
			}
			if now.Before(g.cutoff) {
				return errSharedPending
			}
			name = "backup.json"
		case g.backup != nil && g.backup.stoppedAt.IsZero():
			return errSharedPending
		case g.backup != nil || len(g.results) != 0:
			if len(g.results) == 0 {
				latestStop := g.primary.stoppedAt
				if g.backup.stoppedAt.After(latestStop) {
					latestStop = g.backup.stoppedAt
				}
				now, err := serverTime(g.dir)
				if err != nil {
					return err
				}
				if now.Sub(latestStop) < firstDownloadBackoff {
					return errSharedPending
				}
			}
			g.index++
			g.dir = ""
		default:
			if stopped := g.failedHosts[host]; !stopped.IsZero() {
				now, err := serverTime(g.dir)
				if err != nil {
					return err
				}
				if now.Sub(stopped) < firstDownloadBackoff {
					return errSharedPending
				}
			}
		}
		if g.dir == "" {
			g.index = max(1, g.index)
			g.dir = filepath.Join(s.dir(key), sharedRecord("group-", g.index, ""))
			if err := os.Mkdir(g.dir, 0o755); err != nil {
				return err
			}
			g.primarySeq = 0
		}
		if name == "" {
			name = sharedRecord("primary-", uint64(g.primarySeq+1), ".json")
		}
		r := sharedReservation{path: filepath.Join(g.dir, name),
			sharedClaim: sharedClaim{Host: host, Attempt: rand.Text(), LimitSeconds: int64(limit / time.Second)}}
		if err := writeClaim(r.path, r.sharedClaim); err != nil {
			return err
		}
		admitted = &r
		// A reconnect during CREATE must not make a stale owner start after
		// another group advanced. Re-read the authoritative records first.
		check, err := s.snapshot(key)
		if err != nil {
			return err
		}
		if !check.owns(r) || len(check.results) != 0 {
			return errSharedChanged
		}
		r.cutoff = check.cutoff
		return nil
	})
	return admitted, err
}

func (g sharedGroup) owns(r sharedReservation) bool {
	for _, claim := range []*sharedReservation{g.primary, g.backup} {
		if claim != nil && claim.path == r.path && claim.Attempt == r.Attempt && claim.stoppedAt.IsZero() {
			return true
		}
	}
	return false
}

func (s *sharedStore) stop(ctx context.Context, key string, r sharedReservation) error {
	return s.withKey(ctx, key, func() error {
		g, err := s.snapshot(key)
		if err != nil || !g.owns(r) {
			return err
		}
		err = writeClaim(r.path+"."+r.Attempt+".stopped", struct{}{})
		if errors.Is(err, os.ErrExist) {
			return nil
		}
		return err
	})
}

func (s *sharedStore) publish(ctx context.Context, key string, r sharedReservation, staged string, sc Sidecar, rejected string) (*sharedResult, error) {
	var peer *sharedResult
	err := s.withKey(ctx, key, func() error {
		g, err := s.snapshot(key)
		if err != nil {
			return err
		}
		if !g.owns(r) {
			return errSharedChanged
		}
		if len(g.results) != 0 && g.results[0].record != rejected {
			peer = &g.results[0]
			return nil
		}
		sc.SchemaVersion = SchemaVersion
		out := sharedResult{Key: key, Attempt: r.Attempt, Sidecar: sc, group: g.dir,
			Generation: GenerationName(sc.UpstreamFilename, sc.SHA256) + "." + r.Attempt}
		if rejected != "" {
			out.Replaces = filepath.Base(rejected)
		}
		if err := renameImagesNoReplace(staged, out.payload()); err != nil {
			if !errors.Is(err, os.ErrExist) {
				return err
			}
			f, err := s.openVerified(ctx, out, false)
			if err != nil {
				return err
			}
			f.Close()
		}
		f, err := os.CreateTemp(g.dir, ".result-")
		if err != nil {
			return err
		}
		defer os.Remove(f.Name())
		err = json.NewEncoder(f).Encode(out)
		if err == nil {
			err = f.Sync()
		}
		if err = errors.Join(err, f.Close()); err != nil {
			return err
		}
		return renameImagesNoReplace(f.Name(), filepath.Join(g.dir, sharedRecord("result-", uint64(len(g.results)+1), ".json")))
	})
	return peer, err
}

// openVerified hashes changed files before serving them, and always rereads
// a peer's payload before canceling a live upstream body.
func (s *sharedStore) openVerified(ctx context.Context, r sharedResult, force bool) (*os.File, error) {
	return s.openResult(ctx, r, force, false)
}

func (s *sharedStore) openResult(ctx context.Context, r sharedResult, force, background bool) (*os.File, error) {
	if err := s.store.checkMount(); err != nil {
		return nil, err
	}
	root, err := os.OpenRoot(s.store.ImagesDir())
	if err != nil {
		return nil, err
	}
	defer root.Close()
	path := r.payload()
	relative, err := filepath.Rel(s.store.ImagesDir(), path)
	if err != nil {
		return nil, err
	}
	f, err := root.Open(relative)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, fmt.Errorf("%w: %s: %v", errSharedIntegrity, path, err)
		}
		return nil, err
	}
	info, err := f.Stat()
	if err != nil {
		f.Close()
		return nil, err
	}
	if !info.Mode().IsRegular() || info.Size() != r.Sidecar.ByteCount {
		f.Close()
		return nil, fmt.Errorf("%w: %s: size or file type mismatch", errSharedIntegrity, path)
	}
	s.mu.Lock()
	check, ok := s.checked[path]
	if !force && ok && unchangedImageFile(check.info, info) {
		s.mu.Unlock()
		if check.err != nil {
			f.Close()
			return nil, check.err
		}
		return f, nil
	}
	if background {
		if s.checking[path] != nil {
			s.mu.Unlock()
			f.Close()
			return nil, errSharedVerifying
		}
		v := &verification{queued: time.Now()}
		v.progress.SetPhase(PhaseVerifying)
		v.progress.SetTotal(info.Size())
		s.checking[path] = v
		go s.verifyInBackground(r, f, info, v)
		s.mu.Unlock()
		return nil, errSharedVerifying
	}
	s.mu.Unlock()
	if err := s.verifyOpened(ctx, r, f, info, nil); err != nil {
		f.Close()
		return nil, err
	}
	return f, nil
}

func (s *sharedStore) wasVerified(path string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	check, ok := s.checked[path]
	return ok && check.err == nil
}

func (s *sharedStore) verifyInBackground(r sharedResult, f *os.File, info os.FileInfo, v *verification) {
	defer f.Close()
	defer func() {
		s.mu.Lock()
		delete(s.checking, r.payload())
		s.mu.Unlock()
	}()
	select {
	case <-s.base.Done():
		return
	case s.verifySlots <- struct{}{}:
		defer func() { <-s.verifySlots }()
	}
	wait := time.Since(v.queued).Milliseconds()
	s.mu.Lock()
	v.wait = &wait
	s.mu.Unlock()
	if err := s.store.checkMount(); err == nil {
		_ = s.verifyOpened(s.base, r, f, info, v)
	}
}

func (s *sharedStore) verifyOpened(ctx context.Context, r sharedResult, f *os.File, info os.FileInfo, v *verification) error {
	path := r.payload()
	hash := sha256.New()
	var dest io.Writer = hash
	if v != nil {
		dest = io.MultiWriter(hash, &v.progress)
	}
	started := time.Now()
	n, err := io.Copy(dest, &ctxReader{ctx: ctx, r: f})
	sample := measuredHash(PhaseVerifying, n, started)
	if v != nil {
		sample.QueueDurationMs = v.wait
	}
	if err != nil {
		return err
	}
	after, err := f.Stat()
	if err != nil {
		return err
	}
	if !unchangedImageFile(info, after) {
		return fmt.Errorf("%w: %s: changed during verification", errSharedIntegrity, path)
	}
	if n != r.Sidecar.ByteCount || fmt.Sprintf("%x", hash.Sum(nil)) != r.Sidecar.SHA256 {
		err = fmt.Errorf("%w: %s: SHA-256 mismatch", errSharedIntegrity, path)
	}
	s.mu.Lock()
	s.checked[path] = verifiedFile{info: info, err: err, hashMeasurement: sample}
	s.mu.Unlock()
	if err != nil {
		return err
	}
	_, err = f.Seek(0, io.SeekStart)
	return err
}

func verifiedStamp(r sharedResult) string {
	info, err := os.Stat(r.record + ".verified")
	if err != nil || info.ModTime().Before(timeFromStamp(r.Sidecar.LastVerifiedAt)) {
		return r.Sidecar.LastVerifiedAt
	}
	return info.ModTime().UTC().Format(time.RFC3339)
}

func timeFromStamp(stamp string) time.Time {
	t, _ := time.Parse(time.RFC3339, stamp)
	return t
}

func (s *sharedStore) revalidate(ctx context.Context, r sharedResult) error {
	return s.withKey(ctx, r.Key, func() error {
		// Origin freshness may be updated without modifying a winner record.
		f, err := os.OpenFile(r.record+".verified", os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o644)
		if err != nil {
			return err
		}
		_, err = f.Write([]byte{1})
		return errors.Join(err, f.Close())
	})
}

// A recipe can serve several host platforms. Keep the on-share facts separate
// from the requesting host's identity, file URL and live refresh progress.
type sharedKeyView struct {
	entry   Entry
	cutoff  time.Time
	pending bool
	err     error
}

func (s *sharedStore) readKey(key string, background, verifying bool) sharedKeyView {
	groups, err := s.groups(key)
	if err != nil || len(groups) == 0 {
		return sharedKeyView{err: err}
	}
	g, err := loadSharedGroup(groups[0], key)
	if err != nil {
		return sharedKeyView{err: err}
	}
	var view sharedKeyView
	if (g.primary != nil && g.primary.stoppedAt.IsZero()) || (g.backup != nil && g.backup.stoppedAt.IsZero()) {
		view.pending = true
		if g.backup == nil {
			view.cutoff = g.cutoff
		}
	}
	// The newest group's results were already read along with its claims.
	results, err := appendResults(g.results, groups[1:], key)
	if err != nil {
		view.err = err
		return view
	}
	e := &view.entry
	for _, r := range results {
		if e.Pointer != nil {
			e.PreviousBytes += r.Sidecar.ByteCount
			e.Generations = append(e.Generations, GenerationInfo{Name: r.Generation, Bytes: r.Sidecar.ByteCount})
			continue
		}
		// Keep serving a prior verified result during an integrity check,
		// without queuing hashes for every archived generation or fallback.
		if (verifying || e.Verifying) && !s.wasVerified(r.payload()) {
			continue
		}
		f, err := s.openResult(s.base, r, false, background)
		if err != nil {
			if errors.Is(err, errSharedVerifying) {
				e.Verifying = true
				s.mu.Lock()
				if v := s.checking[r.payload()]; v != nil {
					e.progress = v.progress.Snapshot()
					e.QueueDurationMs = v.wait
					if v.wait == nil {
						wait := time.Since(v.queued).Milliseconds()
						e.QueueDurationMs = &wait
					}
				}
				s.mu.Unlock()
			}
			continue
		}
		f.Close()
		if !e.Verifying {
			s.mu.Lock()
			e.hashMeasurement = s.checked[r.payload()].hashMeasurement
			s.mu.Unlock()
		}
		sc := r.Sidecar
		sc.LastVerifiedAt = verifiedStamp(r)
		e.Sidecar = &sc
		e.Pointer = &Pointer{SchemaVersion: SchemaVersion, UpstreamFilename: sc.UpstreamFilename,
			GenerationFile: r.Generation, SHA256: sc.SHA256, UpdatedAt: sc.LastVerifiedAt}
		e.CurrentBytes = sc.ByteCount
		e.Generations = append(e.Generations, GenerationInfo{Name: r.Generation, Bytes: sc.ByteCount, Current: true})
	}
	return view
}

func (s *sharedStore) entry(id ImageID, background bool) (Entry, time.Time, bool, error) {
	return s.entryFrom(id, background, nil)
}

func (s *sharedStore) entryFrom(id ImageID, background bool, views map[string]*sharedKeyView) (Entry, time.Time, bool, error) {
	var cutoff time.Time
	var checking Entry
	var pending bool
	for _, key := range sharedKeys(id) {
		view := views[key]
		if view == nil {
			v := s.readKey(key, background, checking.Verifying)
			view = &v
		}
		pending = pending || view.pending
		if !view.cutoff.IsZero() {
			cutoff = view.cutoff
		}
		if view.entry.Verifying && !checking.Verifying {
			checking = view.entry
		}
		if view.entry.Pointer != nil || view.err != nil {
			e := view.entry
			e.ID = id
			if checking.Verifying {
				e.Verifying, e.progress, e.hashMeasurement = true, checking.progress, checking.hashMeasurement
			}
			return e, cutoff, pending, view.err
		}
	}
	checking.ID = id
	return checking, cutoff, pending, nil
}

// Bound concurrent NAS metadata reads independently of the payload hash
// workers. Results live for one catalog walk so later polls see peer updates.
func (s *sharedStore) catalogViews(targets []ImageID) map[string]*sharedKeyView {
	views := make(map[string]*sharedKeyView)
	slots := make(chan struct{}, 4)
	var wg sync.WaitGroup
	for _, id := range targets {
		key := acquisitionKey(id, id.Variant)
		if views[key] != nil {
			continue
		}
		view := new(sharedKeyView)
		views[key] = view
		slots <- struct{}{}
		wg.Go(func() {
			defer func() { <-slots }()
			*view = s.readKey(key, true, false)
		})
	}
	wg.Wait()
	return views
}

func (s *sharedStore) open(id ImageID, generation string) (*os.File, os.FileInfo, error) {
	if !ValidGenerationName(generation) {
		return nil, nil, os.ErrNotExist
	}
	for _, arch := range ArchitecturesForHostPlatform(id.HostPlatform) {
		id.Arch, id.Variant = arch, VariantStable
		if !Supported(id) {
			continue
		}
		for _, key := range sharedKeys(id) {
			results, err := s.results(key)
			if err != nil {
				return nil, nil, err
			}
			for _, r := range results {
				if r.Generation != generation {
					continue
				}
				f, err := s.openVerified(context.Background(), r, false)
				if err != nil {
					return nil, nil, err
				}
				info, err := f.Stat()
				if err != nil {
					f.Close()
					return nil, nil, err
				}
				return f, info, nil
			}
		}
	}
	return nil, nil, os.ErrNotExist
}
