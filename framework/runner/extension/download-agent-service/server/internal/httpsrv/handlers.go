// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 4210f4c0-86cd-483b-8f33-97b19dba4bc4

package httpsrv

import (
	"encoding/json"
	"io"
	"log"
	"net/http"
	"path/filepath"
	"strings"
	"time"
	"yuruna.com/framework/runner/extension/extension-sdk/jsonbody"

	"download-agent-service/internal/config"
	"download-agent-service/internal/imagestore"
	"download-agent-service/internal/state"

	"yuruna.com/framework/runner/extension/extension-sdk/webui"
)

func (s *Server) routes() http.Handler {
	mux := http.NewServeMux()

	// /healthz stays OPEN and never gated: the launcher polls it to decide the
	// daemon is up, so gating it would make a credential a bring-up dependency.
	mux.HandleFunc("GET /healthz", s.handleHealth)
	// The session route must be open, or the login prompt could not render.
	mux.HandleFunc("GET /api/session", s.handleSession)
	mux.HandleFunc("POST /api/login", s.handleLogin)
	// Open for the same reason as /api/login: it is how a credential is
	// presented, this one carried in from the dashboard's own redirect.
	mux.HandleFunc("POST /api/unlock-proof", s.handleUnlockProof)

	// Reads: unconditionally open on the trusted LAN.
	mux.HandleFunc("GET /api/hostinfo", s.handleHostInfo)
	mux.HandleFunc("GET /api/v1/status", s.handleStatus)
	mux.HandleFunc("GET /api/v1/images", s.handleImages)
	mux.HandleFunc("GET /api/v1/images/{hostPlatform}/{imageKey}", s.handleImage)
	mux.HandleFunc("GET /api/v1/images/{hostPlatform}/{imageKey}/file/{generation}", s.handleFile)
	// ensure is a POST because it may start work, but it is the host's read
	// path: gating it would make every image fetch need a credential.
	mux.HandleFunc("POST /api/v1/images/{hostPlatform}/{imageKey}/ensure", s.handleEnsure)
	// Diagnostics is a read: environment facts and the last resolver run, the
	// evidence behind a "family unavailable" answer. What it must NOT do is
	// start a resolver child -- that is the gated test route below.
	mux.HandleFunc("GET /api/v1/diagnostics", s.handleDiagnostics)

	// Mutations: lab-token session or internal-auth-key bearer.
	mux.HandleFunc("POST /api/v1/images/{hostPlatform}/{imageKey}/refresh", s.gate.Require(s.handleRefresh))
	mux.HandleFunc("POST /api/v1/images/{hostPlatform}/{imageKey}/delete", s.gate.Require(s.handleDelete))
	mux.HandleFunc("POST /api/v1/images/{hostPlatform}/{imageKey}/prune", s.gate.Require(s.handlePrune))
	// The pool-wide re-verify takes the bearer ALONE: it is an automation route,
	// and one unlocked phone should not be able to start a download for every
	// entry in the pool at once.
	mux.HandleFunc("POST /api/v1/refresh", s.gate.RequireBearer(s.handleRefreshAll))
	// The resolver test starts a real Fido run against Microsoft's pages. It
	// downloads nothing, but each run spends a Microsoft session (their servers
	// rate-ban chatty addresses), so it is gated like the other actions rather
	// than left open for anything on the LAN to poll.
	mux.HandleFunc("POST /api/v1/diagnostics/fido-test", s.gate.Require(s.handleFidoTest))

	// MCP over the same surface. Not wrapped in gate.Require: the protocol
	// decides per TOOL, because its read-only tools carry exactly the
	// exposure of the open routes they wrap.
	mux.HandleFunc("POST /mcp", s.mcpServer().Handler())

	mux.HandleFunc("GET /assets/", s.handleAsset)
	// The page is served open; its DATA comes from the routes above and it
	// renders its own lab-token prompt from /api/session. Gating the HTML would
	// mean serving a 401 body a browser cannot act on.
	mux.HandleFunc("GET /{$}", s.servePage("index.html"))
	mux.HandleFunc("GET /diagnostics", s.servePage("diagnostics.html"))
	// Any page an operator opens can make the browser POST here, and ensure
	// is open, so a cross-site unsafe request is refused. Hosts and scripts
	// send neither Origin nor Sec-Fetch-Site and pass; this service's own pages
	// are same-origin. A page whose own name resolves here is same-origin too,
	// which is why the Host check runs first.
	return s.hostCheck.Handler(http.NewCrossOriginProtection().Handler(mux))
}

// --- REGION: JSON helpers
func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

// decodeOptional accepts an absent or empty body, which is how a client that
// holds nothing locally sends ensure.
func (s *Server) decodeOptional(w http.ResponseWriter, r *http.Request, dst any) bool {
	err := jsonbody.DecodeRequest(w, r, dst, config.MaxRequestBytes, true)
	if err == nil {
		return true
	}
	s.writeLocalizedError(w, r, http.StatusBadRequest, "download.api_invalid_json_body_detail", "", map[string]any{"detail": err.Error()})
	return false
}

// imageID builds the identity from the path and the query, refusing anything
// outside the known host platforms, arches and variants.
func (s *Server) imageID(w http.ResponseWriter, r *http.Request) (imagestore.ImageID, bool) {
	q := r.URL.Query()
	variant := q.Get("variant")
	if variant == "" {
		// Everything except the Ubuntu ISOs is stable-only, and a host that does
		// not care about the preference should not have to say so.
		variant = imagestore.VariantStable
	}
	id := imagestore.ImageID{
		HostPlatform: r.PathValue("hostPlatform"),
		ImageKey:     r.PathValue("imageKey"),
		Arch:         q.Get("arch"),
		Variant:      variant,
	}
	if id.Arch == "" {
		s.writeLocalizedError(w, r, http.StatusBadRequest, "download.api_arch_query_parameter_is_required_amd64_or_arm64", "", nil)
		return id, false
	}
	if err := id.Validate(); err != nil {
		s.writeLocalizedError(w, r, http.StatusBadRequest, "download.api_detail", "", map[string]any{"detail": err.Error()})
		return id, false
	}
	return id, true
}

// available answers 503 when no pool engine is wired up at all.
func (s *Server) available(w http.ResponseWriter, r *http.Request) bool {
	if s.images == nil {
		s.writeLocalizedError(w, r, http.StatusServiceUnavailable, "download.api_no_image_store_configured", imagestore.ReasonPoolUnavailable, nil)
		return false
	}
	return true
}

// record appends an audit entry for a mutation. Best effort by contract: the
// mutation has already happened when this runs.
func (s *Server) record(action string, id imagestore.ImageID, outcome, detail string) {
	if s.state == nil {
		return
	}
	now := time.Now()
	s.state.Record(now, state.AuditEntry{
		AtUTC:        now.UTC().Format(time.RFC3339),
		Action:       action,
		HostPlatform: id.HostPlatform, ImageKey: id.ImageKey, Arch: id.Arch, Variant: id.Variant,
		Outcome: outcome, Detail: detail,
	})
}

// --- REGION: Read routes
// handleHealth serves the persisted status when a state store is configured,
// else a plain "ok". Never gated.
func (s *Server) handleHealth(w http.ResponseWriter, _ *http.Request) {
	if s.state == nil {
		_, _ = io.WriteString(w, "ok\n")
		return
	}
	writeJSON(w, http.StatusOK, s.state.Health())
}

// The startup probe waits five seconds and the browser waits ten. A mounted
// SMB share can take longer to enumerate even when every file is readable.
const catalogWait = 3 * time.Second

type catalogRead struct {
	started  time.Time
	finished time.Time
	done     chan struct{}
	images   []imagestore.CatalogEntry
	status   *imagestore.Status
}

// A file system call cannot be canceled by the HTTP client. Let every poll
// join the same read until it completes, even if all its waiters have left.
func (s *Server) startCatalogRead() *catalogRead {
	s.catalogMu.Lock()
	defer s.catalogMu.Unlock()
	if s.reading != nil {
		return s.reading
	}
	// Give the next five-second poll a chance to pick up a slow result
	// without immediately waiting on a second full walk.
	if last := s.last; last != nil && last.finished.Sub(last.started) >= catalogWait && time.Since(last.finished) < 5*time.Second {
		return last
	}
	read := &catalogRead{started: time.Now(), done: make(chan struct{})}
	s.reading = read
	go func() {
		// The launcher needs the mount verdict even while the first catalog
		// is being assembled. Publish it without claiming zero images.
		status := s.images.StatusWithTotals(read.started, imagestore.Totals{})
		s.catalogMu.Lock()
		read.status = &status
		s.catalogMu.Unlock()
		read.images, status.Totals = s.images.Catalog(read.started)
		read.finished = time.Now()
		s.catalogMu.Lock()
		s.last, s.reading = read, nil
		close(read.done)
		s.catalogMu.Unlock()
	}()
	return read
}

func (s *Server) writeCatalog(w http.ResponseWriter, r *http.Request, out map[string]any, includeImages bool) {
	read := s.startCatalogRead()
	select {
	case <-r.Context().Done():
		return
	case <-read.done:
	case <-time.After(catalogWait):
		seconds := int(time.Since(read.started) / time.Second)
		s.catalogMu.Lock()
		last, status := s.last, read.status
		s.catalogMu.Unlock()
		if last == nil {
			if !includeImages && status != nil {
				out["catalogPendingSeconds"] = seconds
				out["agent"] = map[string]any{
					"imagesMode": status.ImagesMode, "imagesAvailable": status.ImagesAvailable,
					"imagesDir": status.ImagesDir, "poolDir": status.PoolDir, "poolAvailable": status.PoolAvailable,
				}
				writeJSON(w, http.StatusOK, out)
				return
			}
			w.Header().Set("Retry-After", "5")
			s.writeLocalizedError(w, r, http.StatusServiceUnavailable, "download.catalog_pending", "catalog-pending", map[string]any{"seconds": seconds})
			return
		}
		if last != read {
			out["catalogPendingSeconds"] = seconds
		}
		read = last
	}
	out["agent"] = read.status
	out["asOfUtc"] = read.started.UTC().Format(time.RFC3339)
	if includeImages {
		out["poolAvailable"] = read.status.PoolAvailable
		out["images"] = read.images
		out["totals"] = read.status.Totals
	}
	writeJSON(w, http.StatusOK, out)
}

func (s *Server) handleStatus(w http.ResponseWriter, r *http.Request) {
	out := map[string]any{
		"ok":            true,
		"version":       s.opts.Version,
		"area":          config.PresenceArea,
		"aggregatorUrl": s.opts.AggregatorURL,
		"hostID":        s.opts.HostID,
		"stateDir":      s.opts.StateDir,
		"startedAtUtc":  s.started.UTC().Format(time.RFC3339),
		"uptimeSeconds": int64(time.Since(s.started).Seconds()),
		"gate": map[string]any{
			"labToken":   s.gate.LabTokenEnabled(),
			"bearer":     s.gate.BearerEnabled(),
			"configured": s.gate.Configured(),
		},
	}
	if s.images != nil {
		s.writeCatalog(w, r, out, false)
		return
	}
	out["agent"] = map[string]any{"poolAvailable": false, "poolDir": s.opts.PoolDir}
	writeJSON(w, http.StatusOK, out)
}

func (s *Server) handleImages(w http.ResponseWriter, r *http.Request) {
	if !s.available(w, r) {
		return
	}
	s.writeCatalog(w, r, map[string]any{"ok": true}, true)
}

func (s *Server) handleImage(w http.ResponseWriter, r *http.Request) {
	if !s.available(w, r) {
		return
	}
	id, ok := s.imageID(w, r)
	if !ok {
		return
	}
	entry, found := s.images.Entry(time.Now(), id)
	if !found {
		writeJSON(w, http.StatusNotFound, map[string]any{"ok": false, "error": "no pool entry for " + id.String(), "image": entry})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "image": entry})
}

// handleFile streams one generation. http.ServeContent gives Range and resume,
// which is what lets a host recover a half-transferred multi-GB artifact without
// starting over.
//
// It deliberately does NOT go through imageID: the identity that names bytes is
// (hostPlatform, imageKey, generation). Every arch/variant of a key shares one
// directory and the artifact is content-named, so demanding an arch here would
// 400 every fetch of the query-less fileUrl the catalog and ensure hand out.
func (s *Server) handleFile(w http.ResponseWriter, r *http.Request) {
	if !s.available(w, r) {
		return
	}
	id := imagestore.ImageID{HostPlatform: r.PathValue("hostPlatform"), ImageKey: r.PathValue("imageKey")}
	if err := imagestore.ValidateLocation(id.HostPlatform, id.ImageKey); err != nil {
		s.writeLocalizedError(w, r, http.StatusBadRequest, "download.api_detail", "", map[string]any{"detail": err.Error()})
		return
	}
	generation := r.PathValue("generation")
	if !imagestore.ValidGenerationName(generation) {
		s.writeLocalizedError(w, r, http.StatusBadRequest, "download.api_invalid_generation_name", "", nil)
		return
	}
	f, fi, err := s.images.OpenGeneration(id, generation)
	if err != nil {
		s.writeLocalizedError(w, r, http.StatusNotFound, "download.api_generation_not_found", "", nil)
		return
	}
	defer f.Close()

	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Disposition", "attachment; filename=\""+sanitizeFilename(generation)+"\"")
	http.ServeContent(w, r, "", fi.ModTime(), f)
}

// sanitizeFilename keeps a Content-Disposition value free of quoting hazards.
func sanitizeFilename(name string) string {
	return strings.Map(func(r rune) rune {
		switch {
		case r == '"' || r == '\\' || r < 0x20:
			return '_'
		default:
			return r
		}
	}, name)
}

func (s *Server) handleEnsure(w http.ResponseWriter, r *http.Request) {
	if !s.available(w, r) {
		return
	}
	id, ok := s.imageID(w, r)
	if !ok {
		return
	}
	var fp imagestore.Fingerprint
	if !s.decodeOptional(w, r, &fp) {
		return
	}
	res := s.images.Ensure(time.Now(), id, fp)
	body := map[string]any{
		"ok":              res.HTTPStatus < 400,
		"state":           res.State,
		"localCurrent":    res.LocalCurrent,
		"stale":           res.Stale,
		"refreshInFlight": res.RefreshInFlight,
		"bytesDone":       res.BytesDone,
		"bytesTotal":      res.BytesTotal,
		"image":           res.Image,
	}
	if res.Reason != "" {
		body["reason"] = res.Reason
	}
	if res.FailureClass != "" {
		body["failureClass"] = res.FailureClass
	}
	if mode := s.imageStorageMode(); mode != "" {
		body["imageStorageMode"] = mode
	}
	if res.BackupEligibleAt != "" {
		body["backupEligibleAt"] = res.BackupEligibleAt
	}
	if res.Error != "" {
		body["error"] = res.Error
	}
	writeJSON(w, res.HTTPStatus, body)
}

func (s *Server) imageStorageMode() string {
	if mode, ok := s.images.(interface{ ImagesMode() string }); ok {
		return mode.ImagesMode()
	}
	return ""
}

// --- REGION: Diagnostics
func (s *Server) handleDiagnostics(w http.ResponseWriter, r *http.Request) {
	if !s.available(w, r) {
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":            true,
		"version":       s.opts.Version,
		"aggregatorUrl": s.opts.AggregatorURL,
		"diagnostics":   s.images.Diagnostics(r.Context()),
	})
}

// handleFidoTest runs one resolver attempt and returns the full capture. A
// failed attempt is still HTTP 200 with ok:false -- the test itself ran, and
// its outcome is the data the caller asked for; error statuses are kept for
// requests the route refused to run.
func (s *Server) handleFidoTest(w http.ResponseWriter, r *http.Request) {
	if !s.available(w, r) {
		return
	}
	arch := r.URL.Query().Get("arch")
	if arch == "" {
		s.writeLocalizedError(w, r, http.StatusBadRequest, "download.api_arch_query_parameter_is_required_amd64_or_arm64", "", nil)
		return
	}
	id := imagestore.ImageID{ImageKey: imagestore.KeyWindows11, Arch: arch}
	attempt, err := s.images.FidoTest(r.Context(), arch)
	if err != nil {
		s.record("fido-test", id, "refused", err.Error())
		s.writeLocalizedError(w, r, http.StatusBadRequest, "download.api_detail", "", map[string]any{"detail": err.Error()})
		return
	}
	// The minted URL itself stays out of the audit line: it is hundreds of
	// signature bytes that expire within hours, and the attempt JSON already
	// went to the caller who asked.
	outcome, detail := "ok", "url minted"
	if attempt.Error != "" {
		outcome, detail = "failed", attempt.Error
	}
	s.record("fido-test", id, outcome, detail)
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      attempt.Error == "",
		"attempt": attempt,
	})
}

// --- REGION: Refusal mapping
// refusalReason maps a refusal onto the fixed machine-readable token the control
// route contract promises. Anything the pool engine did not name -- a raw
// file system error from walking the share, say -- collapses to one constant:
// relaying it verbatim would break the contract and echo the pool path on a
// route that answers before any credential is checked.
func refusalReason(err error) string {
	switch msg := err.Error(); msg {
	case imagestore.ReasonPoolUnavailable, imagestore.ReasonImagesUnavailable, imagestore.ReasonSharedRetention, imagestore.ReasonLeaseReadOnly, imagestore.ReasonUnsupported, imagestore.ReasonDeleting:
		return msg
	default:
		return imagestore.ReasonPoolWalkFailed
	}
}

// namedRefusal reports whether err is one of the pool engine's own refusals
// (the pool is not mounted, another agent holds the lease, ...), which a route
// answers with its reason token, as opposed to a failure of the work itself.
func namedRefusal(err error) (string, bool) {
	reason := refusalReason(err)
	return reason, reason != imagestore.ReasonPoolWalkFailed
}

// refusalStatus keeps one condition to one status code across routes: ensure
// answers 404 for a family the agent has no resolver for, so the mutating routes
// must not answer 503 for the same thing.
func refusalStatus(reason string) int {
	if reason == imagestore.ReasonUnsupported {
		return http.StatusNotFound
	}
	if reason == imagestore.ReasonSharedRetention {
		return http.StatusConflict
	}
	return http.StatusServiceUnavailable
}

// --- REGION: Mutating routes
func (s *Server) handleRefresh(w http.ResponseWriter, r *http.Request) {
	if !s.available(w, r) {
		return
	}
	id, ok := s.imageID(w, r)
	if !ok {
		return
	}
	started, err := s.images.ForceRefresh(id)
	if err != nil {
		s.record("refresh", id, "failed", err.Error())
		reason := refusalReason(err)
		log.Printf("download-agent-service: refresh %s refused (%s): %v", id, reason, err)
		s.writeLocalizedError(w, r, refusalStatus(reason), "download.api_refresh_refused_reason", reason, map[string]any{"reason": reason})
		return
	}
	s.record("refresh", id, "started", "")
	writeJSON(w, http.StatusAccepted, map[string]any{"ok": true, "started": started, "joined": !started})
}

func (s *Server) handleDelete(w http.ResponseWriter, r *http.Request) {
	if !s.available(w, r) {
		return
	}
	id, ok := s.imageID(w, r)
	if !ok {
		return
	}
	if err := s.images.Delete(id); err != nil {
		s.record("delete", id, "failed", err.Error())
		if reason, named := namedRefusal(err); named {
			if reason == imagestore.ReasonSharedRetention {
				s.writeLocalizedError(w, r, refusalStatus(reason), "download.shared_images_manual_delete", reason, nil)
				return
			}
			s.writeLocalizedError(w, r, refusalStatus(reason), "download.api_delete_refused_reason", reason, map[string]any{"reason": reason})
			return
		}
		s.writeLocalizedError(w, r, http.StatusInternalServerError, "download.api_detail", "", map[string]any{"detail": err.Error()})
		return
	}
	s.record("delete", id, "ok", "")
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handlePrune(w http.ResponseWriter, r *http.Request) {
	if !s.available(w, r) {
		return
	}
	id, ok := s.imageID(w, r)
	if !ok {
		return
	}
	n, err := s.images.PrunePrevious(id)
	if err != nil {
		s.record("prune", id, "failed", err.Error())
		if reason, named := namedRefusal(err); named {
			if reason == imagestore.ReasonSharedRetention {
				s.writeLocalizedError(w, r, refusalStatus(reason), "download.shared_images_manual_delete", reason, nil)
				return
			}
			s.writeLocalizedError(w, r, refusalStatus(reason), "download.api_prune_refused_reason", reason, map[string]any{"reason": reason})
			return
		}
		s.writeLocalizedError(w, r, http.StatusInternalServerError, "download.api_detail", "", map[string]any{"detail": err.Error()})
		return
	}
	s.record("prune", id, "ok", "")
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "pruned": n})
}

func (s *Server) handleRefreshAll(w http.ResponseWriter, r *http.Request) {
	if !s.available(w, r) {
		return
	}
	n, err := s.images.RefreshAll()
	if err != nil {
		s.record("refresh-all", imagestore.ImageID{}, "failed", err.Error())
		reason := refusalReason(err)
		log.Printf("download-agent-service: pool-wide refresh refused (%s): %v", reason, err)
		s.writeLocalizedError(w, r, refusalStatus(reason), "download.api_pool_refresh_refused_reason", reason, map[string]any{"reason": reason})
		return
	}
	s.record("refresh-all", imagestore.ImageID{}, "ok", "")
	writeJSON(w, http.StatusAccepted, map[string]any{"ok": true, "started": n})
}

// --- REGION: Page and asset serving
func (s *Server) servePage(name string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		// No 'unsafe-inline' anywhere: the page carries no inline <style> and the
		// script sets the one dynamic dimension (the progress fill) through the
		// CSSOM, which CSP does not govern -- unlike a style="" attribute, which
		// this policy blocks.
		w.Header().Set("Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self'; base-uri 'none'; form-action 'none'")
		if !s.pages.Serve(w, r, name) {
			http.NotFound(w, r)
		}
	}
}

func (s *Server) handleAsset(w http.ResponseWriter, r *http.Request) {
	if s.pages.ServeAsset(w, r, strings.TrimPrefix(r.URL.Path, "/assets/")) {
		return
	}
	name := strings.TrimPrefix(r.URL.Path, "/assets/")
	clean := strings.TrimPrefix(filepath.ToSlash(filepath.Clean("/"+name)), "/")
	b, err := webFS.ReadFile("web/assets/" + clean)
	if err != nil {
		// Not one of this service's own files, so try the shared ones. The
		// runtime every page loads first lives in the SDK precisely so there is
		// one copy of it; a service overrides a shared name by shipping a file
		// of that name itself, which is why its own directory is searched first.
		shared, ct, ok := webui.Asset(clean)
		if !ok {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", ct)
		w.Header().Set("X-Content-Type-Options", "nosniff")
		_, _ = w.Write(shared)
		return
	}
	w.Header().Set("Content-Type", webui.ContentType(name))
	w.Header().Set("X-Content-Type-Options", "nosniff")
	_, _ = w.Write(b)
}
