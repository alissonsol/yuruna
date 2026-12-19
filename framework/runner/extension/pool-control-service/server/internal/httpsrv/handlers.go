// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 421c4718-82cf-4d57-84bf-cee3e3c4afe6

package httpsrv

import (
	"encoding/json"
	"io"
	"net/http"
	"path/filepath"
	"strings"
	"time"
	"unicode"
	"yuruna.com/framework/runner/extension/extension-sdk/jsonbody"

	"pool-control-service/internal/config"
	"pool-control-service/internal/configuration"
	"pool-control-service/internal/state"

	"yuruna.com/framework/runner/extension/extension-sdk/i18n"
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

	// Reads: unconditionally open on the trusted LAN, the same posture as the
	// aggregator's pool-status and every other extension service. The board
	// renders on a wall display with no credential, and nothing it shows is a
	// secret the LAN cannot already read from the pool.
	mux.HandleFunc("GET /api/hostinfo", s.handleHostInfo)
	mux.HandleFunc("GET /api/board", s.handleBoard)
	mux.HandleFunc("GET /api/hosts", s.handleHosts)
	// Hardware facts fanned out from each host's host service; separate from
	// /api/hosts so the page's periodic host-list reload does not pay (or
	// trigger) the pool-wide fan-out.
	mux.HandleFunc("GET /api/hosts/facts", s.handleHostFacts)
	// Historical event bodies require an unlocked session or internal bearer.
	mux.HandleFunc("GET /api/hosts/history", s.gate.Require(s.handleHostHistory))
	mux.HandleFunc("GET /api/scan", s.handleScanStatus)
	mux.HandleFunc("GET /api/state", s.handleState)
	mux.HandleFunc("GET /api/diagnostics", s.handleDiagnostics)
	// What each pool's members are currently doing. A read of the same
	// status.json every host already serves openly to the LAN.
	mux.HandleFunc("GET /api/pool/host-control", s.handleHostControlState)

	// Mutations: lab-token session or internal-auth-key bearer. Every one of these
	// rewrites pool configuration.
	mux.HandleFunc("POST /api/pool", s.gate.Require(s.handleNewPool))
	mux.HandleFunc("DELETE /api/pool", s.gate.Require(s.handleRemovePool))
	mux.HandleFunc("POST /api/pool/configured-state", s.gate.Require(s.handleConfiguredState))
	// Pool-wide control drives the members' live switches and releases a stored
	// pool pause on Continue. Both operations take the ordinary write gate.
	mux.HandleFunc("POST /api/pool/host-control", s.gate.Require(s.handleHostControlApply))
	// Per-host repair takes BOTH gates, in this order: the ordinary write gate,
	// then the operator credential in its own header. A lab session or the
	// internal authentication key alone is refused by the second, because the
	// lab key is reachable from the enrollment code and a session from a
	// public legacy proof. Registered even when unprovisioned, so the answer is
	// a named 503 rather than a 404 that reads like an old build.
	mux.HandleFunc("POST /api/host/repair", s.gate.Require(s.operatorGate.Require(s.handleHostRepair)))
	// Per-host update takes the same two gates as the repair. Its read half
	// signs and sends nothing: it is what the confirmation page renders from.
	mux.HandleFunc("POST /api/host/update", s.gate.Require(s.operatorGate.Require(s.handleHostUpdate)))
	mux.HandleFunc("GET /api/host/update", s.handleHostUpdatePrepare)
	mux.HandleFunc("POST /api/pool/host", s.gate.Require(s.handleAddHost))
	mux.HandleFunc("DELETE /api/pool/host", s.gate.Require(s.handleRemoveHost))
	mux.HandleFunc("POST /api/pool/move-host", s.gate.Require(s.handleMoveHost))
	// Repairing a re-keyed host rewrites pool membership, so it takes the same
	// gate as moving one by hand -- which is what an operator would otherwise
	// have to do, twice, from two ids read off a table.
	mux.HandleFunc("POST /api/pool/adopt-rekey", s.gate.Require(s.handleAdoptRekey))
	// Setting or clearing a pool's repositories repoints every member's next
	// cycle, so it takes the same gate as every other pool-configuration write.
	mux.HandleFunc("POST /api/pool/repositories", s.gate.Require(s.handleSetPoolRepositories))
	// Scanning is gated with the changes, not with the reads: it adds hosts to
	// what this daemon monitors, and it aims a burst of connection attempts at
	// a network the caller names.
	mux.HandleFunc("POST /api/scan", s.gate.Require(s.handleScanStart))
	mux.HandleFunc("POST /api/scan/forget", s.gate.Require(s.handleScanForget))

	// MCP over the same surface. Not wrapped in gate.Require: the protocol
	// decides per TOOL, so read-only tools keep the exposure of the open
	// routes they wrap.
	mux.HandleFunc("POST /mcp", s.mcpServer().Handler())

	mux.HandleFunc("GET /assets/", s.handleAsset)
	// Pages are served open; each mutation is gated above, and the board renders
	// its own lab-token prompt from /api/session. Gating the HTML too would mean
	// serving a 401 body a browser cannot act on.
	mux.HandleFunc("GET /pools", s.servePage("pools.html"))
	mux.HandleFunc("GET /scan", s.servePage("scan.html"))
	mux.HandleFunc("GET /diagnostics", s.servePage("diagnostics.html"))
	mux.HandleFunc("GET /hosts", s.servePage("hosts.html"))
	// The host update confirmation page, where a Diagnostics page on another
	// machine sends its operator.
	mux.HandleFunc("GET /host/update", s.serveHostUpdatePage())
	mux.HandleFunc("GET /{$}", s.servePage("board.html"))
	// Negotiation wraps everything so one request resolves its language once.
	// A page and the API calls it then makes must not each decide separately:
	// a board rendered in one language listing states named in another is a
	// difference no reader can attribute to anything real.
	return s.negotiator().Middleware(mux)
}

// --- REGION: JSON helpers
func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func writeErr(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, map[string]any{"ok": false, "error": msg})
}

// relayResult maps a CLI Result to the HTTP response: 200 {ok:true,...} on
// success, 500 {ok:false,error,stderr} on failure (a failed push is a failure).
func relayResult(w http.ResponseWriter, res configuration.Result) {
	if res.OK {
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "output": strings.TrimSpace(res.Stdout)})
		return
	}
	writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": firstNonEmpty(res.Error, res.Stderr, "operation failed"), "stderr": strings.TrimSpace(res.Stderr)})
}

// relay records an audit entry (when a state store is configured) and relays the
// result to the client. Every configuration mutation flows through here.
func (s *Server) relay(w http.ResponseWriter, action, target string, res configuration.Result) {
	if s.state != nil {
		detail := ""
		if !res.OK {
			detail = firstNonEmpty(res.Error, res.Stderr, "")
		}
		s.state.Record(time.Now(), state.AuditEntry{
			Publish: true,
			TimeUTC: time.Now().UTC().Format(time.RFC3339),
			Action:  action, Target: target, OK: res.OK, Detail: detail,
		})
	}
	relayResult(w, res)
}

// handleHealth serves the persisted status (last write, last-publish, heartbeat,
// configuration readability) when a state store is configured, else a plain "ok".
func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	if s.state == nil {
		_, _ = io.WriteString(w, "ok\n")
		return
	}
	writeJSON(w, http.StatusOK, s.state.Health())
}

// handleDiagnostics reports every dependency a UI request touches. It answers
// 200 even when checks fail: collecting the report succeeded, and the failing
// checks ARE the payload. Anything else would leave the one page meant to
// explain an outage unable to render during that outage.
func (s *Server) handleDiagnostics(w http.ResponseWriter, r *http.Request) {
	locale := i18n.FromRequest(r)
	if locale.ResolvedTag == "" {
		locale = s.negotiator().Resolve(r)
	}
	i18n.Apply(w.Header(), locale)
	writeJSON(w, http.StatusOK, s.collectDiagnostics(r.Context(), locale))
}

// --- REGION: Page and asset serving
// servePage serves one embedded document in the reader's language.
//
// The language is decided here, at the boundary, and written into the markup
// before it leaves: the document arrives already correct rather than being
// corrected by script after first paint. The representation is negotiated, so
// it carries Content-Language and varies on Accept-Language -- without that, a
// shared cache hands whichever language was asked for first to everyone.
func (s *Server) servePage(name string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		locale := i18n.FromRequest(r)
		if locale.ResolvedTag == "" {
			locale = s.negotiator().Resolve(r)
		}
		page, ok := s.assets.page(name, locale)
		if !ok {
			http.Error(w, "prepared page representation unavailable", http.StatusInternalServerError)
			return
		}

		h := w.Header()
		h.Set("Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; connect-src 'self'; img-src 'self'; base-uri 'none'; form-action 'none'")
		i18n.Apply(h, locale)
		serveAsset(w, r, page)
	}
}

// handleAsset serves a prepared static file. An asset is the same bytes in
// every language, so it is not negotiated and does not vary on the language
// header -- claiming it did would split every cache entry on a header that
// changes nothing about the response.
func (s *Server) handleAsset(w http.ResponseWriter, r *http.Request) {
	name := strings.TrimPrefix(r.URL.Path, "/assets/")
	clean := strings.TrimPrefix(filepath.ToSlash(filepath.Clean("/"+name)), "/")
	a, ok := s.assets.asset(clean)
	if !ok {
		http.NotFound(w, r)
		return
	}
	serveAsset(w, r, a)
}

// --- REGION: Request decoding
// decode reads a small JSON body that must arrive within the shared body read
// timeout: the server sets no ReadTimeout, so a client that sent its headers and
// then trickled the body would otherwise hold a goroutine for as long as it liked.
func decode(w http.ResponseWriter, r *http.Request, dst any) bool {
	if err := jsonbody.DecodeRequest(w, r, dst, config.MaxRequestBytes, false); err != nil {
		writeErr(w, http.StatusBadRequest, "invalid JSON body: "+err.Error())
		return false
	}
	return true
}

// --- REGION: Handlers
func (s *Server) handleState(w http.ResponseWriter, r *http.Request) {
	res := s.configuration.State(r.Context())
	if !res.OK {
		writeErr(w, http.StatusInternalServerError, firstNonEmpty(res.Error, res.Stderr, "pool configuration read failed"))
		return
	}
	// Get-PoolConfiguration.ps1 already emits a {ok,pools,autoEnrollment} JSON object; relay it.
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	_, _ = io.WriteString(w, strings.TrimSpace(res.Stdout))
}

func (s *Server) handleNewPool(w http.ResponseWriter, r *http.Request) {
	var body struct{ PoolID, DisplayName, ConfiguredState string }
	if !decode(w, r, &body) {
		return
	}
	if body.PoolID == "" {
		writeErr(w, http.StatusBadRequest, "poolID is required")
		return
	}
	if !cliValues(w, cliField{"poolID", body.PoolID, false}, cliField{"displayName", body.DisplayName, true}, cliField{"configuredState", body.ConfiguredState, false}) {
		return
	}
	s.relay(w, "new-pool", body.PoolID, s.configuration.NewPool(r.Context(), body.PoolID, body.DisplayName, body.ConfiguredState))
}

func (s *Server) handleRemovePool(w http.ResponseWriter, r *http.Request) {
	poolID := r.URL.Query().Get("poolID")
	if poolID == "" {
		writeErr(w, http.StatusBadRequest, "poolID is required")
		return
	}
	if !cliValues(w, cliField{"poolID", poolID, false}) {
		return
	}
	force := r.URL.Query().Get("force") == "true"
	s.relay(w, "remove-pool", poolID, s.configuration.RemovePool(r.Context(), poolID, force))
}

func (s *Server) handleConfiguredState(w http.ResponseWriter, r *http.Request) {
	var body struct{ PoolID, ConfiguredState string }
	if !decode(w, r, &body) {
		return
	}
	if body.PoolID == "" || body.ConfiguredState == "" {
		writeErr(w, http.StatusBadRequest, "poolID and configuredState are required")
		return
	}
	if !cliValues(w, cliField{"poolID", body.PoolID, false}, cliField{"configuredState", body.ConfiguredState, false}) {
		return
	}
	s.relay(w, "configured-state", body.PoolID, s.configuration.SetConfiguredState(r.Context(), body.PoolID, body.ConfiguredState))
}

func (s *Server) handleAddHost(w http.ResponseWriter, r *http.Request) {
	var body struct{ PoolID, HostID string }
	if !decode(w, r, &body) {
		return
	}
	if body.PoolID == "" || body.HostID == "" {
		writeErr(w, http.StatusBadRequest, "poolID and hostID are required")
		return
	}
	if !cliValues(w, cliField{"poolID", body.PoolID, false}, cliField{"hostID", body.HostID, false}) {
		return
	}
	s.relay(w, "add-host", body.PoolID, s.configuration.AddHost(r.Context(), body.PoolID, body.HostID))
}

func (s *Server) handleRemoveHost(w http.ResponseWriter, r *http.Request) {
	poolID := r.URL.Query().Get("poolID")
	hostID := r.URL.Query().Get("hostID")
	if poolID == "" || hostID == "" {
		writeErr(w, http.StatusBadRequest, "poolID and hostID are required")
		return
	}
	if !cliValues(w, cliField{"poolID", poolID, false}, cliField{"hostID", hostID, false}) {
		return
	}
	s.relay(w, "remove-host", poolID, s.configuration.RemoveHost(r.Context(), poolID, hostID, true))
}

// handleSetPoolRepositories sets or clears the framework and project
// repositories every member of a pool runs from its next cycle.
//
// Both URLs set, or both empty to clear: one URL alone is refused, because a
// runner overriding only one repository would pair a framework with a project
// it was never tested against. The values reach pwsh as separate argv entries,
// so the checks here are not about shell quoting. They exist because the
// Pools page makes free text the normal way in: a value that starts with '-'
// would bind as a parameter name, and whitespace or a control character in a
// URL is always a paste accident the CLI could only report less clearly.
func (s *Server) handleSetPoolRepositories(w http.ResponseWriter, r *http.Request) {
	var body struct {
		PoolID       string `json:"poolID"`
		FrameworkURL string `json:"frameworkUrl"`
		ProjectURL   string `json:"projectUrl"`
	}
	if !decode(w, r, &body) {
		return
	}
	poolID := strings.TrimSpace(body.PoolID)
	frameworkURL := strings.TrimSpace(body.FrameworkURL)
	projectURL := strings.TrimSpace(body.ProjectURL)
	if poolID == "" {
		writeErr(w, http.StatusBadRequest, "poolID is required")
		return
	}
	if !cliValues(w, cliField{"poolID", poolID, false}) {
		return
	}
	if (frameworkURL == "") != (projectURL == "") {
		writeErr(w, http.StatusBadRequest, "frameworkUrl and projectUrl must both be set, or both be empty to clear them")
		return
	}
	if !cliValue(frameworkURL, false) || !cliValue(projectURL, false) {
		writeErr(w, http.StatusBadRequest, "frameworkUrl and projectUrl must not contain whitespace or control characters, and must not start with '-'")
		return
	}
	if frameworkURL == "" {
		s.relay(w, "clear-repositories", poolID, s.configuration.ClearPoolRepositories(r.Context(), poolID))
		return
	}
	s.relay(w, "set-repositories", poolID, s.configuration.SetPoolRepositories(r.Context(), poolID, frameworkURL, projectURL))
}

// cliValue reports whether a value may be handed to a pool-admin CLI as a
// parameter value. Each value reaches pwsh as its own argv entry, so this is
// not about shell quoting: a value that starts with '-' binds as a parameter
// name, and a control character -- or, unless words is set, any whitespace --
// is a paste accident the CLI could only report less clearly. Empty passes:
// the caller decides what an empty value means.
func cliValue(v string, words bool) bool {
	if strings.HasPrefix(v, "-") {
		return false
	}
	for _, r := range v {
		if unicode.IsControl(r) || (!words && unicode.IsSpace(r)) {
			return false
		}
	}
	return true
}

// cliField is one request value bound for a pool-admin CLI, named as the
// request spells it so a refusal says which one.
type cliField struct {
	name, value string
	words       bool
}

// cliValues answers 400 for the first field cliValue refuses and reports
// whether every field passed.
func cliValues(w http.ResponseWriter, fields ...cliField) bool {
	for _, f := range fields {
		if cliValue(f.value, f.words) {
			continue
		}
		if f.words {
			writeErr(w, http.StatusBadRequest, f.name+" must not start with '-' or contain control characters")
		} else {
			writeErr(w, http.StatusBadRequest, f.name+" must not start with '-' or contain whitespace or control characters")
		}
		return false
	}
	return true
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if strings.TrimSpace(v) != "" {
			return v
		}
	}
	return ""
}
