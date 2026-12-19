// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 42644eba-c8df-46eb-8420-df54490805ee

package imagestore

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strings"
	"sync"
	"time"

	"download-agent-service/internal/config"

	"yuruna.com/framework/runner/extension/extension-sdk/pool"
)

// Entry states surfaced to the UI and to ensure clients.
const (
	StateFresh       = "fresh"
	StateStale       = "stale"
	StateDownloading = "downloading"
	StateFailed      = "failed"
	StateAbsent      = "absent"
	StateDeleting    = "deleting"
	StateReady       = "ready"
	StateUnsupported = "unsupported"
	StateUnavailable = "unavailable"
)

// Machine-readable refusal reasons, per the control-route convention.
const (
	ReasonPoolUnavailable   = "pool-unavailable"
	ReasonImagesUnavailable = "images-unavailable"
	ReasonSharedRetention   = "shared-images-retained"
	ReasonLeaseReadOnly     = "lease-read-only"
	ReasonUnsupported       = "unsupported-image"
	// ReasonDeleting answers for an identity whose delete is still running: a
	// download started then would land bytes the delete is removing.
	ReasonDeleting = "deleting"
	// ReasonPoolWalkFailed stands in for any share-level failure while reading
	// the pool. The wire contract is a fixed token, so the underlying error goes
	// to the log and the audit record instead of into the response -- where it
	// would both break that contract and echo the pool path on an open route.
	ReasonPoolWalkFailed = "pool-walk-failed"
)

// Network budgets. Connect and header timeouts are short so an unreachable
// origin fails in seconds -- a stale lab must degrade fast, not after a long
// poll budget -- while the body stream itself is unbounded because a cold ISO
// legitimately takes hours.
const (
	dialTimeout           = 10 * time.Second
	responseHeaderTimeout = 30 * time.Second
	probeTimeout          = 60 * time.Second
	downloadDeadline      = 6 * time.Hour
)

// firstDownloadBackoff is how long a failed first-ever download is reported as
// failed before another attempt is made. Without it every poll from every host
// finds no flight, starts a fresh download and re-hammers a dead origin, while
// the client never sees anything but 202 for its whole poll budget.
const firstDownloadBackoff = 5 * time.Minute

var errChecksumMismatch = errors.New("checksum mismatch")

// AuditEvent is one recorded pool mutation.
type AuditEvent struct {
	AtUTC        string
	Action       string
	HostPlatform string
	ImageKey     string
	Arch         string
	Variant      string
	Outcome      string
	Detail       string
}

// AuditFunc receives every mutation the agent performs. Best effort by
// contract: the mutation proceeds whether or not the sink succeeds.
type AuditFunc func(AuditEvent)

// Options configures an Agent.
type Options struct {
	PoolDir string
	// PoolNetworkPath is the share as the rest of the lab reaches it
	// (//server/share/...), used only to name pool folders to an operator. The
	// agent's own paths are always the local mount: an operator standing in
	// front of a browser needs the address their file manager understands, not
	// the guest's mount point.
	PoolNetworkPath     string
	ImagesDir           string
	ImagesNetworkPath   string
	ImagesMode          string
	SingleDownloadLimit time.Duration
	imagesMountCheck    func() bool
	sharedPoll          time.Duration
	ScanInterval        time.Duration
	Freshness           time.Duration
	PrefetchLead        time.Duration
	AutoSeed            bool
	AggregatorURL       string
	HostID              string
	VMName              string
	AgentVersion        string
	ProxyHTTP           string
	ProxyHTTPS          string
	ProxyCA             string
	// Fido locates the interpreter and the vendored script the best-effort
	// Windows 11 family needs. Its zero value searches the standard install
	// locations, so an agent VM that never installed them simply reports the
	// family unavailable.
	Fido  FidoConfig
	Audit AuditFunc
	// Transport replaces the direct transport for resolver fetches, probes,
	// checksums and byte downloads. It is what lets the suite drive the whole
	// pipeline against an in-process fixture instead of the real internet, so it
	// passes on an offline build VM.
	Transport http.RoundTripper
	// Now is injectable so scanner-window tests do not depend on wall clock.
	Now func() time.Time
	// Logf receives operational lines; nil discards them.
	Logf func(format string, args ...any)
}

// Fingerprint is what a host already holds locally, sent with ensure.
type Fingerprint struct {
	Filename  string `json:"filename"`
	ByteCount int64  `json:"byteCount"`
	SHA256    string `json:"sha256"`
}

// CatalogEntry is one row of the catalog: the on-disk facts plus the live view.
type CatalogEntry struct {
	HostPlatform string `json:"hostPlatform"`
	ImageKey     string `json:"imageKey"`
	Arch         string `json:"arch"`
	Variant      string `json:"variant"`
	State        string `json:"state"`
	Supported    bool   `json:"supported"`
	// BestEffort marks a family the agent may not be able to serve at all, and
	// UnavailableReason says why this agent cannot. Together they are what keeps
	// a row from reading as a plain "not fetched yet": a Windows 11 row on an
	// agent with no Fido is not waiting for a download, it is never going to get
	// one until an operator installs the tooling.
	BestEffort        bool   `json:"bestEffort,omitempty"`
	UnavailableReason string `json:"unavailableReason,omitempty"`
	// Only a confirmed Microsoft refusal suppresses a host's own resolver.
	// Other failures (including a missing interpreter) are agent-local.
	WindowsRefusedUntilUTC string `json:"windowsRefusedUntilUtc,omitempty"`
	// ManualFallback is the way to this artifact that does not go through the
	// agent at all, carried on a row whose resolver cannot produce one. A
	// resolver failure the operator cannot act on is the same dead end as no row
	// at all, and for this family there is something they can do about it.
	ManualFallback   *ManualFallback `json:"manualFallback,omitempty"`
	UpstreamFilename string          `json:"upstreamFilename,omitempty"`
	Generation       string          `json:"generation,omitempty"`
	FileURL          string          `json:"fileUrl,omitempty"`
	SourceURL        string          `json:"sourceUrl,omitempty"`
	SHA256           string          `json:"sha256,omitempty"`
	ChecksumVerdict  string          `json:"checksumVerdict,omitempty"`
	ByteCount        int64           `json:"byteCount,omitempty"`
	LastModified     string          `json:"lastModified,omitempty"`
	// ResolvedVariant names the preference the bytes actually came from, which
	// differs from Variant whenever preference-with-fallback fired.
	ResolvedVariant    string         `json:"resolvedVariant,omitempty"`
	CurrentBytes       int64          `json:"currentBytes"`
	PreviousBytes      int64          `json:"previousBytes"`
	GenerationCount    int            `json:"generationCount"`
	DownloadedAt       string         `json:"downloadedAt,omitempty"`
	LastVerifiedAt     string         `json:"lastVerifiedAt,omitempty"`
	ExpiresAt          string         `json:"expiresAt,omitempty"`
	SecondsToExpiry    int64          `json:"secondsToExpiry"`
	RefreshInFlight    bool           `json:"refreshInFlight"`
	BackupEligibleAt   string         `json:"backupEligibleAt,omitempty"`
	Phase              string         `json:"phase,omitempty"`
	BytesDone          int64          `json:"bytesDone,omitempty"`
	BytesTotal         int64          `json:"bytesTotal,omitempty"`
	LastError          string         `json:"lastError,omitempty"`
	LastErrorCode      string         `json:"lastErrorCode,omitempty"`
	LastErrorArguments map[string]any `json:"lastErrorArguments,omitempty"`

	hashMeasurement
	AdoptionHashDurationMs *int64 `json:"adoptionHashDurationMs,omitempty"`
	PhaseElapsedMs         int64  `json:"phaseElapsedMs,omitempty"`
}

// Totals is the pool footprint, with the per-hostPlatform subtotals that answer
// "what is eating the share".
type Totals struct {
	Images         int              `json:"images"`
	Bytes          int64            `json:"bytes"`
	CurrentBytes   int64            `json:"currentBytes"`
	PreviousBytes  int64            `json:"previousBytes"`
	ByHostPlatform map[string]int64 `json:"byHostType"`
}

// Status is the agent's own snapshot for /api/v1/status and the UI header.
type Status struct {
	PoolDir             string      `json:"poolDir"`
	ImagesDir           string      `json:"imagesDir"`
	PoolAvailable       bool        `json:"poolAvailable"`
	ImagesAvailable     bool        `json:"imagesAvailable"`
	ImagesMode          string      `json:"imagesMode,omitempty"`
	ReadOnly            bool        `json:"readOnly"`
	LeaseHolder         string      `json:"leaseHolder,omitempty"`
	LeaseError          string      `json:"leaseError,omitempty"`
	ScanIntervalSeconds int         `json:"scanIntervalSeconds"`
	FreshnessSeconds    int         `json:"freshnessSeconds"`
	PrefetchLeadSeconds int         `json:"prefetchLeadSeconds"`
	LastScanUTC         string      `json:"lastScanUtc,omitempty"`
	NextScanUTC         string      `json:"nextScanUtc,omitempty"`
	Scans               int         `json:"scans"`
	StagingSwept        int         `json:"stagingSwept"`
	AutoSeed            bool        `json:"autoSeed"`
	LastSeed            SeedOutcome `json:"lastSeed"`
	InFlight            int         `json:"inFlight"`
	ProxyConfigured     bool        `json:"proxyConfigured"`
	// BestEffort answers, once for the whole agent, "can this agent serve the
	// families that depend on optional tooling". Without it an operator reading
	// the table can only guess whether a Windows row is idle or impossible.
	BestEffort []FamilyStatus `json:"bestEffort"`
	Totals     Totals         `json:"totals"`
}

// FamilyStatus is one best-effort family's usability on this agent.
type FamilyStatus struct {
	ImageKey  string `json:"imageKey"`
	Available bool   `json:"available"`
	Reason    string `json:"reason,omitempty"`
}

// EnsureResult is the ensure protocol's answer.
type EnsureResult struct {
	FailureClass     string       `json:"failureClass,omitempty"`
	HTTPStatus       int          `json:"-"`
	State            string       `json:"state"`
	Reason           string       `json:"reason,omitempty"`
	LocalCurrent     bool         `json:"localCurrent,omitempty"`
	Stale            bool         `json:"stale,omitempty"`
	RefreshInFlight  bool         `json:"refreshInFlight,omitempty"`
	BackupEligibleAt string       `json:"backupEligibleAt,omitempty"`
	BytesDone        int64        `json:"bytesDone,omitempty"`
	BytesTotal       int64        `json:"bytesTotal,omitempty"`
	Error            string       `json:"error,omitempty"`
	Image            CatalogEntry `json:"image"`
}

// Agent ties the pool store, the resolvers, the download pipeline, the lease and
// the auto-seed pass together.
type Agent struct {
	opts     Options
	store    *Store
	resolver *Resolver
	lease    *LeaseManager
	shared   *sharedStore
	flights  *Group

	// direct answers resolver fetches, HEAD probes and checksum fetches. It is
	// NEVER proxied: the caching proxy pins .iso/.zip with
	// override-expire/override-lastmod and runs offline_mode after cache warming, so a
	// proxied probe would hand back headers frozen during cache warming and certify
	// staleness as freshness forever.
	direct      *http.Client
	directBytes *http.Client
	proxyBytes  *http.Client

	// pool answers "which host platforms does this lab run", which is what the
	// auto-seed pass downloads for. It is a separate client from direct because
	// it talks to the aggregator rather than to an origin: the aggregator's leaf
	// is signed by the proxy CA, which this guest has no trust-store entry for, so
	// a client built for public origins cannot complete that handshake at all.
	pool *pool.Client

	mu                  sync.Mutex
	lastScan            time.Time
	nextScan            time.Time
	scans               int
	stagingSwept        int
	lastSeed            SeedOutcome
	lastErr             map[string]string
	lastErrPresentation map[string]errorPresentation
	// lastErrAt stamps lastErr so a first-ever download that failed can be
	// reported as failed for a back-off window instead of being restarted by
	// every poll.
	lastErrAt          map[string]time.Time
	lastFailureClass   map[string]string
	adoptions          map[string]adoptionMeasurement
	deleting           map[string]bool
	knownHostPlatforms []string

	// lastFidoAttempt is the full capture of the most recent Fido run, whatever
	// started it (scan, ensure, or the diagnostics test route).
	lastFidoAttempt *FidoAttempt

	// Interpreter facts for the diagnostics surface, probed lazily and cached:
	// a render must not pay a .NET runtime startup on every request.
	pwshVersion    string
	pwshVersionErr string
	pwshProbedAt   time.Time
}

// fidoFailureTTL is how long one failed Fido run keeps its architecture marked
// unavailable.
const fidoFailureTTL = time.Hour

// NewAgent builds an Agent. base is the long-lived context every flight inherits
// from, so an ensure that answers 202 and returns leaves the download running.
func NewAgent(base context.Context, opts Options) (*Agent, error) {
	if opts.ImagesMode != "" && opts.ImagesMode != "nas" && opts.ImagesMode != "local" {
		return nil, fmt.Errorf("unknown image storage mode %q", opts.ImagesMode)
	}
	if opts.ImagesMode == "nas" && strings.TrimSpace(opts.HostID) == "" {
		return nil, errors.New("NAS images coordination requires a host id")
	}
	if opts.SingleDownloadLimit == 0 {
		opts.SingleDownloadLimit = config.DefaultSingleDownloadLimit
	}
	if opts.SingleDownloadLimit < time.Second || opts.SingleDownloadLimit%time.Second != 0 {
		return nil, errors.New("single-download-limit must be a positive integer number of seconds")
	}
	if opts.ScanInterval <= 0 {
		opts.ScanInterval = config.DefaultScanInterval
	}
	if opts.Freshness <= 0 {
		opts.Freshness = config.DefaultFreshness
	}
	if opts.PrefetchLead < 0 {
		opts.PrefetchLead = config.DefaultPrefetchLead
	}
	if opts.PrefetchLead >= opts.Freshness {
		// A lead at or beyond the freshness window makes DueForRefresh true for
		// every entry at every moment, so the scanner would re-verify the whole
		// pool on every pass forever.
		clamped := opts.Freshness / 2
		if opts.Logf != nil {
			opts.Logf("prefetch lead %s is not shorter than freshness %s, which would make every entry permanently due; clamped to %s",
				opts.PrefetchLead, opts.Freshness, clamped)
		}
		opts.PrefetchLead = clamped
	}
	if opts.Now == nil {
		opts.Now = time.Now
	}
	var direct http.RoundTripper = newDirectTransport()
	if opts.Transport != nil {
		direct = opts.Transport
	}
	a := &Agent{
		opts:               opts,
		store:              NewStore(opts.PoolDir),
		direct:             &http.Client{Transport: direct, Timeout: probeTimeout},
		directBytes:        &http.Client{Transport: direct},
		flights:            NewGroup(base),
		lastErr:            map[string]string{},
		lastErrAt:          map[string]time.Time{},
		lastFailureClass:   map[string]string{},
		adoptions:          map[string]adoptionMeasurement{},
		deleting:           map[string]bool{},
		knownHostPlatforms: append([]string(nil), HostPlatforms...),
	}
	poolOpts := pool.Options{BaseURL: opts.AggregatorURL, Timeout: probeTimeout, CacheTTL: pool.NoCache}
	if opts.Transport != nil {
		poolOpts.HTTPClient = &http.Client{Transport: opts.Transport, Timeout: probeTimeout}
	}
	a.pool = pool.New(poolOpts)
	a.resolver = NewResolver(a.direct)
	fido := opts.Fido
	fido.Observe = a.noteFidoAttempt
	// One gate for the whole agent: it is what makes the family's resolve
	// shared between the rows instead of one Microsoft session per row.
	if fido.Gate == nil {
		fido.Gate = NewFidoGate(opts.Now)
	}
	a.resolver.Fido = fido
	leasePath := config.LeaseFileFor(opts.PoolDir)
	if opts.ImagesMode != "" || opts.ImagesDir != "" {
		leasePath = ""
		a.store.imageStorageDirectory = opts.ImagesDir
		a.store.mountCheck = opts.imagesMountCheck
		if a.store.mountCheck == nil {
			a.store.mountCheck = func() bool { return imagesMounted(opts.ImagesDir, opts.ImagesNetworkPath) }
		}
	}
	if opts.ImagesMode == "nas" {
		poll := opts.sharedPoll
		if poll <= 0 {
			poll = 5 * time.Second
		}
		a.shared = &sharedStore{store: a.store, base: a.flights.Base, poll: poll,
			checked: make(map[string]verifiedFile), checking: make(map[string]*verification), verifySlots: make(chan struct{}, config.MaxSeedConcurrency)}
	}
	a.lease = NewLeaseManager(leasePath, opts.HostID, opts.VMName,
		time.Duration(config.LeaseExpiryFactor)*opts.ScanInterval)
	a.store.stagingOwner = stagingOwner(a.lease.identity())

	if strings.TrimSpace(opts.ProxyHTTPS) != "" && strings.TrimSpace(opts.ProxyCA) == "" {
		// squid impersonates the origin on the ssl-bump port, so without its CA
		// in the root pool every HTTPS byte fetch fails TLS and falls back to
		// direct. The cache is then bypassed for every artifact with no other
		// symptom, which is why this is said out loud once at startup.
		a.logf("proxy-https %s is set with no --proxy-ca: HTTPS byte fetches cannot trust the ssl-bump port and will fall back to direct, bypassing the cache", opts.ProxyHTTPS)
	}

	pc, err := newProxyTransport(opts.ProxyHTTP, opts.ProxyHTTPS, opts.ProxyCA)
	if err != nil {
		// A broken proxy breadcrumb must not stop the agent: every byte fetch
		// falls back to direct anyway.
		a.logf("proxy transport unusable, downloads go direct: %v", err)
	} else if pc != nil {
		a.proxyBytes = &http.Client{Transport: pc}
	}
	return a, nil
}

// Store exposes the pool layout (byte serving, tests).
func (a *Agent) Store() *Store { return a.store }

// Lease exposes the single-writer lease state.
func (a *Agent) Lease() *LeaseManager { return a.lease }

// PoolAvailable reports whether the pool share is usable right now.
func (a *Agent) PoolAvailable() bool { return a.store.Available() }

func (a *Agent) ImagesMode() string { return a.opts.ImagesMode }

func (a *Agent) StorageFailureReason() string {
	if a.store.mountCheck != nil {
		return ReasonImagesUnavailable
	}
	return ReasonPoolUnavailable
}

func (a *Agent) now() time.Time { return a.opts.Now() }

func (a *Agent) logf(format string, args ...any) {
	if a.opts.Logf != nil {
		a.opts.Logf("%s", diagnosticText(fmt.Sprintf(format, args...)))
	}
}

func (a *Agent) audit(action string, id ImageID, outcome, detail string) {
	if a.opts.Audit == nil {
		return
	}
	a.opts.Audit(AuditEvent{
		AtUTC:        a.now().UTC().Format(time.RFC3339),
		Action:       action,
		HostPlatform: id.HostPlatform, ImageKey: id.ImageKey, Arch: id.Arch, Variant: id.Variant,
		Outcome: outcome, Detail: diagnosticText(detail),
	})
}

// --- REGION: HTTP clients
func newDirectTransport() *http.Transport {
	t := http.DefaultTransport.(*http.Transport).Clone()
	// Proxy: nil, explicitly. Inheriting the environment's proxy variables would
	// silently route the freshness probes through the caching proxy.
	t.Proxy = nil
	t.ResponseHeaderTimeout = responseHeaderTimeout
	t.DialContext = (&net.Dialer{Timeout: dialTimeout, KeepAlive: 30 * time.Second}).DialContext
	return t
}

// newProxyTransport builds the squid-first byte transport: plain HTTP through
// the :3128 port, HTTPS through the ssl-bump port with RootCAs pinned to the
// proxy CA (squid impersonates the origin there, so the system roots alone
// cannot verify it). Returns nil when no proxy is configured.
func newProxyTransport(proxyHTTP, proxyHTTPS, caPath string) (*http.Transport, error) {
	proxyHTTP, proxyHTTPS = strings.TrimSpace(proxyHTTP), strings.TrimSpace(proxyHTTPS)
	if proxyHTTP == "" && proxyHTTPS == "" {
		return nil, nil
	}
	var httpURL, httpsURL *url.URL
	var err error
	if proxyHTTP != "" {
		if httpURL, err = url.Parse(proxyHTTP); err != nil {
			return nil, fmt.Errorf("proxy-http %q: %w", proxyHTTP, err)
		}
	}
	if proxyHTTPS != "" {
		if httpsURL, err = url.Parse(proxyHTTPS); err != nil {
			return nil, fmt.Errorf("proxy-https %q: %w", proxyHTTPS, err)
		}
	}
	t := http.DefaultTransport.(*http.Transport).Clone()
	t.ResponseHeaderTimeout = responseHeaderTimeout
	t.DialContext = (&net.Dialer{Timeout: dialTimeout, KeepAlive: 30 * time.Second}).DialContext
	t.Proxy = func(r *http.Request) (*url.URL, error) {
		if r.URL.Scheme == "https" {
			return httpsURL, nil
		}
		return httpURL, nil
	}
	if caPath != "" {
		pem, err := os.ReadFile(caPath)
		if err != nil {
			return nil, fmt.Errorf("proxy CA %s: %w", caPath, err)
		}
		pool, err := x509.SystemCertPool()
		if err != nil || pool == nil {
			pool = x509.NewCertPool()
		}
		if !pool.AppendCertsFromPEM(pem) {
			return nil, fmt.Errorf("proxy CA %s: no certificate found", caPath)
		}
		t.TLSClientConfig = &tls.Config{RootCAs: pool, MinVersion: tls.VersionTLS12}
	}
	return t, nil
}

// --- REGION: Scanning
// Run sweeps staging, renews the lease, seeds and refreshes on the scan cadence
// until ctx is canceled.
// The lease is released on EVERY exit path, not just the ticker's: a scan that
// is still running when the process is asked to stop would otherwise leave a
// stale lease behind, forcing every other agent read-only for a full expiry
// window. Whoever starts Run must also wait for it before exiting.
func (a *Agent) Run(ctx context.Context) {
	defer a.lease.Release()
	if a.shared != nil {
		defer a.flights.Stop()
	}
	a.ScanOnce(ctx)
	ticker := time.NewTicker(a.opts.ScanInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			a.ScanOnce(ctx)
		}
	}
}

// ScanOnce is one full pass: lease, staging hygiene, auto-seed, then a refresh
// for every entry inside the prefetch window.
func (a *Agent) ScanOnce(ctx context.Context) {
	now := a.now()
	readOnly, holder, _ := a.lease.Renew(now)
	if a.shared == nil && !readOnly && a.store.Available() {
		if swept, err := a.store.SweepStaging(now, nil); err == nil && swept > 0 {
			a.mu.Lock()
			a.stagingSwept += swept
			a.mu.Unlock()
			a.logf("swept %d abandoned staging entries", swept)
		}
	}
	if readOnly {
		a.logf("lease held by %s: read-only mode, deferring downloads", holder)
	}

	seed := a.seedPass(ctx, now)

	due := 0
	if !readOnly && a.store.Available() {
		a.mu.Lock()
		known := append([]string(nil), a.knownHostPlatforms...)
		a.mu.Unlock()
		if adopting := a.manualPass(known); adopting > 0 {
			a.logf("scan started %d adoption(s) from a manual drop folder", adopting)
		}
		entries, err := a.listEntries()
		if err != nil {
			a.logf("pool walk failed: %v", err)
		}
		for _, e := range entries {
			if ctx.Err() != nil {
				break
			}
			if !a.DueForRefresh(e.Sidecar, now) {
				continue
			}
			if _, started := a.startRefresh(e.ID, false); started {
				due++
			}
		}
	}

	a.mu.Lock()
	a.lastScan = now
	a.nextScan = now.Add(a.opts.ScanInterval)
	a.scans++
	a.lastSeed = seed
	a.mu.Unlock()
	if due > 0 {
		a.logf("scan started %d refresh(es)", due)
	}
}

// DueForRefresh is the scanner window: an entry is acted on once it is within
// prefetchLead of expiring, so a host asking at the expiry moment still finds a
// verified artifact rather than a refresh that has not started.
func (a *Agent) DueForRefresh(sc *Sidecar, now time.Time) bool {
	if sc == nil || sc.LastVerifiedAt == "" {
		return true
	}
	verified, err := time.Parse(time.RFC3339, sc.LastVerifiedAt)
	if err != nil {
		return true
	}
	return !now.Before(verified.Add(a.opts.Freshness - a.opts.PrefetchLead))
}

// IsFresh reports whether an entry is still inside its freshness window.
func (a *Agent) IsFresh(sc *Sidecar, now time.Time) bool {
	if sc == nil || sc.LastVerifiedAt == "" {
		return false
	}
	verified, err := time.Parse(time.RFC3339, sc.LastVerifiedAt)
	if err != nil {
		return false
	}
	return now.Before(verified.Add(a.opts.Freshness))
}

// familyUnavailable reports why this agent cannot resolve an identity's family
// right now, or "" when it can. Only the Windows family can answer nonempty:
// it needs an interpreter and a vendored script the agent VM may never have
// installed, and it needs Fido to still work against Microsoft's pages.
//
// The lookup half never starts a child, so the catalog can ask on every render;
// the remembered-failure half is what turns a Fido run that exits badly, prints
// nothing, prints something that is not a URL, or hangs into the same answer as
// a missing interpreter -- one state, so hosts have one behavior.
func (a *Agent) familyUnavailable(id ImageID) string {
	if FamilyOf(id.ImageKey) != FamilyWindows11 {
		return ""
	}
	if err := a.resolver.Fido.Check(); err != nil {
		return err.Error()
	}
	if id.Arch == "" {
		// The family is still usable when only one architecture is down.
		if a.resolver.Fido.Gate.failure(ArchARM64) == nil {
			return ""
		}
		id.Arch = ArchAMD64
	}
	if failure := a.resolver.Fido.Gate.failure(id.Arch); failure != nil {
		return failure.Error
	}
	return ""
}

// BestEffortStatus reports, per best-effort family, whether this agent can
// resolve it at all. It is the header's answer to "is this feature installed
// here", which is a different question from any single row's state.
func (a *Agent) BestEffortStatus() []FamilyStatus {
	out := make([]FamilyStatus, 0, len(BestEffortKeys))
	for _, key := range BestEffortKeys {
		fs := FamilyStatus{ImageKey: key, Available: true}
		if reason := a.familyUnavailable(ImageID{ImageKey: key}); reason != "" {
			fs.Available, fs.Reason = false, reason
		}
		out = append(out, fs)
	}
	return out
}

func (a *Agent) setKnownHostPlatforms(hostPlatforms []string) {
	if len(hostPlatforms) == 0 {
		return
	}
	a.mu.Lock()
	a.knownHostPlatforms = append([]string(nil), hostPlatforms...)
	a.mu.Unlock()
}

// --- REGION: Refresh pipeline
// startRefresh joins or starts the single-flight refresh for one identity.
//
// No flight starts while the identity is being deleted (nil, false). The check
// and the start happen under a.mu, where Delete raises its flag, so a poll can
// neither restart a download the delete just canceled nor start one the
// cancel misses.
func (a *Agent) startRefresh(id ImageID, seed bool) (*Flight, bool) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.deleting[id.Key()] {
		return nil, false
	}
	return a.flights.Start(a.flightKey(id), seed, func(ctx context.Context, p *Progress) error {
		if a.shared == nil {
			var cancel context.CancelFunc
			ctx, cancel = context.WithTimeout(ctx, downloadDeadline)
			defer cancel()
		}
		err := a.refreshNow(ctx, id, p)
		if errors.Is(err, errSharedPending) || errors.Is(err, errSharedChanged) {
			return err
		}
		a.mu.Lock()
		if err != nil {
			a.lastErr[id.Key()] = diagnosticText(err.Error())
			a.lastFailureClass[id.Key()] = failureClass(err)
			if a.lastErrPresentation == nil {
				a.lastErrPresentation = map[string]errorPresentation{}
			}
			var presented *presentationError
			if errors.As(err, &presented) {
				a.lastErrPresentation[id.Key()] = presented.presentation
			} else {
				delete(a.lastErrPresentation, id.Key())
			}
			a.lastErrAt[id.Key()] = a.opts.Now()
		} else {
			delete(a.lastErr, id.Key())
			delete(a.lastErrPresentation, id.Key())
			delete(a.lastErrAt, id.Key())
			delete(a.lastFailureClass, id.Key())
		}
		a.mu.Unlock()
		outcome := "ok"
		detail := ""
		if err != nil {
			outcome, detail = "failed", err.Error()
			a.logf("refresh %s failed: %v", id, err)
		}
		a.audit("refresh", id, outcome, detail)
		return err
	})
}

// refreshNow re-resolves, probes the origin DIRECTLY, and downloads only when
// the comparison shows the origin changed.
func (a *Agent) refreshNow(ctx context.Context, id ImageID, p *Progress) error {
	if !a.store.Available() {
		return errors.New(a.StorageFailureReason())
	}
	if !Supported(id) {
		return fmt.Errorf("%s: %s", ReasonUnsupported, id.ImageKey)
	}

	// Ahead of the resolver: a file in the drop folder is an operator saying
	// "the automated path cannot get this, here are the bytes", so resolving
	// first would spend a Microsoft session to arrive at the refusal that sent
	// them there.
	if adopted, err := a.adoptManual(ctx, id, p); err != nil {
		return err
	} else if adopted {
		return nil
	}

	if a.shared != nil {
		return a.refreshShared(ctx, id, p)
	}

	res, size, lastMod, err := a.resolveOrigin(ctx, id, p)
	if err != nil {
		return err
	}
	cur, hasPointer, err := a.store.ReadPointer(id)
	if err != nil {
		return err
	}
	if hasPointer {
		if sc, err := a.store.ReadSidecar(id, cur.GenerationFile); err == nil && sameOrigin(sc, res, size, lastMod) {
			sc.LastVerifiedAt = a.now().UTC().Format(time.RFC3339)
			sc.SchemaVersion = SchemaVersion
			return a.store.WriteSidecar(id, cur.GenerationFile, *sc)
		}
	}
	staged, err := a.store.NewStagingPath(id, res.UpstreamFilename)
	if err != nil {
		return err
	}
	defer os.Remove(staged)
	sc, err := a.downloadCandidate(ctx, id, p, res, size, lastMod, staged)
	if err != nil {
		return err
	}
	p.SetPhase(PhasePromoting)
	generation := GenerationName(res.UpstreamFilename, sc.SHA256)
	if err := a.store.PromoteStaging(id, staged, generation); err != nil {
		return err
	}
	if err := a.store.Commit(id, generation, sc); err != nil {
		return err
	}
	if _, err := a.store.Retain(id); err != nil {
		a.logf("retention for %s: %v", id, err)
	}
	return nil
}

func (a *Agent) resolveOrigin(ctx context.Context, id ImageID, p *Progress) (Resolved, int64, string, error) {
	p.SetPhase(PhaseResolving)
	// Scans and refreshes can reach the resolver without an Ensure request.
	// Apply the same cooldown here, after checking for operator-supplied media.
	if id.ImageKey == KeyWindows11 {
		if failure := a.resolver.Fido.Gate.failure(id.Arch); failure != nil {
			return Resolved{}, 0, "", errors.New(failure.Error)
		}
	}
	res, err := a.resolver.Resolve(ctx, id)
	if err != nil {
		return Resolved{}, 0, "", err
	}

	p.SetPhase(PhaseProbing)
	size, lastMod, err := a.probe(ctx, res.SourceURL)
	if err != nil {
		// Stamp nothing: laundering an unreachable origin into lastVerifiedAt
		// would certify staleness as freshness.
		return Resolved{}, 0, "", &presentationError{cause: fmt.Errorf("origin probe %s: %w", res.SourceURL, err), presentation: errorPresentation{code: "download.refresh_origin_probe", arguments: map[string]any{"url": res.SourceURL, "detail": err.Error()}}}
	}
	return res, size, lastMod, nil
}

func (a *Agent) downloadCandidate(ctx context.Context, id ImageID, p *Progress, res Resolved, size int64, lastMod, staged string) (Sidecar, error) {
	p.SetPhase(PhaseDownloading)
	p.SetTotal(size)
	sha, written, viaProxy, err := a.downloadTo(ctx, res.SourceURL, staged, size, p)
	if err != nil {
		return Sidecar{}, err
	}
	var verdict string
	for {
		// A frozen proxy hit can complete successfully with yesterday's bytes.
		// Compare it with directly fetched origin metadata before promoting it.
		mismatch := size > 0 && written != size
		if mismatch {
			err = &presentationError{cause: fmt.Errorf("origin %s: HEAD reported %d byte(s), the download produced %d", res.SourceURL, size, written), presentation: errorPresentation{code: "download.refresh_size_mismatch", arguments: map[string]any{"url": res.SourceURL, "expected": size, "actual": written}}}
		} else {
			p.SetPhase(PhaseVerifying)
			verdict, err = a.verifyChecksum(ctx, res, sha)
			mismatch = errors.Is(err, errChecksumMismatch)
		}
		if err == nil {
			break
		}
		if !viaProxy || !mismatch || ctx.Err() != nil {
			// Never replace the current verified generation with bytes that fail
			// the direct retry, or re-download for a checksum metadata outage.
			return Sidecar{}, err
		}
		a.logf("proxy content of %s failed origin verification (%v); restarting the fetch direct", res.SourceURL, err)
		p.Reset()
		p.SetPhase(PhaseDownloading)
		direct, directErr := a.openDirectStream(ctx, res.SourceURL)
		if directErr != nil {
			return Sidecar{}, &presentationError{cause: fmt.Errorf("proxy content failed verification (%v); direct retry: %w", err, directErr), presentation: errorPresentation{code: "download.refresh_proxy_retry", arguments: map[string]any{"proxy": err.Error(), "direct": directErr.Error()}}}
		}
		sha, written, err = copyStream(direct, staged, size, p)
		viaProxy = false
		if err != nil {
			return Sidecar{}, err
		}
	}
	byteCount := size
	if byteCount <= 0 {
		byteCount = written
	}

	nowStr := a.now().UTC().Format(time.RFC3339)
	return Sidecar{
		ImageKey: id.ImageKey, HostPlatform: id.HostPlatform, Arch: id.Arch, Variant: id.Variant,
		ResolvedVariant:  res.Variant,
		SourceURL:        res.SourceURL,
		UpstreamFilename: res.UpstreamFilename,
		ByteCount:        byteCount,
		LastModified:     lastMod,
		SHA256:           sha,
		ChecksumVerdict:  verdict,
		DownloadedAt:     nowStr,
		LastVerifiedAt:   nowStr,
		AgentVersion:     a.opts.AgentVersion,
	}, nil
}

// sameOrigin is the four-field comparison the host-side skip guard uses:
// URL-derived filename, URL, Content-Length and Last-Modified. Last-Modified is
// lenient when either side lacks it, exactly as the host guard is.
//
// A signed-URL family compares filename and Content-Length only. Its resolver
// mints a fresh URL -- and a fresh expiry, and whatever Last-Modified the
// edge node that answers happens to carry -- for the same artifact on every
// resolve, so including either field would report "changed" on every scan and
// re-download a multi-gigabyte ISO forever. ComparesSourceURL names the one
// family that behaves this way; everything else keeps the full comparison,
// because for them a changed URL is exactly how a new artifact announces itself.
func sameOrigin(sc *Sidecar, res Resolved, size int64, lastMod string) bool {
	if sc == nil {
		return false
	}
	if sc.UpstreamFilename != res.UpstreamFilename {
		return false
	}
	if size <= 0 || sc.ByteCount != size {
		return false
	}
	if !ComparesSourceURL(res.Family) {
		return true
	}
	if sc.SourceURL != res.SourceURL {
		return false
	}
	if sc.LastModified != "" && lastMod != "" && sc.LastModified != lastMod {
		return false
	}
	return true
}

// probe HEADs the resolved URL directly and returns the comparison fields.
func (a *Agent) probe(ctx context.Context, rawURL string) (int64, string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodHead, rawURL, nil)
	if err != nil {
		return 0, "", err
	}
	resp, err := a.direct.Do(req)
	if err != nil {
		return 0, "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return 0, "", fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	return resp.ContentLength, resp.Header.Get("Last-Modified"), nil
}

// downloadTo streams the artifact into staging, hashing as it goes. Bytes try
// the caching proxy first and fall back to a direct fetch on ANY proxy failure --
// including the offline-mode 504 a cache miss produces, and including one that
// only surfaces mid-body, long after the headers looked fine. squid can drop a
// long stream (a peer that stops relaying, an offline-mode switch mid-transfer),
// and a multi-hour ISO transfer is exactly where that happens; failing the whole
// refresh for it would leave the pool stale when a direct fetch would have
// worked. The retry restarts the artifact and the progress counter from zero,
// because a partially proxied file cannot be resumed against a different peer.
// The boolean identifies the final byte source, so origin verification can
// retry a complete but stale proxy hit without retrying already-direct bytes.
func (a *Agent) downloadTo(ctx context.Context, rawURL, dstPath string, size int64, p *Progress) (string, int64, bool, error) {
	resp, viaProxy, err := a.openStream(ctx, rawURL)
	if err != nil {
		return "", 0, false, err
	}
	if viaProxy {
		a.logf("fetching %s via the caching proxy", rawURL)
	}
	sha, n, err := copyStream(resp, dstPath, size, p)
	if err == nil || !viaProxy || ctx.Err() != nil {
		return sha, n, viaProxy, err
	}

	a.logf("proxy stream of %s broke after %d byte(s) (%v); restarting the fetch direct", rawURL, n, err)
	p.Reset()
	direct, derr := a.openDirectStream(ctx, rawURL)
	if derr != nil {
		return "", n, false, &presentationError{cause: fmt.Errorf("proxy stream failed (%v); direct retry: %w", err, derr), presentation: errorPresentation{code: "download.refresh_proxy_retry", arguments: map[string]any{"proxy": err.Error(), "direct": derr.Error()}}}
	}
	sha, n, err = copyStream(direct, dstPath, size, p)
	return sha, n, false, err
}

// copyStream writes one response body into dstPath, hashing and counting as it
// goes, and always closes the body. dstPath is truncated, so a retry starts a
// clean artifact rather than appending to a partial one. With a size from the
// origin's probe it reads at most one byte past it: that byte is enough for the
// caller's size check to call the reply a mismatch, and reading on would fill
// the pool with whatever an origin or proxy keeps sending.
func copyStream(resp *http.Response, dstPath string, size int64, p *Progress) (string, int64, error) {
	defer resp.Body.Close()
	f, err := os.Create(dstPath)
	if err != nil {
		return "", 0, err
	}
	body := io.Reader(resp.Body)
	if size > 0 {
		body = io.LimitReader(resp.Body, size+1)
	}
	hasher := sha256.New()
	n, copyErr := io.Copy(io.MultiWriter(f, hasher, p), body)
	closeErr := f.Close()
	if copyErr != nil {
		return "", n, copyErr
	}
	if closeErr != nil {
		return "", n, closeErr
	}
	return hex.EncodeToString(hasher.Sum(nil)), n, nil
}

func (a *Agent) openStream(ctx context.Context, rawURL string) (*http.Response, bool, error) {
	if a.proxyBytes != nil {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
		if err == nil {
			resp, err := a.proxyBytes.Do(req)
			if err == nil && resp.StatusCode >= 200 && resp.StatusCode < 300 {
				return resp, true, nil
			}
			if resp != nil {
				a.logf("proxy fetch of %s returned HTTP %d; falling back to direct", rawURL, resp.StatusCode)
				resp.Body.Close()
			} else if err != nil {
				a.logf("proxy fetch of %s failed (%v); falling back to direct", rawURL, err)
			}
		}
	}
	resp, err := a.openDirectStream(ctx, rawURL)
	return resp, false, err
}

func (a *Agent) openDirectStream(ctx context.Context, rawURL string) (*http.Response, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return nil, err
	}
	resp, err := a.directBytes.Do(req)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		status := resp.StatusCode
		resp.Body.Close()
		return nil, fmt.Errorf("GET %s: HTTP %d", rawURL, status)
	}
	return resp, nil
}

// verifyChecksum compares the downloaded hash against the publisher's, fetched
// DIRECTLY. A publisher that offers no checksum for this artifact is a soft pass
// ("unpublished"); a checksum that cannot be fetched at all is a hard failure,
// because unverifiable is not the same as unpublished.
func (a *Agent) verifyChecksum(ctx context.Context, res Resolved, sha string) (string, error) {
	if res.ChecksumURL == "" {
		return VerdictNone, nil
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, res.ChecksumURL, nil)
	if err != nil {
		return "", err
	}
	resp, err := a.direct.Do(req)
	if err != nil {
		return "", fmt.Errorf("checksum fetch %s: %w", res.ChecksumURL, err)
	}
	defer resp.Body.Close()
	switch {
	case resp.StatusCode == http.StatusForbidden, resp.StatusCode == http.StatusNotFound, resp.StatusCode == http.StatusGone:
		return VerdictUnpublished, nil
	case resp.StatusCode < 200 || resp.StatusCode >= 300:
		return "", fmt.Errorf("checksum fetch %s: HTTP %d", res.ChecksumURL, resp.StatusCode)
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if err != nil {
		return "", fmt.Errorf("checksum fetch %s: %w", res.ChecksumURL, err)
	}
	var want string
	if res.ChecksumFormat == ChecksumSidecar {
		want = ParseSHA256Sidecar(string(b))
	} else {
		want = ParseSHA256SUMS(string(b), res.ChecksumTarget)
	}
	if want == "" {
		return VerdictUnpublished, nil
	}
	if !strings.EqualFold(want, sha) {
		return "", fmt.Errorf("%w for %s: published %s, downloaded %s", errChecksumMismatch, res.UpstreamFilename, want, sha)
	}
	return VerdictVerified, nil
}

// --- REGION: Catalog
// Catalog is every entry on disk plus a row for each family the pool could hold
// -- the seeded ones and the best-effort ones alike -- so an operator always has
// a row to act on and never has to infer a family's absence from a table that
// simply does not mention it.
func (a *Agent) Catalog(now time.Time) ([]CatalogEntry, Totals) {
	if a.shared != nil {
		var rows []CatalogEntry
		totals := Totals{ByHostPlatform: make(map[string]int64)}
		counted := make(map[string]bool)
		targets := a.sharedTargets()
		views := a.shared.catalogViews(targets)
		for _, id := range targets {
			e, cutoff, pending, err := a.shared.entryFrom(id, true, views)
			ce := a.sharedCatalogEntry(e, now, err)
			ce.noteSharedProgress(cutoff, pending)
			rows = append(rows, ce)
			if ce.Generation != "" && !counted[ce.Generation] {
				counted[ce.Generation] = true
				totals.Images++
				totals.CurrentBytes += ce.CurrentBytes
				totals.PreviousBytes += ce.PreviousBytes
				totals.Bytes += ce.CurrentBytes + ce.PreviousBytes
				totals.ByHostPlatform[ce.HostPlatform] += ce.CurrentBytes + ce.PreviousBytes
			}
		}
		sortCatalog(rows)
		return rows, totals
	}
	entries, _ := a.store.List()
	seen := map[string]bool{}
	out := make([]CatalogEntry, 0, len(entries))
	totals := Totals{ByHostPlatform: map[string]int64{}}
	for _, e := range entries {
		ce := a.decorate(e, now)
		seen[e.ID.Key()] = true
		out = append(out, ce)
		totals.Images++
		totals.CurrentBytes += ce.CurrentBytes
		totals.PreviousBytes += ce.PreviousBytes
		totals.Bytes += ce.CurrentBytes + ce.PreviousBytes
		totals.ByHostPlatform[e.ID.HostPlatform] += ce.CurrentBytes + ce.PreviousBytes
	}
	a.mu.Lock()
	known := append([]string(nil), a.knownHostPlatforms...)
	a.mu.Unlock()
	for _, id := range CatalogTargets(known) {
		if seen[id.Key()] {
			continue
		}
		seen[id.Key()] = true
		e, err := a.store.Entry(id)
		if err != nil {
			e = Entry{ID: id}
		}
		out = append(out, a.decorate(e, now))
		if _, ok := totals.ByHostPlatform[id.HostPlatform]; !ok {
			totals.ByHostPlatform[id.HostPlatform] = 0
		}
	}
	sortCatalog(out)
	return out, totals
}

func sortCatalog(out []CatalogEntry) {
	sort.Slice(out, func(i, j int) bool {
		if out[i].HostPlatform != out[j].HostPlatform {
			return out[i].HostPlatform < out[j].HostPlatform
		}
		if out[i].ImageKey != out[j].ImageKey {
			return out[i].ImageKey < out[j].ImageKey
		}
		if out[i].Arch != out[j].Arch {
			return out[i].Arch < out[j].Arch
		}
		return out[i].Variant < out[j].Variant
	})
}

// Entry is one catalog row; found is false when nothing is on disk for it.
func (a *Agent) Entry(now time.Time, id ImageID) (CatalogEntry, bool) {
	if a.shared != nil {
		e, cutoff, pending, err := a.shared.entry(id, true)
		ce := a.sharedCatalogEntry(e, now, err)
		ce.noteSharedProgress(cutoff, pending)
		return ce, e.Pointer != nil
	}
	e, err := a.store.Entry(id)
	if err != nil {
		e = Entry{ID: id}
	}
	ce := a.decorate(e, now)
	return ce, e.Pointer != nil
}

func (a *Agent) sharedCatalogEntry(e Entry, now time.Time, err error) CatalogEntry {
	ce := a.decorate(e, now)
	if e.Verifying && !ce.RefreshInFlight {
		ce.RefreshInFlight = true
		ce.Phase = PhaseVerifying
		ce.PhaseElapsedMs = e.progress.PhaseElapsedMs
		ce.BytesDone, ce.BytesTotal = e.progress.Done, e.progress.Total
		if e.Pointer == nil {
			ce.State = StateDownloading
		}
	}
	if err != nil && ce.State != StateUnavailable {
		ce.LastError = diagnosticText(err.Error())
		ce.State = StateFailed
	}
	return ce
}

func (ce *CatalogEntry) noteSharedProgress(cutoff time.Time, pending bool) {
	if !pending {
		return
	}
	if !cutoff.IsZero() {
		ce.BackupEligibleAt = cutoff.UTC().Format(time.RFC3339Nano)
	}
	ce.RefreshInFlight = true
	if ce.Generation == "" {
		ce.State = StateDownloading
	}
}

// decorate folds the live view (flight progress, last error, deleting) onto an
// on-disk entry and computes its state badge.
func (a *Agent) decorate(e Entry, now time.Time) CatalogEntry {
	ce := CatalogEntry{
		hashMeasurement: e.hashMeasurement,
		HostPlatform:    e.ID.HostPlatform, ImageKey: e.ID.ImageKey, Arch: e.ID.Arch, Variant: e.ID.Variant,
		Supported:       Supported(e.ID),
		BestEffort:      IsBestEffort(e.ID.ImageKey),
		CurrentBytes:    e.CurrentBytes,
		PreviousBytes:   e.PreviousBytes,
		GenerationCount: len(e.Generations),
	}
	if ce.BestEffort {
		ce.UnavailableReason = a.familyUnavailable(e.ID)
	}
	if e.Pointer != nil {
		ce.Generation = e.Pointer.GenerationFile
		ce.UpstreamFilename = e.Pointer.UpstreamFilename
		ce.SHA256 = e.Pointer.SHA256
		ce.FileURL = FileURL(e.ID, e.Pointer.GenerationFile)
	}
	if e.Sidecar != nil {
		ce.SourceURL = e.Sidecar.SourceURL
		if e.ID.ImageKey == KeyWindows11 {
			ce.SourceURL = diagnosticText(ce.SourceURL)
		}
		ce.ByteCount = e.Sidecar.ByteCount
		ce.LastModified = e.Sidecar.LastModified
		ce.ResolvedVariant = e.Sidecar.ResolvedVariant
		ce.ChecksumVerdict = e.Sidecar.ChecksumVerdict
		ce.DownloadedAt = e.Sidecar.DownloadedAt
		ce.LastVerifiedAt = e.Sidecar.LastVerifiedAt
		if verified, err := time.Parse(time.RFC3339, e.Sidecar.LastVerifiedAt); err == nil {
			exp := verified.Add(a.opts.Freshness)
			ce.ExpiresAt = exp.UTC().Format(time.RFC3339)
			ce.SecondsToExpiry = int64(exp.Sub(now).Seconds())
		}
	}

	a.mu.Lock()
	lastErr := a.lastErr[e.ID.Key()]
	presentation := a.lastErrPresentation[e.ID.Key()]
	deleting := a.deleting[e.ID.Key()]
	adoption := a.adoptions[a.flightKey(e.ID)]
	a.mu.Unlock()
	if ce.Generation != "" && ce.Generation == adoption.generation && ce.SHA256 == adoption.sha {
		ce.AdoptionHashDurationMs = adoption.HashDurationMs
		if a.shared == nil {
			ce.hashMeasurement = adoption.hashMeasurement
		}
	}
	ce.LastError = diagnosticText(lastErr)
	ce.LastErrorCode = presentation.code
	if presentation.arguments != nil {
		ce.LastErrorArguments = make(map[string]any, len(presentation.arguments))
		for key, value := range presentation.arguments {
			if text, ok := value.(string); ok {
				value = diagnosticText(text)
			}
			ce.LastErrorArguments[key] = value
		}
	}

	if f, live := a.flights.Lookup(a.flightKey(e.ID)); live {
		snap := f.Progress.Snapshot()
		ce.RefreshInFlight = true
		ce.Phase = snap.Phase
		ce.PhaseElapsedMs = snap.PhaseElapsedMs
		ce.BytesDone = snap.Done
		ce.BytesTotal = snap.Total
	}

	// The hand-download path rides on the row that needs it, and only while it
	// needs it. Needing it means the resolver cannot run here AND the row has
	// nothing to show for it: no work under way, and either no artifact at all
	// or a refresh that just failed. A row quietly serving what it already
	// holds is not a row to send anyone to a browser over.
	if ce.UnavailableReason != "" && !ce.RefreshInFlight && (e.Pointer == nil || lastErr != "") {
		ce.ManualFallback = a.manualFallback(e.ID)
		if e.ID.ImageKey == KeyWindows11 {
			if failure := a.resolver.Fido.Gate.failure(e.ID.Arch); failure != nil && failure.SentinelRefused {
				ce.WindowsRefusedUntilUTC = failure.ExpiresUTC
			}
		}
	}

	switch {
	case deleting:
		ce.State = StateDeleting
	case e.Pointer == nil && ce.RefreshInFlight:
		ce.State = StateDownloading
	case e.Pointer == nil && ce.UnavailableReason != "":
		// Ahead of "failed" on purpose: a Force refresh of a family whose
		// resolver cannot run leaves a recorded error, and reporting that as a
		// failed image would send the operator looking for a broken download
		// instead of missing tooling. The error itself still renders beside the
		// badge.
		ce.State = StateUnavailable
	case e.Pointer == nil && lastErr != "":
		ce.State = StateFailed
	case e.Pointer == nil:
		ce.State = StateAbsent
	case a.IsFresh(e.Sidecar, now):
		ce.State = StateFresh
	default:
		ce.State = StateStale
	}
	return ce
}

// FileURL is the byte-serving route for one generation.
func FileURL(id ImageID, generation string) string {
	return "/api/v1/images/" + url.PathEscape(id.HostPlatform) + "/" + url.PathEscape(id.ImageKey) +
		"/file/" + url.PathEscape(generation)
}

// Status snapshots the agent for the status route and the UI header.
func (a *Agent) Status(now time.Time) Status {
	_, totals := a.Catalog(now)
	return a.StatusWithTotals(now, totals)
}

// StatusWithTotals reuses the current catalog snapshot rather than walking storage again.
func (a *Agent) StatusWithTotals(now time.Time, totals Totals) Status {
	a.mu.Lock()
	st := Status{
		PoolDir:             a.opts.PoolDir,
		ImagesDir:           a.store.ImagesDir(),
		ImagesMode:          a.opts.ImagesMode,
		ScanIntervalSeconds: int(a.opts.ScanInterval.Seconds()),
		FreshnessSeconds:    int(a.opts.Freshness.Seconds()),
		PrefetchLeadSeconds: int(a.opts.PrefetchLead.Seconds()),
		Scans:               a.scans,
		StagingSwept:        a.stagingSwept,
		AutoSeed:            a.opts.AutoSeed,
		LastSeed:            a.lastSeed,
		Totals:              totals,
	}
	if !a.lastScan.IsZero() {
		st.LastScanUTC = a.lastScan.UTC().Format(time.RFC3339)
	}
	if !a.nextScan.IsZero() {
		st.NextScanUTC = a.nextScan.UTC().Format(time.RFC3339)
	}
	a.mu.Unlock()
	st.PoolAvailable = a.store.Available()
	st.ImagesAvailable = st.PoolAvailable
	st.ReadOnly = a.lease.ReadOnly()
	st.LeaseHolder = a.lease.Holder()
	st.LeaseError = a.lease.LastError()
	st.InFlight = a.flights.Len()
	st.ProxyConfigured = a.proxyBytes != nil
	st.BestEffort = a.BestEffortStatus()
	return st
}

// --- REGION: Request-facing operations
// Ensure is the host-facing join/trigger protocol.
func (a *Agent) Ensure(now time.Time, id ImageID, fp Fingerprint) EnsureResult {
	if !a.store.Available() {
		return EnsureResult{HTTPStatus: http.StatusServiceUnavailable, State: StateUnavailable, Reason: a.StorageFailureReason()}
	}
	if !Supported(id) {
		return EnsureResult{HTTPStatus: http.StatusNotFound, State: StateUnsupported, Reason: ReasonUnsupported}
	}
	if a.isDeleting(id) {
		return EnsureResult{HTTPStatus: http.StatusServiceUnavailable, State: StateUnavailable, Reason: ReasonDeleting}
	}
	ce, hasPointer := a.Entry(now, id)
	res := EnsureResult{Image: ce, BackupEligibleAt: ce.BackupEligibleAt}

	// Keep the fallback status and include the matching row so the host can
	// report a refusal and drop folder without a second catalog request.
	// Existing verified bytes still take precedence over a resolver failure.
	unavailable := a.familyUnavailable(id)
	if unavailable != "" && !hasPointer && !ce.RefreshInFlight {
		if _, _, manual := a.store.ManualCandidate(id, now); !manual || a.shared == nil {
			return EnsureResult{HTTPStatus: http.StatusNotFound, State: StateUnsupported, Reason: ReasonUnsupported, Image: ce}
		}
	}

	if hasPointer && fingerprintMatches(fp, ce) {
		// The host already holds these bytes. Answer immediately even if the
		// entry is stale: it must never wait on -- or re-download after -- a
		// refresh of bytes it already has.
		res.HTTPStatus = http.StatusOK
		res.State = StateReady
		res.LocalCurrent = true
		res.RefreshInFlight = ce.RefreshInFlight
		return res
	}

	fresh := a.IsFresh(sidecarOf(ce), now)
	if hasPointer && fresh {
		res.HTTPStatus = http.StatusOK
		res.State = StateReady
		res.RefreshInFlight = ce.RefreshInFlight
		return res
	}

	if hasPointer {
		// Stale: start or join a refresh, but keep serving the previous verified
		// artifact meanwhile.
		res.HTTPStatus = http.StatusOK
		res.State = StateReady
		res.Stale = true
		switch {
		case a.lease.ReadOnly():
			// A follower defers refreshes to the lease holder. Reporting a
			// refresh in flight here would have hosts poll for work this agent
			// is never going to do.
			res.Reason = ReasonLeaseReadOnly
		case unavailable != "":
			// Same reasoning, different cause: the resolver cannot run here, so
			// there is no refresh to start and nothing to poll for. The previous
			// verified artifact stays servable.
		default:
			if f, _ := a.startRefresh(id, false); f != nil {
				res.RefreshInFlight = true
			}
		}
		res.Image, _ = a.Entry(now, id)
		return res
	}

	if a.lease.ReadOnly() {
		return EnsureResult{HTTPStatus: http.StatusServiceUnavailable, State: StateUnavailable, Reason: ReasonLeaseReadOnly, Image: ce}
	}
	if a.shared != nil && ce.Phase == PhaseVerifying {
		res.HTTPStatus = http.StatusAccepted
		res.State = StateDownloading
		res.RefreshInFlight = true
		res.BytesDone, res.BytesTotal = ce.BytesDone, ce.BytesTotal
		return res
	}

	// A first-ever download with no live flight is either "not started yet" or
	// "just failed". The flight map cannot tell them apart -- a finished flight
	// is removed from it -- so the recorded failure is what distinguishes them.
	// Without this, every poll of every host starts a brand new download against
	// a dead origin and the client only ever sees 202 until its budget runs out.
	if f, live := a.flights.Lookup(a.flightKey(id)); live {
		snap := f.Progress.Snapshot()
		res.HTTPStatus = http.StatusAccepted
		res.State = StateDownloading
		res.RefreshInFlight = true
		res.BytesDone = snap.Done
		res.BytesTotal = snap.Total
		return res
	}
	// A settled manual drop is a different source. The resolver refusal above
	// must not delay adoption, but an error checking the drop still backs off.
	if msg, failedAt, class := a.lastFailure(id.Key()); msg != "" && msg != unavailable && now.Sub(failedAt) < firstDownloadBackoff && !ce.RefreshInFlight {
		res.HTTPStatus = http.StatusOK
		res.State = StateFailed
		res.Error = msg
		res.FailureClass = class
		return res
	}

	f, _ := a.startRefresh(id, false)
	if f == nil {
		return EnsureResult{HTTPStatus: http.StatusServiceUnavailable, State: StateUnavailable, Reason: ReasonDeleting, Image: ce}
	}
	snap := f.Progress.Snapshot()
	select {
	case <-f.Done():
		if err := f.Err(); err != nil {
			ce, ok := a.Entry(now, id)
			if ok {
				return EnsureResult{HTTPStatus: http.StatusOK, State: StateReady, Stale: true, Image: ce}
			}
			if errors.Is(err, errSharedPending) || errors.Is(err, errSharedChanged) {
				return EnsureResult{HTTPStatus: http.StatusAccepted, State: StateDownloading, RefreshInFlight: true, BackupEligibleAt: ce.BackupEligibleAt, Image: ce}
			}
			// A fast refusal can complete before the first ensure returns.
			// Give the host the same fallback as a later poll.
			if ce.State == StateUnavailable {
				return EnsureResult{HTTPStatus: http.StatusNotFound, State: StateUnsupported, Reason: ReasonUnsupported, Image: ce}
			}
			return EnsureResult{HTTPStatus: http.StatusOK, State: StateFailed, Error: diagnosticText(err.Error()), FailureClass: failureClass(err), Image: ce}
		}
		ce, ready := a.Entry(now, id)
		if a.shared != nil && !ready {
			return EnsureResult{HTTPStatus: http.StatusAccepted, State: StateDownloading, RefreshInFlight: true, Image: ce}
		}
		return EnsureResult{HTTPStatus: http.StatusOK, State: StateReady, Image: ce}
	default:
	}
	res.HTTPStatus = http.StatusAccepted
	res.State = StateDownloading
	res.RefreshInFlight = true
	res.BytesDone = snap.Done
	res.BytesTotal = snap.Total
	return res
}

// isDeleting reports whether a delete of the identity is still running.
func (a *Agent) isDeleting(id ImageID) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.deleting[id.Key()]
}

func failureClass(err error) string {
	var presented *presentationError
	if errors.Is(err, errChecksumMismatch) || errors.Is(err, errSharedIntegrity) || errors.Is(err, errInvalidSharedResult) ||
		(errors.As(err, &presented) && presented.presentation.code == "download.refresh_size_mismatch") {
		return "source_integrity"
	}
	return ""
}

// lastFailure reports the most recent recorded refresh failure for a key.
func (a *Agent) lastFailure(key string) (string, time.Time, string) {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.lastErr[key], a.lastErrAt[key], a.lastFailureClass[key]
}

// sidecarOf rebuilds the freshness-relevant sidecar fields from a catalog row so
// Ensure and the UI agree on what "fresh" means.
func sidecarOf(ce CatalogEntry) *Sidecar {
	if ce.LastVerifiedAt == "" {
		return nil
	}
	return &Sidecar{LastVerifiedAt: ce.LastVerifiedAt}
}

// fingerprintMatches compares what the host holds with the current pointer. A
// matching SHA-256 is conclusive; filename + byte count is the fallback for a
// host whose sentinel predates content addressing.
func fingerprintMatches(fp Fingerprint, ce CatalogEntry) bool {
	if fp.SHA256 != "" && ce.SHA256 != "" {
		return strings.EqualFold(fp.SHA256, ce.SHA256)
	}
	if fp.Filename == "" || fp.ByteCount <= 0 {
		return false
	}
	return fp.Filename == ce.UpstreamFilename && fp.ByteCount == ce.ByteCount
}

// ForceRefresh re-verifies one identity now, downloading only if the origin
// changed. Also the manual first-download path for an absent row.
func (a *Agent) ForceRefresh(id ImageID) (bool, error) {
	if !a.store.Available() {
		return false, errors.New(a.StorageFailureReason())
	}
	if !Supported(id) {
		return false, errors.New(ReasonUnsupported)
	}
	if a.lease.ReadOnly() {
		return false, errors.New(ReasonLeaseReadOnly)
	}
	f, started := a.startRefresh(id, false)
	if f == nil {
		return false, errors.New(ReasonDeleting)
	}
	return started, nil
}

// RefreshAll re-verifies every entry in the pool and reports how many flights it
// started (entries already in flight are joined, not restarted).
func (a *Agent) RefreshAll() (int, error) {
	if !a.store.Available() {
		return 0, errors.New(a.StorageFailureReason())
	}
	if a.lease.ReadOnly() {
		return 0, errors.New(ReasonLeaseReadOnly)
	}
	entries, err := a.listEntries()
	if err != nil {
		return 0, err
	}
	started := 0
	for _, e := range entries {
		if _, ok := a.startRefresh(e.ID, false); ok {
			started++
		}
	}
	return started, nil
}

// Delete cancels any in-flight download for the identity, clears its staging,
// removes the pointer FIRST and then every generation it owns. The next host
// request or seed pass re-downloads from origin.
//
// Like the refreshes, it is the lease holder's to do: a follower removing
// generations while the holder promotes the same identity can leave a pointer
// naming a file that is gone.
func (a *Agent) Delete(id ImageID) error {
	if a.shared != nil {
		return errors.New(ReasonSharedRetention)
	}
	if !a.store.Available() {
		return errors.New(a.StorageFailureReason())
	}
	if a.lease.ReadOnly() {
		return errors.New(ReasonLeaseReadOnly)
	}
	// The flag goes up under a.mu, where startRefresh checks it before starting
	// a flight, so every flight is either refused from here on or already
	// registered for the cancel below. Cancel waits for the flight, which takes
	// a.mu as it finishes, so it runs after the unlock.
	a.mu.Lock()
	a.deleting[id.Key()] = true
	a.mu.Unlock()
	defer func() {
		a.mu.Lock()
		delete(a.deleting, id.Key())
		delete(a.lastErr, id.Key())
		delete(a.lastErrPresentation, id.Key())
		delete(a.lastErrAt, id.Key())
		delete(a.lastFailureClass, id.Key())
		delete(a.adoptions, id.Key())
		a.mu.Unlock()
	}()

	a.flights.Cancel(id.Key())
	removed, err := a.store.Delete(id)
	outcome, detail := "ok", fmt.Sprintf("removed %d file(s)", len(removed))
	if err != nil {
		outcome, detail = "failed", err.Error()
	}
	a.audit("delete", id, outcome, detail)
	return err
}

// PrunePrevious reclaims the retained previous generation; current stays servable.
func (a *Agent) PrunePrevious(id ImageID) (int, error) {
	if a.shared != nil {
		return 0, errors.New(ReasonSharedRetention)
	}
	if !a.store.Available() {
		return 0, errors.New(a.StorageFailureReason())
	}
	if a.lease.ReadOnly() {
		return 0, errors.New(ReasonLeaseReadOnly)
	}
	n, err := a.store.PrunePrevious(id)
	outcome, detail := "ok", fmt.Sprintf("pruned %d generation(s)", n)
	if err != nil {
		outcome, detail = "failed", err.Error()
	}
	a.audit("prune", id, outcome, detail)
	return n, err
}

// OpenGeneration hands a generation's bytes to the byte-serving route.
func (a *Agent) OpenGeneration(id ImageID, generation string) (*os.File, os.FileInfo, error) {
	if a.shared != nil {
		return a.shared.open(id, generation)
	}
	return a.store.Open(id, generation)
}

// errorPresentation carries catalog identity alongside the unchanged audit and
// compatibility error. Its arguments are immutable after the failure is stored.
type errorPresentation struct {
	code      string
	arguments map[string]any
}
type presentationError struct {
	cause        error
	presentation errorPresentation
}

func (e *presentationError) Error() string { return e.cause.Error() }
func (e *presentationError) Unwrap() error { return e.cause }
