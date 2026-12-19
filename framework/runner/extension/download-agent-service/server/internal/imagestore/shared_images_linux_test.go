// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 42f77c4f-4f39-48be-9eed-6778134ffcf9

package imagestore

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

const sharedFixtureBytes = "publisher-verified shared image"

func TestSharedWindowsManualRecoveryDuringRefusal(t *testing.T) {
	for _, trigger := range []string{"scan", "ensure"} {
		t.Run(trigger, func(t *testing.T) {
			dir := t.TempDir()
			now := fixedNow
			opts := Options{ImagesDir: dir, ImagesMode: "nas", HostID: "lab-a", ImagesNetworkPath: "//nas/media",
				Fido: newFidoStub(t, stubSentinel).cfg, Now: func() time.Time { return now },
				imagesMountCheck: func() bool { return true }, Transport: refusingTransport{}}
			a := newTestAgent(t, opts)
			id := ImageID{HostPlatform: HostPlatformUTM, ImageKey: KeyWindows11, Arch: ArchARM64, Variant: VariantStable}
			flight, _ := a.startRefresh(id, false)
			<-flight.Done()
			if flight.Err() == nil {
				t.Fatal("expected a refused refresh")
			}
			row, _ := a.Entry(now, id)
			if row.ManualFallback == nil || row.ManualFallback.Folder != "//nas/media/macos.utm/guest.windows.11/manual/arm64.stable" {
				t.Fatalf("manual folder = %+v", row.ManualFallback)
			}
			body := testISO(t, 300, "ARM64")
			dropFile(t, a.store, id, "Win11_ARM64.iso", body, 0)
			if a.manualPass([]string{HostPlatformUTM}) != 0 {
				t.Fatal("an unsettled copy was adopted")
			}
			now = now.Add(manualSettle)
			if trigger == "scan" {
				if a.manualPass([]string{HostPlatformUTM}) != 1 {
					t.Fatal("the resolver cooldown blocked a settled manual drop")
				}
			} else if got := a.Ensure(now, id, Fingerprint{}); got.State != StateDownloading && got.State != StateReady {
				t.Fatalf("a settled manual drop should be adopted immediately: %+v", got)
			}
			if f, ok := a.flights.Lookup(a.flightKey(id)); ok {
				<-f.Done()
				if err := f.Err(); err != nil {
					t.Fatal(err)
				}
			}
			if got := a.Ensure(now, id, Fingerprint{}); got.State != StateReady || got.Image.SHA256 != sha256Hex(body) || got.Image.ManualFallback != nil {
				t.Fatalf("the adopted ISO is not servable during the refusal: %+v", got)
			}
			metrics := imageMeasurements(t, a.Ensure(now, id, Fingerprint{}).Image)
			if metrics["hashPhase"] != PhaseVerifying || metrics["adoptionHashDurationMs"] == nil ||
				metrics["hashDurationMs"] == nil || metrics["hashBytes"] != float64(len(body)) {
				t.Errorf("expected both adoption and readback measurements: %v", metrics)
			}
			opts.HostID = "lab-b"
			peer := newTestAgent(t, opts)
			entry, _, _, err := peer.shared.entry(id, false)
			if err != nil || entry.Sidecar == nil || entry.Sidecar.SHA256 != sha256Hex(body) {
				t.Fatalf("peer cannot verify the published NAS image: %+v, %v", entry, err)
			}
			if row, ok := peer.Entry(now, id); !ok || row.AdoptionHashDurationMs != nil || row.HashPhase != PhaseVerifying {
				t.Fatalf("peer attributed the writer's manual adoption to itself: %+v", row)
			}
		})
	}
}

type sharedFixture struct {
	active atomic.Int32
	peak   atomic.Int32
	gets   atomic.Int32
	open   chan *sharedFixtureBody
}

type sharedFixtureBody struct {
	ctx     context.Context
	bytes   *strings.Reader
	release chan error
	checked bool
	closed  chan struct{}
	owner   *sharedFixture
	once    sync.Once
}

func (b *sharedFixtureBody) Read(p []byte) (int, error) {
	if !b.checked {
		select {
		case err := <-b.release:
			if err != nil {
				return 0, err
			}
			b.checked = true
		case <-b.ctx.Done():
			return 0, b.ctx.Err()
		}
	}
	return b.bytes.Read(p)
}

func (b *sharedFixtureBody) Close() error {
	b.once.Do(func() {
		b.owner.active.Add(-1)
		close(b.closed)
	})
	return nil
}

func (f *sharedFixture) RoundTrip(req *http.Request) (*http.Response, error) {
	resp := &http.Response{StatusCode: http.StatusOK, Header: make(http.Header), Request: req}
	resp.Header.Set("Content-Length", fmt.Sprint(len(sharedFixtureBytes)))
	resp.Header.Set("Last-Modified", "Mon, 16 Nov 2026 21:00:00 GMT")
	if req.Method == http.MethodHead {
		resp.Body = http.NoBody
	} else if strings.HasSuffix(req.URL.Path, "/SHA256SUMS") {
		resp.Body = io.NopCloser(strings.NewReader(fmt.Sprintf("%x  resolute-server-cloudimg-amd64.img\n", sha256.Sum256([]byte(sharedFixtureBytes)))))
	} else {
		f.gets.Add(1)
		n := f.active.Add(1)
		for peak := f.peak.Load(); peak < n && !f.peak.CompareAndSwap(peak, n); peak = f.peak.Load() {
		}
		b := &sharedFixtureBody{ctx: req.Context(), bytes: strings.NewReader(sharedFixtureBytes),
			release: make(chan error, 1), closed: make(chan struct{}), owner: f}
		resp.Body = b
		f.open <- b
	}
	return resp, nil
}

func newSharedAgent(t *testing.T, root, owner string, ready func() bool, f *sharedFixture, poll time.Duration) *Agent {
	t.Helper()
	opts := Options{ImagesDir: root, ImagesMode: "nas", HostID: owner,
		SingleDownloadLimit: time.Second, imagesMountCheck: ready, Transport: f, sharedPoll: poll}
	if os.Getenv("YURUNA_IMAGES_TEST_UNC") != "" {
		opts.Logf = func(format string, args ...any) {
			fmt.Fprintf(os.Stderr, "%s: %s\n", owner, fmt.Sprintf(format, args...))
		}
	}
	agent, err := NewAgent(t.Context(), opts)
	if err != nil {
		t.Fatal(err)
	}
	return agent
}

func sharedBody(t *testing.T, f *sharedFixture) *sharedFixtureBody {
	t.Helper()
	select {
	case b := <-f.open:
		return b
	case <-time.After(8 * time.Second):
		t.Fatal("publisher body did not start")
		return nil
	}
}

func finishSharedFlight(t *testing.T, f *Flight) error {
	t.Helper()
	select {
	case <-f.Done():
		return f.Err()
	case <-time.After(12 * time.Second):
		stacks := make([]byte, 1<<20)
		n := runtime.Stack(stacks, true)
		t.Fatalf("shared flight did not stop at %+v\n%s", f.Progress.Snapshot(), stacks[:n])
		return nil
	}
}

func waitSharedCurrent(t *testing.T, a *Agent, id ImageID) EnsureResult {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for {
		result := a.Ensure(time.Now(), id, Fingerprint{})
		if result.HTTPStatus != 202 || time.Now().After(deadline) {
			return result
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func exerciseSharedClients(t *testing.T, stores [3]string, ready [3]func() bool, headStart time.Duration) {
	source := &sharedFixture{open: make(chan *sharedFixtureBody, 4)}
	agents := []*Agent{
		newSharedAgent(t, stores[0], "lab-a", ready[0], source, 20*time.Millisecond),
		newSharedAgent(t, stores[1], "lab-b", ready[1], source, 20*time.Millisecond),
		newSharedAgent(t, stores[2], "lab-c", ready[2], source, 20*time.Millisecond),
	}
	for _, agent := range agents {
		agent.opts.SingleDownloadLimit = headStart
	}
	kvm := ImageID{HostPlatformKVM, KeyUbuntuExtension, ArchAMD64, VariantStable}
	hyperv := ImageID{HostPlatformHyperV, KeyUbuntuExtension, ArchAMD64, VariantStable}
	first, _ := agents[0].startRefresh(kvm, false)
	primary := sharedBody(t, source)
	t.Log("primary started")
	before, _ := agents[1].startRefresh(hyperv, false)
	if err := finishSharedFlight(t, before); !errors.Is(err, errSharedPending) {
		t.Fatalf("second stream admitted before cutoff: %v", err)
	}
	if got := agents[1].Ensure(time.Now(), hyperv, Fingerprint{}); got.HTTPStatus != 202 || got.BackupEligibleAt == "" {
		t.Fatalf("pending peer has no NAS cutoff: %+v", got)
	}
	if source.gets.Load() != 1 {
		t.Fatalf("upstream GETs before cutoff: %d", source.gets.Load())
	}
	// Use the share clock for the actual persisted cutoff, including coarse
	// timestamp rounding. The native test can run on an emulated guest.
	group, err := agents[0].shared.snapshot(acquisitionKey(kvm, kvm.Variant))
	if err != nil {
		t.Fatal(err)
	}
	for until := time.Now().Add(headStart + 10*time.Second); ; {
		now, err := serverTime(group.dir)
		if err != nil {
			t.Fatal(err)
		}
		wait := group.cutoff.Sub(now)
		if wait <= 0 {
			break
		}
		if time.Now().Add(wait).After(until) {
			t.Fatalf("NAS clock did not reach the backup cutoff %v", group.cutoff)
		}
		time.Sleep(wait + 20*time.Millisecond)
	}
	second, _ := agents[1].startRefresh(hyperv, false)
	hedge := sharedBody(t, source)
	t.Log("backup started")
	third, _ := agents[2].startRefresh(kvm, false)
	if err := finishSharedFlight(t, third); !errors.Is(err, errSharedPending) {
		t.Fatalf("third body admitted: %v", err)
	}
	if source.peak.Load() != 2 || source.gets.Load() != 2 {
		t.Fatalf("upstream streams: %d maximum, %d total", source.peak.Load(), source.gets.Load())
	}
	primary.release <- nil
	t.Log("primary released to finish")
	if err := finishSharedFlight(t, first); err != nil {
		t.Fatal(err)
	}
	t.Log("primary published and stopped")
	if err := finishSharedFlight(t, second); err != nil {
		t.Fatal(err)
	}
	select {
	case <-hedge.closed:
	default:
		t.Fatal("second body still open after verified peer publication")
	}
	if firstRead := agents[2].Ensure(time.Now(), hyperv, Fingerprint{}); firstRead.HTTPStatus != 202 || firstRead.Image.Phase != PhaseVerifying {
		t.Fatalf("cold peer read did not return while the shared bytes were being checked: %+v", firstRead)
	}
	for i, a := range agents {
		answer := waitSharedCurrent(t, a, hyperv)
		if answer.HTTPStatus != 200 || answer.Image.ChecksumVerdict != VerdictVerified {
			t.Fatalf("agent %d cannot serve committed bytes: %+v", i, answer)
		}
		file, _, err := a.OpenGeneration(hyperv, answer.Image.Generation)
		if err != nil {
			t.Fatal(err)
		}
		data, err := io.ReadAll(file)
		file.Close()
		if err != nil || string(data) != sharedFixtureBytes {
			t.Fatalf("bad payload: %q %v", data, err)
		}
	}
	if source.gets.Load() != 2 {
		t.Fatalf("shared cache hit downloaded again: %d total GETs", source.gets.Load())
	}
	if err := agents[1].Delete(kvm); err == nil || err.Error() != ReasonSharedRetention {
		t.Fatalf("NAS deletion: %v", err)
	}
	if _, err := agents[1].PrunePrevious(hyperv); err == nil || err.Error() != ReasonSharedRetention {
		t.Fatalf("NAS pruning: %v", err)
	}
}

func TestSharedImagesHedgeAndReuseAcrossHostPlatforms(t *testing.T) {
	root := t.TempDir()
	check := func() bool { return true }
	exerciseSharedClients(t, [3]string{root, root, root}, [3]func() bool{check, check, check}, time.Second)
}

func TestSharedCatalogReadsEachRecipeOnce(t *testing.T) {
	// Each checked directory on this empty share costs a mount probe and a
	// remote stat. Block one probe until another independent key proceeds.
	var probes, active, peak atomic.Int32
	second := make(chan struct{})
	check := func() bool {
		n := active.Add(1)
		defer active.Add(-1)
		for p := peak.Load(); n > p && !peak.CompareAndSwap(p, n); p = peak.Load() {
		}
		switch probes.Add(1) {
		case 1:
			select {
			case <-second:
			case <-time.After(2 * time.Second):
				t.Error("one slow NAS key stalled all independent catalog reads")
			}
		case 2:
			close(second)
		}
		return true
	}
	agent := newSharedAgent(t, t.TempDir(), "lab-b", check, &sharedFixture{}, time.Second)
	keys := map[string]bool{}
	targets := agent.sharedTargets()
	for _, id := range targets {
		keys[acquisitionKey(id, id.Variant)] = true
	}
	rows, totals := agent.Catalog(time.Now())
	if len(rows) != len(targets) || totals.Images != 0 {
		t.Fatalf("empty NAS catalog has %d rows for %d targets, totals %+v", len(rows), len(targets), totals)
	}
	if reads := int(probes.Load()); reads != len(keys) {
		t.Errorf("empty NAS catalog used %d mount probes for %d distinct recipes", reads, len(keys))
	}
	if n := peak.Load(); n < 2 || n > 4 {
		t.Errorf("unexpected simultaneous NAS reads: %d", n)
	}
}

func TestInvalidSharedResultIsReportedAsIntegrityFailure(t *testing.T) {
	reader := newTestAgent(t, Options{
		ImagesDir: t.TempDir(), ImagesMode: "nas", HostID: "lab-b", imagesMountCheck: func() bool { return true },
		Transport: ubuntuFixture(t, []byte(sharedFixtureBytes), false, 0), Now: time.Now,
	})
	id := ImageID{HostPlatformKVM, KeyUbuntuServer26, ArchAMD64, VariantStable}
	group := filepath.Join(reader.shared.dir(acquisitionKey(id, id.Variant)), sharedRecord("group-", 1, ""))
	if err := os.MkdirAll(group, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(group, sharedRecord("result-", 1, ".json")), []byte("{}"), 0o644); err != nil {
		t.Fatal(err)
	}
	f, _ := reader.startRefresh(id, false)
	<-f.Done()
	result := reader.Ensure(time.Now(), id, Fingerprint{})
	if result.State != StateFailed || !strings.Contains(result.Error, "invalid shared image result") || result.FailureClass != "source_integrity" {
		t.Fatalf("invalid result classification: %+v", result)
	}
}

func TestSharedCatalogKeepsHostURLsAndVariantFallback(t *testing.T) {
	root := t.TempDir()
	writer := newTestAgent(t, Options{
		ImagesDir: root, ImagesMode: "nas", HostID: "lab-a", imagesMountCheck: func() bool { return true },
		Transport: ubuntuFixture(t, []byte(sharedFixtureBytes), false, 0), Now: time.Now,
	})
	id := ImageID{HostPlatformKVM, KeyUbuntuServer26, ArchAMD64, VariantStable}
	if err := writer.refreshNow(t.Context(), id, &Progress{}); err != nil {
		t.Fatal(err)
	}

	var probes atomic.Int32
	reader := newTestAgent(t, Options{
		ImagesDir: root, ImagesMode: "nas", HostID: "lab-b", imagesMountCheck: func() bool { probes.Add(1); return true },
		Transport: &failingTransport{err: io.ErrUnexpectedEOF}, Now: time.Now,
	})
	// A reader blocked by an occupied verification slot must not report the
	// wait as hashing time, or report a completed sample for unread bytes.
	reader.shared.verifySlots = make(chan struct{}, 1)
	reader.shared.verifySlots <- struct{}{}
	if got := reader.Ensure(time.Now(), id, Fingerprint{}); got.Image.Phase != PhaseVerifying {
		t.Fatalf("cold catalog entry skipped NAS verification: %+v", got)
	}
	time.Sleep(10 * time.Millisecond)
	waiting := imageMeasurements(t, reader.Ensure(time.Now(), id, Fingerprint{}).Image)
	<-reader.shared.verifySlots
	if ms, _ := waiting["queueDurationMs"].(float64); ms < 5 || waiting["phaseElapsedMs"] == nil || waiting["hashBytes"] != nil {
		t.Errorf("incorrect live verification queue measurements: %v", waiting)
	}
	current := waitSharedCurrent(t, reader, id)
	if current.HTTPStatus != http.StatusOK {
		t.Fatalf("verified generation unavailable: %+v", current)
	}
	metrics := imageMeasurements(t, current.Image)
	if ms, _ := metrics["queueDurationMs"].(float64); ms < 5 || metrics["hashDurationMs"] == nil ||
		metrics["hashBytes"] != float64(len(sharedFixtureBytes)) || metrics["hashPhase"] != PhaseVerifying || metrics["hashCompletedAt"] == nil {
		t.Errorf("missing completed NAS measurement: %v", metrics)
	}
	probes.Store(0)
	if _, found := reader.Entry(time.Now(), id); !found || probes.Load() != 2 {
		t.Errorf("expected one directory probe and one payload probe, found=%t probes=%d", found, probes.Load())
	}
	// The next stable group has a claim but no result. Both host platforms and
	// the daily fallback must still see the older verified generation.
	key := acquisitionKey(id, id.Variant)
	latest, err := writer.shared.snapshot(key)
	if err != nil || len(latest.results) != 1 {
		t.Fatalf("missing published generation: %+v %v", latest, err)
	}
	if _, err := writer.shared.admit(t.Context(), key, "lab-a", latest.results[0].record, time.Hour); err != nil {
		t.Fatal(err)
	}
	rows, totals := reader.Catalog(time.Now())
	seen := map[ImageID]bool{}
	for _, row := range rows {
		if row.ImageKey != id.ImageKey || row.Arch != id.Arch {
			continue
		}
		request := ImageID{row.HostPlatform, row.ImageKey, row.Arch, row.Variant}
		seen[request] = true
		if measured := imageMeasurements(t, row); measured["hashCompletedAt"] != metrics["hashCompletedAt"] || measured["adoptionHashDurationMs"] != nil {
			t.Errorf("a cache hit must keep its original sample: %v", measured)
		}
		if row.ResolvedVariant != VariantStable || row.Generation != current.Image.Generation || row.FileURL != FileURL(request, current.Image.Generation) ||
			!row.RefreshInFlight || row.BackupEligibleAt == "" {
			t.Errorf("incorrect shared row: %+v", row)
		}
	}
	for _, host := range []string{HostPlatformKVM, HostPlatformHyperV} {
		for _, variant := range []string{VariantStable, VariantDaily} {
			if !seen[ImageID{host, id.ImageKey, id.Arch, variant}] {
				t.Errorf("missing %s %s row", host, variant)
			}
		}
	}
	if totals.Images != 1 || totals.Bytes != int64(len(sharedFixtureBytes)) {
		t.Fatalf("shared generation counted more than once: %+v", totals)
	}
}

// Independent disposable CIFS mounts are provided by the integration fixture.
// The test creates and removes only its own child under those mounts.
func TestSharedSMBClients(t *testing.T) {
	unc := os.Getenv("YURUNA_IMAGES_TEST_UNC")
	if unc == "" {
		t.Skip("three independent disposable CIFS mounts are required")
	}
	var stores [3]string
	var ready [3]func() bool
	for i, name := range []string{"YURUNA_IMAGES_TEST_MOUNT_A", "YURUNA_IMAGES_TEST_MOUNT_B", "YURUNA_IMAGES_TEST_MOUNT_C"} {
		dir := os.Getenv(name)
		if dir == "" || !imagesMounted(dir, unc) {
			t.Fatalf("%s=%q is not the expected SMB mount %q", name, dir, unc)
		}
		stores[i] = dir
		ready[i] = func() bool { return imagesMounted(dir, unc) }
	}
	dir, err := os.MkdirTemp(stores[0], "shared-images-test-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	for i := range stores {
		stores[i] = filepath.Join(stores[i], filepath.Base(dir))
	}
	lock, err := lockImagesKey(t.Context(), filepath.Join(stores[0], "client-lock"))
	if err != nil {
		t.Fatal(err)
	}
	contender, finish := context.WithTimeout(t.Context(), 300*time.Millisecond)
	other, err := lockImagesKey(contender, filepath.Join(stores[1], "client-lock"))
	finish()
	lock.Close()
	if other != nil {
		other.Close()
	}
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("second CIFS client bypassed server lock: %v", err)
	}
	if other, err := lockImagesKey(t.Context(), filepath.Join(stores[1], "client-lock")); err != nil {
		t.Fatal(err)
	} else {
		other.Close()
	}
	if err := os.WriteFile(filepath.Join(stores[0], "committed"), []byte("first"), 0o644); err != nil {
		t.Fatal(err)
	}
	second := filepath.Join(stores[2], "late-candidate")
	if err := os.WriteFile(second, []byte("second"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := renameImagesNoReplace(second, filepath.Join(stores[2], "committed")); !errors.Is(err, os.ErrExist) {
		t.Fatalf("stale CIFS client could overwrite its peer: %v", err)
	}
	exerciseSharedClients(t, stores, ready, 20*time.Second)
}

func TestSharedImagesReplacesOnlyAClosedFailure(t *testing.T) {
	root := t.TempDir()
	source := &sharedFixture{open: make(chan *sharedFixtureBody, 4)}
	check := func() bool { return true }
	a := newSharedAgent(t, root, "lab-a", check, source, 10*time.Millisecond)
	b := newSharedAgent(t, root, "lab-b", check, source, 10*time.Millisecond)
	id := ImageID{HostPlatformKVM, KeyUbuntuExtension, ArchAMD64, VariantStable}
	first, _ := a.startRefresh(id, false)
	original := sharedBody(t, source)
	original.release <- errors.New("publisher failure")
	if err := finishSharedFlight(t, first); err == nil {
		t.Fatal("origin failure was hidden")
	}
	retry, _ := a.startRefresh(id, false)
	if err := finishSharedFlight(t, retry); !errors.Is(err, errSharedPending) {
		t.Fatalf("failed host retried during backoff: %v", err)
	}
	second, _ := b.startRefresh(id, false)
	replacement := sharedBody(t, source)
	replacement.release <- nil
	if err := finishSharedFlight(t, second); err != nil {
		t.Fatal(err)
	}
	if source.gets.Load() != 2 || source.peak.Load() != 1 {
		t.Fatalf("replacement overlapped with the original: %d total, %d max", source.gets.Load(), source.peak.Load())
	}
}

func TestSharedImagesUncertainClaimIsRetained(t *testing.T) {
	root := t.TempDir()
	source := &sharedFixture{open: make(chan *sharedFixtureBody, 4)}
	var mounted atomic.Bool
	mounted.Store(true)
	a := newSharedAgent(t, root, "lab-a", mounted.Load, source, 5*time.Millisecond)
	b := newSharedAgent(t, root, "lab-a", func() bool { return true }, source, 5*time.Millisecond)
	id := ImageID{HostPlatformKVM, KeyUbuntuExtension, ArchAMD64, VariantStable}
	first, _ := a.startRefresh(id, false)
	body := sharedBody(t, source)
	mounted.Store(false)
	if err := finishSharedFlight(t, first); err == nil {
		t.Fatal("mount loss was hidden")
	}
	select {
	case <-body.closed:
	default:
		t.Fatal("body was left open when the share became unavailable")
	}
	restarted, _ := b.startRefresh(id, false)
	if err := finishSharedFlight(t, restarted); !errors.Is(err, errSharedPending) {
		t.Fatalf("restarted process reused uncertain reservation: %v", err)
	}
	if source.gets.Load() != 1 {
		t.Fatalf("restarted process opened an upstream request: %d", source.gets.Load())
	}
	if res := a.Ensure(time.Now(), id, Fingerprint{}); res.HTTPStatus != 503 || res.Reason != ReasonImagesUnavailable {
		t.Fatalf("unexpected mount readiness result: %+v", res)
	}
}

func TestSharedImagesDoesNotGiveUpForCorruptPeerBytes(t *testing.T) {
	root := t.TempDir()
	source := &sharedFixture{open: make(chan *sharedFixtureBody, 4)}
	check := func() bool { return true }
	a := newSharedAgent(t, root, "lab-a", check, source, 10*time.Millisecond)
	b := newSharedAgent(t, root, "lab-b", check, source, 10*time.Millisecond)
	badPeer := make(chan struct{}, 1)
	b.opts.Audit = func(event AuditEvent) {
		if event.Action == "verify-peer" && event.Outcome == "failed" {
			select {
			case badPeer <- struct{}{}:
			default:
			}
		}
	}
	id := ImageID{HostPlatformKVM, KeyUbuntuExtension, ArchAMD64, VariantStable}
	key := acquisitionKey(id, VariantStable)
	first, _ := a.startRefresh(id, false)
	primary := sharedBody(t, source)
	g, err := a.shared.snapshot(key)
	if err != nil {
		t.Fatal(err)
	}
	past := time.Now().Add(-10 * time.Second)
	if err := os.Chtimes(g.primary.path, past, past); err != nil {
		t.Fatal(err)
	}
	second, _ := b.startRefresh(id, false)
	hedge := sharedBody(t, source)
	winner := func() sharedResult {
		// Pause B's verification until A's committed payload has been damaged.
		// A's verification cache is independent, so publication can finish.
		b.shared.mu.Lock()
		defer b.shared.mu.Unlock()
		primary.release <- nil
		if err := finishSharedFlight(t, first); err != nil {
			t.Fatal(err)
		}
		results, err := a.shared.results(key)
		if err != nil || len(results) != 1 {
			t.Fatalf("expected one committed result: %v %v", results, err)
		}
		winner := results[0]
		verified, err := a.shared.openVerified(t.Context(), winner, false)
		if err != nil {
			t.Fatal(err)
		}
		original, err := verified.Stat()
		verified.Close()
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(winner.payload(), []byte(strings.Repeat("!", len(sharedFixtureBytes))), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.Chtimes(winner.payload(), original.ModTime(), original.ModTime()); err != nil {
			t.Fatal(err)
		}
		return winner
	}()
	select {
	case <-badPeer:
	case <-time.After(5 * time.Second):
		t.Fatal("corrupt peer payload did not fail verification")
	}
	select {
	case <-hedge.closed:
		t.Fatal("contender stopped in favor of a corrupt result")
	default:
	}
	if f, _, err := a.OpenGeneration(id, winner.Generation); err == nil {
		f.Close()
		t.Fatal("served corrupt peer bytes")
	}
	hedge.release <- nil
	if err := finishSharedFlight(t, second); err != nil {
		t.Fatal(err)
	}
	results, err := b.shared.results(key)
	if err != nil || len(results) != 2 || results[0].Replaces != filepath.Base(winner.record) {
		t.Fatalf("expected an immutable replacement for the corrupt result: %v %v", results, err)
	}
	if result := waitSharedCurrent(t, b, id); result.HTTPStatus != 200 || result.Image.Generation != results[0].Generation {
		t.Fatalf("replacement was not selected: %+v", result)
	}
}

func TestSharedImagesDoesNotIgnoreIncompleteReservation(t *testing.T) {
	root := t.TempDir()
	source := &sharedFixture{open: make(chan *sharedFixtureBody, 4)}
	a := newSharedAgent(t, root, "lab-a", func() bool { return true }, source, 10*time.Millisecond)
	id := ImageID{HostPlatformKVM, KeyUbuntuExtension, ArchAMD64, VariantStable}
	group := filepath.Join(a.shared.dir(acquisitionKey(id, VariantStable)), sharedRecord("group-", 1, ""))
	if err := os.MkdirAll(group, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(group, sharedRecord("primary-", 1, ".json")), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	f, _ := a.startRefresh(id, false)
	if err := finishSharedFlight(t, f); err == nil {
		t.Fatal("an incomplete claim was ignored")
	}
	if source.gets.Load() != 0 {
		t.Fatal("new upstream stream opened despite ambiguous existing claim")
	}
}

func TestImagesMountMatchesTheExpectedShare(t *testing.T) {
	for _, tc := range []struct {
		line string
		ok   bool
	}{
		{"40 20 0:44 / /mnt/yuruna-images rw - cifs //NAS/work/yuruna.images rw", true},
		{"40 20 0:44 /yuruna.images /mnt/yuruna-images rw - cifs //NAS/work rw", true},
		{"40 20 0:44 / /mnt/yuruna-images rw - cifs //NAS/work rw", false},
		{"40 20 0:44 / /mnt/yuruna-images rw - tmpfs //NAS/work/yuruna.images rw", false},
		{"40 20 0:44 / /mnt/other rw - cifs //NAS/work/yuruna.images rw", false},
		{"40 20 0:44 /other /mnt/yuruna-images rw - cifs //NAS/work/yuruna.images rw", false},
		{"40 20 0:44 / /mnt/yuruna-images rw - cifs //NAS/work/yuruna.images rw,nobrl", false},
		{"40 20 0:44 / /mnt/yuruna-images ro - cifs //NAS/work/yuruna.images rw", false},
	} {
		if ok := matchesImagesMount(strings.NewReader(tc.line), "/mnt/yuruna-images", "//nas/work/yuruna.images"); ok != tc.ok {
			t.Errorf("unexpected mount match for %q: %v", tc.line, ok)
		}
	}
}

func TestLocalModeUsesTheImagesMountAndRefusesAnUnmountedDirectory(t *testing.T) {
	images := t.TempDir()
	pool := t.TempDir()
	legacy := filepath.Join(pool, "images")
	if err := os.Mkdir(legacy, 0o755); err != nil {
		t.Fatal(err)
	}
	source := &sharedFixture{open: make(chan *sharedFixtureBody, 4)}
	var mounted atomic.Bool
	a, err := NewAgent(t.Context(), Options{
		ImagesDir: images, ImagesMode: "local", PoolDir: pool, imagesMountCheck: mounted.Load, Transport: source,
	})
	if err != nil {
		t.Fatal(err)
	}
	id := ImageID{HostPlatformKVM, KeyUbuntuExtension, ArchAMD64, VariantStable}
	if answer := a.Ensure(time.Now(), id, Fingerprint{}); answer.HTTPStatus != 503 || answer.Reason != ReasonImagesUnavailable {
		t.Fatalf("bare image mountpoint accepted: %+v", answer)
	}
	mounted.Store(true)
	f, _ := a.startRefresh(id, false)
	body := sharedBody(t, source)
	body.release <- nil
	if err := finishSharedFlight(t, f); err != nil {
		t.Fatal(err)
	}
	if _, found := a.Entry(time.Now(), id); !found {
		t.Fatal("local mode did not publish the image")
	}
	if entries, err := os.ReadDir(legacy); err != nil || len(entries) != 0 {
		t.Fatalf("legacy pool path has image writes: %v %v", entries, err)
	}
	if _, err := os.Stat(filepath.Join(images, id.HostPlatform, id.ImageKey)); err != nil {
		t.Fatal(err)
	}
	mounted.Store(false)
	if ce, found := a.Entry(time.Now(), id); found {
		t.Fatalf("published bytes exposed after unmount: %+v", ce)
	}
}
