// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 42486ec2-5e9a-4eba-945f-181e2c78575f

// Package hostctl drives another host's operator-control routes: the two pause
// switches behind the status page's "Pause after cycle" and "Pause after step"
// buttons. See
// ../../../../../../../docs/pool-admin.md#pool-status--pausing-and-continuing-every-member-at-once
// for the three-state model and the control-proof HMAC it shares with the
// other two implementations. -- hostctl.go
package hostctl

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"yuruna.com/framework/runner/extension/extension-sdk/controlproof"
	"yuruna.com/framework/runner/extension/extension-sdk/hostrepair"
	"yuruna.com/framework/runner/extension/extension-sdk/hostupdate"
)

// The states an operator picks between. They double as the per-host states a
// read reports, so the selector can show what it would set.
const (
	ActionContinue        = "continue"
	ActionPauseAfterCycle = "pause-after-cycle"
	ActionPauseAfterStep  = "pause-after-step"
)

// States that are observed but never commanded.
const (
	// StateBoth is a host with BOTH switches armed. Nothing here produces it;
	// an operator at the host's own status page, which has one button per
	// switch, can.
	StateBoth = "both"

	// StateUnknown is a host that did not answer.
	StateUnknown = "unknown"

	// StateMixed is never one host's state: it is what a POOL reports when its
	// members disagree. It lives here so every layer reads one vocabulary.
	StateMixed = "mixed"
)

const (
	// ProofTTL matches what the aggregator mints for a browser. The expiry is
	// judged by the HOST's clock, not ours, and a host accepts one no more than
	// 20 minutes out -- so the window is held well above the instant this proof
	// is actually used, and ordinary clock drift between two lab machines does
	// not turn into a refused control call.
	ProofTTL = 15 * time.Minute

	// DefaultTimeout bounds one call to one host. An operator is waiting on a
	// fan-out over every member, so a host that accepts a connection and then
	// says nothing must not be able to hold up the hosts that would answer.
	DefaultTimeout = 10 * time.Second

	// maxBodyBytes caps a response read. Both bodies are a short JSON document.
	maxBodyBytes = 1 << 20

	// proofFragment is how the aggregator's /go/host redirect carries a proof.
	proofFragment = "#yctl="
)

// ErrNoProof means no control proof was supplied, so nothing was sent: a host
// would refuse the call, and sending it anyway would spend a round trip to be
// told so.
var ErrNoProof = errors.New("no control proof")

// Proof is the retired unbound control proof "<expiry>.<base64 HMAC>", where
// HMAC = HMAC-SHA256(internal authentication key, "yuruna-control|proof|<expiry>").
// No host accepts it: it names no target, so it would open every host that
// shares the key.
func Proof(token string, expiry int64) string {
	return controlproof.Proof(token, expiry)
}

// Mint returns the unbound form valid for ttl from now, or "" when no token is
// held. Only that answer is used: whether this service holds a key decides
// between minting each member's bound proof locally and asking the aggregator.
func Mint(token string, ttl time.Duration) string {
	return controlproof.Mint(token, ttl)
}

// ProofFor is the bound form of Proof, "<expiry>.<hostID>.<base64 HMAC>": it
// opens hostID's /control/* routes and no other host's.
func ProofFor(token, hostID string, expiry int64) string {
	return controlproof.ProofFor(token, hostID, expiry)
}

// MintFor returns a proof bound to hostID and valid for ttl from now, or ""
// when no token is held.
func MintFor(token, hostID string, ttl time.Duration) string {
	return controlproof.MintFor(token, hostID, ttl)
}

// ScopePause narrows a proof to a host's pause and resume routes, all a
// pool-wide action calls.
const ScopePause = controlproof.ScopePause

// MintPause returns a proof bound to hostID that opens only its pause and resume
// routes, valid for ttl from now, or "" when no token is held.
func MintPause(token, hostID string, ttl time.Duration) string {
	return controlproof.MintForScope(token, hostID, ScopePause, ttl)
}

// Bound reports whether a proof names the host it is for, scoped or not. An
// aggregator that predates audiences hands out unbound proofs, which every
// host refuses.
func Bound(proof string) bool {
	n := strings.Count(proof, ".")
	return n == 2 || n == 3
}

// Scoped reports whether a proof is narrowed to one class of a host's routes.
// A host that predates scopes refuses one as proof-invalid, and the caller
// then retries with the host's full proof.
func Scoped(proof string) bool {
	return strings.Count(proof, ".") == 3
}

// RefusedProof reports whether err is a host refusing the proof itself, the
// answer a host that predates scoped proofs gives one.
func RefusedProof(err error) bool {
	var refusal *Error
	return errors.As(err, &refusal) && refusal.Reason == "proof-invalid"
}

// KnownAction reports whether action is one this package can apply.
func KnownAction(action string) bool {
	_, ok := routesFor(action)
	return ok
}

// routesFor returns the control routes that put a host in the requested state,
// in the order they must be called: the switch being ARMED goes first, so a
// call that fails between the two leaves the host more paused than asked for,
// never less.
func routesFor(action string) ([]string, bool) {
	switch action {
	case ActionContinue:
		return []string{"cycle-resume", "step-resume"}, true
	case ActionPauseAfterCycle:
		return []string{"cycle-pause", "step-resume"}, true
	case ActionPauseAfterStep:
		return []string{"step-pause", "cycle-resume"}, true
	}
	return nil, false
}

// Options configures a Client.
type Options struct {
	// Timeout bounds one call to one host; 0 selects DefaultTimeout.
	Timeout time.Duration

	// HTTPClient replaces the built-in client wholesale (tests inject one).
	HTTPClient *http.Client
}

// Client talks to host services.
type Client struct{ http *http.Client }

// New builds a Client.
func New(opts Options) *Client {
	if opts.HTTPClient != nil {
		return &Client{http: opts.HTTPClient}
	}
	timeout := opts.Timeout
	if timeout <= 0 {
		timeout = DefaultTimeout
	}
	return &Client{http: &http.Client{
		Timeout: timeout,
		// The aggregator's /go/host answer IS the redirect, so following it
		// would discard the proof and fetch a host's home page instead. A
		// control POST has no redirect to follow either.
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		// The same trusted-LAN posture the pool read and the beacon take: a
		// host service answers plain http, and the aggregator's TLS leaf
		// is signed by the proxy CA that no service guest has a trust-store entry
		// for, so demanding a verifiable certificate would disable this
		// outright.
		Transport: &http.Transport{TLSClientConfig: &tls.Config{InsecureSkipVerify: true, MinVersion: tls.VersionTLS12}}, //nolint:gosec // trusted-LAN; the proof authenticates the CALLER, not the host
	}}
}

// Error is a host's own refusal, kept structured because the fix differs per
// reason: an unenrolled host, a host holding a different internal
// authentication key and a host with a skewed clock all answer 403.
type Error struct {
	Status int
	Reason string
	Detail string
}

func (e *Error) Error() string {
	if text := reasonText[e.Reason]; text != "" {
		return text
	}
	if e.Detail != "" {
		return fmt.Sprintf("HTTP %d: %s", e.Status, e.Detail)
	}
	return fmt.Sprintf("HTTP %d", e.Status)
}

// reasonText turns a host's machine-readable refusal into the fix for it, so a
// pool operator reading a list of failed members is not left holding a bare
// 403 per host.
var reasonText = map[string]string{
	"host-token-missing":   "the host holds no internal authentication key (enroll it: pwsh operate/lab/Register-LabHost.ps1)",
	"proof-invalid":        "the host holds a different internal authentication key (re-enroll it against this lab)",
	"proof-expired":        "the host's clock is behind this service's (fix time sync on the host)",
	"proof-missing":        "the host received no control proof",
	"verifier-unavailable": "the host could not load its proof verifier",
}

// Apply puts one host into the requested state, presenting proof on each call.
func (c *Client) Apply(ctx context.Context, baseURL, action, proof string) error {
	routes, ok := routesFor(action)
	if !ok {
		return fmt.Errorf("unknown action %q", action)
	}
	if strings.TrimSpace(proof) == "" {
		return ErrNoProof
	}
	base, err := hostBase(baseURL)
	if err != nil {
		return err
	}
	for _, route := range routes {
		if err := c.post(ctx, base+"/control/"+route, proof); err != nil {
			return err
		}
	}
	return nil
}

// State reports which of the three states a host is in, from the same
// status.json its own page renders. Reads are open on a host, so this needs no
// proof -- and a host that refuses control still reports where it stands.
func (c *Client) State(ctx context.Context, baseURL string) (string, error) {
	base, err := hostBase(baseURL)
	if err != nil {
		return StateUnknown, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, base+"/runtime/status.json", nil)
	if err != nil {
		return StateUnknown, err
	}
	req.Header.Set("Cache-Control", "no-store")
	resp, err := c.http.Do(req)
	if err != nil {
		return StateUnknown, fmt.Errorf("the host did not answer: %w", err)
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxBodyBytes))
	if resp.StatusCode/100 != 2 {
		return StateUnknown, &Error{Status: resp.StatusCode, Detail: firstLine(body)}
	}
	if err != nil {
		return StateUnknown, err
	}
	var doc struct {
		StepPaused  bool `json:"stepPaused"`
		CyclePaused bool `json:"cyclePaused"`
	}
	if err := json.Unmarshal(body, &doc); err != nil {
		return StateUnknown, fmt.Errorf("the host's status document did not parse: %w", err)
	}
	switch {
	case doc.StepPaused && doc.CyclePaused:
		return StateBoth, nil
	case doc.StepPaused:
		return ActionPauseAfterStep, nil
	case doc.CyclePaused:
		return ActionPauseAfterCycle, nil
	}
	return ActionContinue, nil
}

// ProofFromAggregator asks the pool aggregator for a control proof through
// /go/host -- the identical proof a browser receives when an operator follows a
// dashboard host link, carried in the redirect's URL fragment. A nonempty
// scope asks for a proof narrowed to it (an aggregator that predates scopes
// ignores the parameter and mints the host's full proof).
//
// This is the fallback for a service that holds no internal authentication key of its own:
// nothing bakes that file into a service VM's seed, so requiring it would leave
// the pool-wide control unusable on a lab that never placed one by hand. The
// fragment never reaches a server or an access log -- here it never leaves this
// process either, because the redirect is read rather than followed.
func (c *Client) ProofFromAggregator(ctx context.Context, aggregatorBase, hostID, scope string) (string, error) {
	base := strings.TrimRight(strings.TrimSpace(aggregatorBase), "/")
	if base == "" || strings.TrimSpace(hostID) == "" {
		return "", ErrNoProof
	}
	query := "/go/host?host=" + url.QueryEscape(hostID)
	if scope != "" {
		query += "&scope=" + url.QueryEscape(scope)
	}
	resp, err := c.getFirstAnswer(ctx, base+query)
	if err != nil {
		return "", fmt.Errorf("the pool aggregator did not answer: %w", err)
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, maxBodyBytes))
	if resp.StatusCode/100 != 3 {
		return "", fmt.Errorf("the pool aggregator answered HTTP %d for the host lookup", resp.StatusCode)
	}
	// No fragment means the aggregator holds no internal authentication key of its own, so
	// the whole lab is loopback-only control. Say that, rather than sending a
	// proofless call to every member to collect identical 403s.
	_, proof, found := strings.Cut(resp.Header.Get("Location"), proofFragment)
	if !found || proof == "" {
		return "", errors.New("the pool aggregator minted no control proof (it holds no internal authentication key)")
	}
	return proof, nil
}

// getFirstAnswer performs a GET, falling back from https to plain http on a
// TRANSPORT failure only. The aggregator serves TLS only once its proxy-CA leaf
// is minted, so an older proxy answers :9400 in the clear; a protocol answer of
// any status is authoritative and is never retried against the other scheme.
// The same order the pool read takes, for the same reason.
func (c *Client) getFirstAnswer(ctx context.Context, rawURL string) (*http.Response, error) {
	candidates := []string{rawURL}
	if rest, ok := strings.CutPrefix(rawURL, "https://"); ok {
		candidates = append(candidates, "http://"+rest)
	}
	var lastErr error
	for _, candidate := range candidates {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, candidate, nil)
		if err != nil {
			lastErr = err
			continue
		}
		resp, err := c.http.Do(req)
		if err != nil {
			lastErr = err
			continue
		}
		return resp, nil
	}
	return nil, lastErr
}

// post sends one control call. A host requires X-Yuruna on every mutating
// control route (its cross-site request guard) in addition to the proof.
func (c *Client) post(ctx context.Context, endpoint, proof string) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, nil)
	if err != nil {
		return err
	}
	req.Header.Set("X-Yuruna", "1")
	req.Header.Set("X-Yuruna-Control", proof)
	resp, err := c.http.Do(req)
	if err != nil {
		return fmt.Errorf("the host did not answer: %w", err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, maxBodyBytes))
	if resp.StatusCode/100 == 2 {
		return nil
	}
	var doc struct {
		Reason string `json:"reason"`
		Error  string `json:"error"`
	}
	_ = json.Unmarshal(body, &doc)
	detail := doc.Error
	if detail == "" {
		detail = firstLine(body)
	}
	return &Error{Status: resp.StatusCode, Reason: doc.Reason, Detail: detail}
}

// --- REGION: Per-host repair
// Repair reply vocabulary, spelled as the host's listener puts it on the
// wire.
const (
	RepairActionSpawned        = "spawned"
	RepairActionAlreadyClaimed = "already_claimed"
	RepairActionCompleted      = "completed"

	RepairReasonBusy            = "busy"
	RepairReasonRequestConflict = "request_conflict"
	RepairReasonRequestClosed   = "request_closed"
	// RepairReasonReplyInvalid is this client's own verdict on an answer it
	// cannot use: an unexpected success or redirect, a mismatched request id,
	// or an undecodable body.
	RepairReasonReplyInvalid = "host_reply_invalid"
)

const (
	repairPath = "/control/host-repair"
	// maxRepairReplyBytes caps a repair reply read; every reply is a short
	// JSON document.
	maxRepairReplyBytes = 64 << 10
	// repairResendFloor is the least time that must remain on the caller's
	// context for the one same-id resend after a transport failure; less than
	// that and the resend could only be cut off mid-flight.
	repairResendFloor = 3 * time.Second
)

// ErrNoRepairProof means no repair proof was supplied, so nothing was sent.
var ErrNoRepairProof = errors.New("no repair proof")

// RepairRequest is what one repair asks of one host. RequestID is generated
// once by the caller and reused on every retry, so a retry is always the same
// request.
type RepairRequest struct {
	RequestID, Tier, MaxRung string
}

// RepairReply is a host's acceptance: 202 with spawned or already_claimed, or
// 200 with a stored completed replay (Replay true, Verdict and State set).
// StateURL is absolute and on the host's own origin, or empty.
type RepairReply struct {
	Status                                               int
	RequestID, Action, StateURL, Verdict, State, Ceiling string
	Replay                                               bool
}

// RepairError is every answer that is not an acceptance, for a repair and for
// a host update alike. Reason is the host's machine-readable reason (or
// RepairReasonReplyInvalid); Code and
// Detail are its catalog key and text, kept apart from Reason because the
// listener's refusals and the legacy transport gate's use the fields
// differently. Status 0 means the host never answered.
type RepairError struct {
	Status                                                                 int
	Reason, Code, Detail, RequestID, ActiveRequestID, ActiveKind, StateURL string
	State, Verdict                                                         string
	Retryable                                                              bool
}

// Error is the machine form; the route renders the operator text.
func (e *RepairError) Error() string {
	return fmt.Sprintf("host repair: HTTP %d reason=%s", e.Status, e.Reason)
}

// repairReplyDoc is the reply both operation routes write; Scope and
// Supersedes appear only in a host update's.
type repairReplyDoc struct {
	OK              bool   `json:"ok"`
	Scope           string `json:"scope"`
	Supersedes      string `json:"supersedes"`
	RequestID       string `json:"requestId"`
	Action          string `json:"action"`
	StateURL        string `json:"stateUrl"`
	Verdict         string `json:"verdict"`
	State           string `json:"state"`
	Ceiling         string `json:"ceiling"`
	Reason          string `json:"reason"`
	Error           string `json:"error"`
	Code            string `json:"code"`
	ActiveRequestID string `json:"activeRequestId"`
	ActiveKind      string `json:"activeKind"`
}

// Repair asks one host to admit one repair request. It is a method of its
// own, not an action of Apply: it carries a JSON body, both the legacy
// transport proof and the repair proof, and a typed reply.
//
// Nothing is sent unless every field is valid and both proofs are present. A
// transport failure is resent once -- the identical body and proofs, so the
// host sees the same request id and answers already_claimed if the first copy
// arrived -- when at least repairResendFloor remains on ctx. A new request id
// is never generated here.
func (c *Client) Repair(ctx context.Context, baseURL string, req RepairRequest, controlProof, repairProof string) (RepairReply, error) {
	switch {
	case !hostrepair.ValidRequestID(req.RequestID):
		return RepairReply{}, fmt.Errorf("%w: requestId", hostrepair.ErrInvalidClaim)
	case !hostrepair.ValidTier(req.Tier):
		return RepairReply{}, fmt.Errorf("%w: tier", hostrepair.ErrInvalidClaim)
	case !hostrepair.ValidRung(req.MaxRung):
		return RepairReply{}, fmt.Errorf("%w: maxRung", hostrepair.ErrInvalidClaim)
	case strings.TrimSpace(controlProof) == "":
		return RepairReply{}, ErrNoProof
	case strings.TrimSpace(repairProof) == "":
		return RepairReply{}, ErrNoRepairProof
	}
	base, err := hostBase(baseURL)
	if err != nil {
		return RepairReply{}, err
	}
	body, err := json.Marshal(struct {
		RequestID string `json:"requestId"`
		Tier      string `json:"tier"`
		MaxRung   string `json:"maxRung"`
	}{req.RequestID, req.Tier, req.MaxRung})
	if err != nil {
		return RepairReply{}, err
	}
	resp, err := c.sendOperation(ctx, base+repairPath, body, controlProof, hostrepair.ProofHeader, repairProof)
	if err != nil && ctx.Err() == nil && remainingAtLeast(ctx, repairResendFloor) {
		resp, err = c.sendOperation(ctx, base+repairPath, body, controlProof, hostrepair.ProofHeader, repairProof)
	}
	if err != nil {
		return RepairReply{}, &RepairError{Status: 0, RequestID: req.RequestID, Retryable: true, Detail: err.Error()}
	}
	defer resp.Body.Close()
	raw, readErr := io.ReadAll(io.LimitReader(resp.Body, maxRepairReplyBytes+1))
	var doc repairReplyDoc
	parsed := readErr == nil && len(raw) <= maxRepairReplyBytes && json.Unmarshal(raw, &doc) == nil
	invalid := func(detail string) (RepairReply, error) {
		return RepairReply{}, &RepairError{Status: resp.StatusCode, Reason: RepairReasonReplyInvalid, Detail: detail, RequestID: req.RequestID}
	}
	if parsed && doc.RequestID != "" && doc.RequestID != req.RequestID {
		return invalid("the host answered for another request id")
	}
	stateURL := ""
	if parsed {
		stateURL = sameOriginURL(base, doc.StateURL)
	}
	switch {
	case resp.StatusCode == http.StatusAccepted:
		if !parsed || !doc.OK || doc.RequestID != req.RequestID ||
			(doc.Action != RepairActionSpawned && doc.Action != RepairActionAlreadyClaimed) {
			return invalid("an acceptance without a matching request id and action")
		}
		return RepairReply{Status: resp.StatusCode, RequestID: doc.RequestID, Action: doc.Action, StateURL: stateURL, Ceiling: doc.Ceiling}, nil
	case resp.StatusCode == http.StatusOK:
		if !parsed || !doc.OK || doc.RequestID != req.RequestID || doc.Action != RepairActionCompleted {
			return invalid("a success that is not a completed replay of this request")
		}
		return RepairReply{Status: resp.StatusCode, RequestID: doc.RequestID, Action: doc.Action, StateURL: stateURL,
			Verdict: doc.Verdict, State: doc.State, Ceiling: doc.Ceiling, Replay: true}, nil
	case resp.StatusCode/100 == 2 || resp.StatusCode/100 == 3 || resp.StatusCode < 200:
		return invalid(fmt.Sprintf("unexpected HTTP %d", resp.StatusCode))
	}
	return RepairReply{}, operationRefusal(resp.StatusCode, req.RequestID, stateURL, parsed, doc, raw)
}

// operationRefusal is the RepairError for an answer that is not an
// acceptance.
func operationRefusal(status int, requestID, stateURL string, parsed bool, doc repairReplyDoc, raw []byte) *RepairError {
	e := &RepairError{Status: status, RequestID: requestID, StateURL: stateURL}
	if parsed {
		e.Reason, e.Code, e.Detail = doc.Reason, doc.Code, doc.Error
		e.ActiveRequestID, e.ActiveKind, e.State, e.Verdict = doc.ActiveRequestID, doc.ActiveKind, doc.State, doc.Verdict
	} else {
		e.Detail = firstLine(raw)
	}
	// A 409 is an answer about this request (busy with another, or already
	// used differently): retrying it unchanged cannot succeed. A timeout or a
	// server-side failure can.
	e.Retryable = status == http.StatusRequestTimeout || status/100 == 5
	return e
}

// sendOperation performs one POST of an operation body with the transport
// proof and the operation's own proof in its own header.
func (c *Client) sendOperation(ctx context.Context, endpoint string, body []byte, controlProof, proofHeader, proof string) (*http.Response, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Yuruna", "1")
	req.Header.Set("X-Yuruna-Control", controlProof)
	req.Header.Set(proofHeader, proof)
	return c.http.Do(req)
}

// --- REGION: Per-host update
// Update reply vocabulary, spelled as the host's listener puts it on the
// wire. A refusal reuses the repair's reasons where they mean the same.
const (
	UpdateActionQueued         = "queued"
	UpdateActionAlreadyQueued  = "already_queued"
	UpdateActionAlreadyClaimed = "already_claimed"
	UpdateActionCompleted      = "completed"

	updatePath        = "/control/host-update"
	controlStatusPath = "/control/control-status"
	// maxControlStatusBytes caps a control-status read; a host keeps its
	// answer under 4096 bytes.
	maxControlStatusBytes = 16 << 10
)

// ErrNoUpdateProof means no update proof was supplied, so nothing was sent.
var ErrNoUpdateProof = errors.New("no update proof")

// UpdateCapability is the update object of a host's control-status, read
// from the host itself: the aggregator decodes only the fields it knows and
// does not carry this one.
type UpdateCapability struct {
	Protocol     int    `json:"protocol"`
	Availability string `json:"availability"`
	Scopes       string `json:"scopes"`
	Reason       string `json:"reason"`
	Remote       string `json:"remote"`
	State        string `json:"state"`
	Caller       string `json:"caller"`
	PoolControl  string `json:"poolControl"`
}

// HasScope reports whether the capability lists scope.
func (u UpdateCapability) HasScope(scope string) bool {
	for _, s := range strings.Split(u.Scopes, ",") {
		if s == scope {
			return true
		}
	}
	return false
}

// ControlStatus is what a host's /control/control-status says about itself.
// Present is false when the host's answer carries no update object: a host
// on code that predates host updates.
type ControlStatus struct {
	HostID  string
	Update  UpdateCapability
	Present bool
}

// ControlStatus reads a host's control-status. Reads are open on a host, so
// this needs no proof.
func (c *Client) ControlStatus(ctx context.Context, baseURL string) (ControlStatus, error) {
	base, err := hostBase(baseURL)
	if err != nil {
		return ControlStatus{}, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, base+controlStatusPath, nil)
	if err != nil {
		return ControlStatus{}, err
	}
	req.Header.Set("Cache-Control", "no-store")
	resp, err := c.http.Do(req)
	if err != nil {
		return ControlStatus{}, fmt.Errorf("the host did not answer: %w", err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxControlStatusBytes+1))
	if resp.StatusCode/100 != 2 {
		return ControlStatus{}, &Error{Status: resp.StatusCode, Detail: firstLine(raw)}
	}
	if err != nil || len(raw) > maxControlStatusBytes {
		return ControlStatus{}, fmt.Errorf("the host's control status could not be read")
	}
	var doc struct {
		HostID string            `json:"hostID"`
		Update *UpdateCapability `json:"update"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		return ControlStatus{}, fmt.Errorf("the host's control status did not parse: %w", err)
	}
	out := ControlStatus{HostID: doc.HostID}
	if doc.Update != nil {
		out.Update, out.Present = *doc.Update, true
	}
	return out, nil
}

// UpdateRequest is what one host update asks of one host. RequestID is minted
// once by the caller and reused on every retry. ExpectCommit is empty when the
// request names none.
type UpdateRequest struct {
	RequestID, Scope string
	DrainSeconds     int
	ExpectCommit     string
}

// UpdateReply is a host's acceptance: 202 with queued, already_queued or
// already_claimed, or 200 with a stored completed replay (Replay true, State
// and Verdict set). StateURL is absolute and on the host's own origin, or
// empty.
type UpdateReply struct {
	Status                                                         int
	RequestID, Action, Scope, StateURL, Verdict, State, Supersedes string
	Replay                                                         bool
}

// Update asks one host to admit one host update. It carries both the legacy
// transport proof and the update proof, with the drain bound always explicit:
// the host compares the proof with the request's effective values, and an
// explicit value leaves no default to disagree about.
//
// Nothing is sent unless every field is valid and both proofs are present. A
// transport failure is resent once with the identical body and proofs when at
// least repairResendFloor remains on ctx.
func (c *Client) Update(ctx context.Context, baseURL string, req UpdateRequest, controlProof, updateProof string) (UpdateReply, error) {
	switch {
	case !hostrepair.ValidRequestID(req.RequestID):
		return UpdateReply{}, fmt.Errorf("%w: requestId", hostupdate.ErrInvalidClaim)
	case !hostupdate.ValidScope(req.Scope):
		return UpdateReply{}, fmt.Errorf("%w: scope", hostupdate.ErrInvalidClaim)
	case !hostupdate.ValidDrainSeconds(req.DrainSeconds):
		return UpdateReply{}, fmt.Errorf("%w: drainSeconds", hostupdate.ErrInvalidClaim)
	case !hostupdate.ValidExpectCommit(req.ExpectCommit):
		return UpdateReply{}, fmt.Errorf("%w: expectCommit", hostupdate.ErrInvalidClaim)
	case strings.TrimSpace(controlProof) == "":
		return UpdateReply{}, ErrNoProof
	case strings.TrimSpace(updateProof) == "":
		return UpdateReply{}, ErrNoUpdateProof
	}
	base, err := hostBase(baseURL)
	if err != nil {
		return UpdateReply{}, err
	}
	body, err := json.Marshal(struct {
		RequestID    string `json:"requestId"`
		Scope        string `json:"scope"`
		DrainSeconds int    `json:"drainSeconds"`
		ExpectCommit string `json:"expectCommit,omitempty"`
	}{req.RequestID, req.Scope, req.DrainSeconds, req.ExpectCommit})
	if err != nil {
		return UpdateReply{}, err
	}
	resp, err := c.sendOperation(ctx, base+updatePath, body, controlProof, hostupdate.ProofHeader, updateProof)
	if err != nil && ctx.Err() == nil && remainingAtLeast(ctx, repairResendFloor) {
		resp, err = c.sendOperation(ctx, base+updatePath, body, controlProof, hostupdate.ProofHeader, updateProof)
	}
	if err != nil {
		return UpdateReply{}, &RepairError{Status: 0, RequestID: req.RequestID, Retryable: true, Detail: err.Error()}
	}
	defer resp.Body.Close()
	raw, readErr := io.ReadAll(io.LimitReader(resp.Body, maxRepairReplyBytes+1))
	var doc repairReplyDoc
	parsed := readErr == nil && len(raw) <= maxRepairReplyBytes && json.Unmarshal(raw, &doc) == nil
	invalid := func(detail string) (UpdateReply, error) {
		return UpdateReply{}, &RepairError{Status: resp.StatusCode, Reason: RepairReasonReplyInvalid, Detail: detail, RequestID: req.RequestID}
	}
	if parsed && doc.RequestID != "" && doc.RequestID != req.RequestID {
		return invalid("the host answered for another request id")
	}
	stateURL := ""
	if parsed {
		stateURL = sameOriginURL(base, doc.StateURL)
	}
	switch {
	case resp.StatusCode == http.StatusAccepted:
		if !parsed || !doc.OK || doc.RequestID != req.RequestID ||
			(doc.Action != UpdateActionQueued && doc.Action != UpdateActionAlreadyQueued && doc.Action != UpdateActionAlreadyClaimed) {
			return invalid("an acceptance without a matching request id and action")
		}
		supersedes := ""
		if hostrepair.ValidRequestID(doc.Supersedes) {
			supersedes = doc.Supersedes
		}
		return UpdateReply{Status: resp.StatusCode, RequestID: doc.RequestID, Action: doc.Action, Scope: req.Scope, StateURL: stateURL, Supersedes: supersedes}, nil
	case resp.StatusCode == http.StatusOK:
		if !parsed || !doc.OK || doc.RequestID != req.RequestID || doc.Action != UpdateActionCompleted {
			return invalid("a success that is not a completed replay of this request")
		}
		return UpdateReply{Status: resp.StatusCode, RequestID: doc.RequestID, Action: doc.Action, Scope: req.Scope, StateURL: stateURL,
			Verdict: doc.Verdict, State: doc.State, Replay: true}, nil
	case resp.StatusCode/100 == 2 || resp.StatusCode/100 == 3 || resp.StatusCode < 200:
		return invalid(fmt.Sprintf("unexpected HTTP %d", resp.StatusCode))
	}
	return UpdateReply{}, operationRefusal(resp.StatusCode, req.RequestID, stateURL, parsed, doc, raw)
}

// remainingAtLeast reports whether ctx allows at least d more; a context with
// no deadline always does.
func remainingAtLeast(ctx context.Context, d time.Duration) bool {
	deadline, ok := ctx.Deadline()
	return !ok || time.Until(deadline) >= d
}

// sameOriginURL resolves a state URL the host returned against the host's own
// base and keeps it only when it stays on that origin, so a host reply cannot
// point a caller at another server.
func sameOriginURL(base, ref string) string {
	if strings.TrimSpace(ref) == "" {
		return ""
	}
	b, err := url.Parse(base)
	if err != nil {
		return ""
	}
	r, err := url.Parse(ref)
	if err != nil {
		return ""
	}
	abs := b.ResolveReference(r)
	if abs.Scheme != b.Scheme || abs.Host != b.Host || abs.User != nil {
		return ""
	}
	return abs.String()
}

// hostBase normalizes a host base URL, refusing anything that is not an
// absolute http(s) address. The addresses come from the aggregator, which this
// service reads unauthenticated.
func hostBase(baseURL string) (string, error) {
	raw := strings.TrimRight(strings.TrimSpace(baseURL), "/")
	if raw == "" {
		return "", &hostAddressError{text: "the pool holds no address for the host"}
	}
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" || (u.Scheme != "http" && u.Scheme != "https") {
		return "", &hostAddressError{text: fmt.Sprintf("unusable host address %q", baseURL)}
	}
	return raw, nil
}

// ErrHostAddress means the host's address was missing or not an absolute
// http(s) URL, so nothing was sent. The error's own text quotes that address,
// which comes from the aggregator unauthenticated; a caller that relays the
// failure to someone else matches this instead of forwarding the text.
var ErrHostAddress = errors.New("unusable host address")

// hostAddressError keeps hostBase's operator text while matching
// ErrHostAddress.
type hostAddressError struct{ text string }

func (e *hostAddressError) Error() string        { return e.text }
func (e *hostAddressError) Is(target error) bool { return target == ErrHostAddress }

// firstLine keeps an unstructured error body to one short line, so a host
// answering an HTML error page does not push a page of markup into a UI notice.
func firstLine(body []byte) string {
	s := strings.TrimSpace(string(body))
	if i := strings.IndexAny(s, "\r\n"); i >= 0 {
		s = s[:i]
	}
	if len(s) > 200 {
		s = s[:200] + "..."
	}
	return s
}
