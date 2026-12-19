// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 42495a2f-ffee-4535-9a82-8bb160e66eb7

// Package httpsrv serves the browser UI and JSON API for the stash service. It
// runs as a second listener inside the same Go daemon as the SCP/SFTP sink
// (https://yuruna.link/429e934f-0002), sharing the ID allocator, storage pipeline, and local index. It
// presents a POOL-WIDE view (https://yuruna.link/429e934f-0012): this host's live local index merged with
// every other host's on-share sidecars. Writes (create) go through the shared
// ingest pipeline; delete carries the lab-token gate (gate.go) and reaches any
// host's stash, because the stash share is mounted with write access to all of
// them.
package httpsrv

import (
	"context"
	"errors"
	"net/http"
	"path/filepath"
	"strconv"
	"time"

	"stash-service/internal/config"
	"stash-service/internal/detect"
	"stash-service/internal/meta"
	"stash-service/internal/sshsrv"
	"stash-service/internal/store"
	"yuruna.com/framework/runner/extension/extension-sdk/hostcheck"
	"yuruna.com/framework/runner/extension/extension-sdk/labgate"
	"yuruna.com/framework/runner/extension/extension-sdk/webui"
	// Aliased: this package already calls the ARTIFACT index "pool", and the two
	// meanings must not read as one.
	poolapi "yuruna.com/framework/runner/extension/extension-sdk/pool"
)

// hostResolutionTTL bounds how long one pool snapshot backs the hostID->stash-UI
// lookups, so a page rendering many remote stashes makes one aggregator request
// rather than one per row.
const hostResolutionTTL = 30 * time.Second

// Server is the UI/API HTTP server.
type Server struct {
	pages       *webui.Pages
	ssh         *sshsrv.Server
	stashRoot   string // parent of the share folder = <mount>/stash
	localHostID string // base of the share folder = this host's hostID
	pool        *PoolIndex
	// poolClient reads the pool aggregator, which is how a stash on
	// another host becomes a link a browser can follow.
	poolClient   *poolapi.Client
	defaultLimit int
	version      string
	listener     *http.Server
	// gate authorizes DELETE (gate.go). Everything else is open on the LAN.
	gate *labgate.Gate
	// hostCheck refuses a request naming a host this service does not answer
	// to, before any route runs.
	hostCheck *hostcheck.Check
	// largeText admits one large text create at a time (handleCreate).
	largeText chan struct{}
	// multipart holds one slot per multipart create being received (handleCreate).
	multipart chan struct{}
}

// Options carries the VM-side configurable knobs.
// Zero values fall back to the spec defaults.
type Options struct {
	Language          string
	AllowPseudoLocale bool
	Addr              string
	AggregatorURL     string
	PoolWindowDays    int
	PoolRefresh       time.Duration
	DefaultLimit      int
	Version           string
	// AllowedHostnames are the names, besides its addresses, hostname and
	// localhost, that requests may carry in Host to reach this service.
	AllowedHostnames []string
}

// New builds the UI server. stashRoot and localHostID are derived from the
// daemon's share folder (<mount>/stash/<hostID>): the parent holds every
// host's stash, the base is this host's id. aggregatorURL is the optional
// pool-aggregator-service base for hostID->stash-URL resolution (https://yuruna.link/429e934f-0013); empty
// disables it (best-effort, never a hard dependency).
func New(sshServer *sshsrv.Server, opts Options) *Server {
	shareFolder := sshServer.Store.Folder
	stashRoot := filepath.Dir(shareFolder)
	localHostID := filepath.Base(shareFolder)
	defaultLimit := opts.DefaultLimit
	if defaultLimit <= 0 {
		defaultLimit = config.DefaultListLimit
	}
	s := &Server{
		ssh:         sshServer,
		stashRoot:   stashRoot,
		localHostID: localHostID,
		pool:        NewPoolIndex(stashRoot, localHostID, opts.PoolWindowDays, opts.PoolRefresh),
		// A short timeout: this read sits inside a page render, so an aggregator
		// that has stopped answering must cost a deep-link, not the whole view.
		poolClient: poolapi.New(poolapi.Options{
			BaseURL:  opts.AggregatorURL,
			Timeout:  4 * time.Second,
			CacheTTL: hostResolutionTTL,
		}),
		defaultLimit: defaultLimit,
		version:      opts.Version,
		largeText:    make(chan struct{}, 1),
		multipart:    make(chan struct{}, config.MaxConcurrentMultipartCreates),
	}
	// No BearerToken: this VM is never given the lab auth token, so the
	// aggregator is the only judge of a lab token or a control proof, and the
	// gate reports itself unconfigured when there is no aggregator to ask.
	s.pages = prepareLocalizedPages(opts.Language, opts.AllowPseudoLocale)
	s.hostCheck = hostcheck.New(hostcheck.Options{
		Language: opts.Language, AllowPseudoLocale: opts.AllowPseudoLocale,
		Names: opts.AllowedHostnames,
	})
	s.gate = labgate.New(labgate.Options{
		Language: opts.Language, AllowPseudoLocale: opts.AllowPseudoLocale,
		AggregatorURL: opts.AggregatorURL,
		ProofAudience: "svc-stash-service",
		CookieName:    sessionCookie,
		Audit:         s.auditUnlock,
	})
	s.listener = &http.Server{
		Addr:    opts.Addr,
		Handler: s.routes(),
		// Slowloris / header-dribble defense. ReadTimeout and WriteTimeout
		// are deliberately left unset so large artifact up/downloads (up to
		// the 100 MB per-file cap) are not severed mid-stream on a slow LAN;
		// the body size is bounded separately by MaxBytesReader + the per-
		// file cap (handlers.go / ingest.go).
		ReadHeaderTimeout: 15 * time.Second,
		IdleTimeout:       120 * time.Second,
		MaxHeaderBytes:    1 << 20,
	}
	return s
}

func (s *Server) meta() *meta.Store         { return s.ssh.Meta }
func (s *Server) store() *store.Store       { return s.ssh.Store }
func (s *Server) buffer() *store.Store      { return s.ssh.Buffer }
func (s *Server) detector() detect.Detector { return s.ssh.Detector }

// ListenAndServe runs the HTTP server until ctx is canceled, and kicks off the
// background share scans (https://yuruna.link/429e934f-0012, reconcile.go). Returns nil on graceful
// shutdown.
func (s *Server) ListenAndServe(ctx context.Context) error {
	go s.runShareScans(ctx)
	go func() {
		<-ctx.Done()
		shutCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = s.listener.Shutdown(shutCtx)
	}()
	if err := s.listener.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

// StashView is the JSON shape the UI consumes for a list row or the detail
// view. It is built from a local meta.Record or a remote sidecar; hostID
// and Local distinguish the two (https://yuruna.link/429e934f-0013).
type StashView struct {
	ID               string     `json:"id"`
	HostID           string     `json:"hostID"`
	Local            bool       `json:"local"`
	OriginalFilename string     `json:"originalFilename"`
	IsArchive        bool       `json:"isArchive"`
	Username         string     `json:"username"`
	PathMetadata     string     `json:"pathMetadata"`
	ClientAddress    string     `json:"clientAddress"`
	CreatedAt        time.Time  `json:"createdAt"`
	ReceivedAt       *time.Time `json:"receivedAt,omitempty"`
	Status           string     `json:"status"`
	SizeBytes        int64      `json:"sizeBytes"`
	LocallyBuffered  bool       `json:"locallyBuffered"`
	MimeType         string     `json:"mimeType"`
	ContentClass     string     `json:"contentClass"`
	IsText           bool       `json:"isText"`
	TypeLabel        string     `json:"typeLabel,omitempty"`
	TypeScore        float64    `json:"typeScore,omitempty"`
	Source           string     `json:"source"`
	Permalink        string     `json:"permalink"`
	// RemoteStashURL is the absolute deep-link to the OWNING host's stash UI
	// for a remote stash (https://yuruna.link/429e934f-0018), resolved best-effort via the pool-aggregator-service
	// (https://yuruna.link/429e934f-0013). Empty for local stashes or when resolution is unavailable. Set
	// only on the single-stash detail response, not in list rows (which would
	// fan out one aggregator call per row).
	RemoteStashURL string `json:"remoteStashUrl,omitempty"`
}

// viewFromRecord builds a StashView from a record owned by hostID.
func (s *Server) viewFromRecord(r *meta.Record, hostID string) StashView {
	y, mo, d := r.CreatedAt.UTC().Date()
	return StashView{
		ID:               r.ID,
		HostID:           hostID,
		Local:            hostID == s.localHostID,
		OriginalFilename: r.OriginalFilename,
		IsArchive:        r.IsArchive,
		Username:         r.Username,
		PathMetadata:     r.PathMetadata,
		ClientAddress:    r.ClientAddress,
		CreatedAt:        r.CreatedAt.UTC(),
		ReceivedAt:       r.ReceivedAt,
		Status:           r.Status,
		SizeBytes:        r.SizeBytes,
		LocallyBuffered:  r.LocallyBuffered,
		MimeType:         r.MimeType,
		ContentClass:     r.ContentClass,
		IsText:           r.IsText,
		TypeLabel:        r.TypeLabel,
		TypeScore:        r.TypeScore,
		Source:           r.Source,
		Permalink:        permalink(hostID, y, int(mo), d, r.ID),
	}
}

func permalink(hostID string, y, m, d int, id string) string {
	return "/s/" + hostID + "/" + pad4(y) + "/" + pad2(m) + "/" + pad2(d) + "/" + id
}

func pad2(n int) string {
	if n < 10 {
		return "0" + strconv.Itoa(n)
	}
	return strconv.Itoa(n)
}

func pad4(n int) string {
	s := strconv.Itoa(n)
	for len(s) < 4 {
		s = "0" + s
	}
	return s
}
