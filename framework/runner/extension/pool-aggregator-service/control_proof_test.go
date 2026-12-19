// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 42891177-a774-4abf-8eda-74a0b372c36f

package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"

	"yuruna.com/framework/runner/extension/extension-sdk/controlproof"
)

// TestMintControlProofGolden pins the cross-language control-proof format. The vector is
// shared with Test.HostConfigSync\Get-YurunaControlProof (PowerShell): the same token +
// expiry must yield the same wire string on both sides, or a Grafana-minted proof would
// never validate on the host. If this fails, the Go mint and the PowerShell verify have
// drifted (HMAC key/data, base64 flavor, or the "<expiry>.<proof>" framing).
func TestMintControlProofGolden(t *testing.T) {
	const token = "yuruna-net1-golden-token"
	const expiry int64 = 1900000000
	const want = "1900000000.0l+y7qrGppfHhBxHwLiLx702JdmA5KuxcFOmENJnZDs="
	if got := controlProofFor(token, expiry); got != want {
		t.Fatalf("control proof mismatch (Go must match PowerShell Get-YurunaControlProof):\n got  %q\n want %q", got, want)
	}
}

// TestMintControlProofEmptyToken: no configured internal authentication key -> no proof, so /go/host
// adds no fragment and the host falls back to loopback-only control.
func TestMintControlProofEmptyToken(t *testing.T) {
	if got := mintControlProof("", repairHostIDForProofs, 0); got != "" {
		t.Fatalf("empty token must yield empty proof, got %q", got)
	}
}

// --- REGION: Verification
// The answer an extension service cannot work out for itself.
const proofToken = "sekret-internal-auth-key"

// repairHostIDForProofs is a host ID used as the audience of a host-bound proof.
const repairHostIDForProofs = "42aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

// TestVerifyControlProofAcceptsWhatItMints closes the loop on the format: what this
// daemon hands a browser is what this daemon will later accept back from the service
// that browser landed on.
func TestVerifyControlProofAcceptsWhatItMints(t *testing.T) {
	now := time.Now()
	proof := mintControlProof(proofToken, repairHostIDForProofs, controlProofTTL)
	if !verifyControlProof(proofToken, proof, repairHostIDForProofs, now, controlProofMaxTTL) {
		t.Fatalf("a freshly minted proof did not verify: %q", proof)
	}
}

func TestVerifyControlProofRefusesWhatItDidNotMint(t *testing.T) {
	now := time.Now()
	fresh := now.Add(controlProofTTL).Unix()
	bound := func(token string, expiry int64) string {
		return controlproof.ProofFor(token, repairHostIDForProofs, expiry)
	}
	cases := []struct {
		name  string
		token string
		wire  string
	}{
		{"another lab's token", proofToken, bound("a-different-lab", fresh)},
		// The ceiling is what stops a captured token minting an eternal pass.
		{"expiry beyond the ceiling", proofToken, bound(proofToken, now.Add(controlProofMaxTTL+time.Minute).Unix())},
		{"already expired", proofToken, bound(proofToken, now.Add(-time.Second).Unix())},
		{"tampered signature", proofToken, strconv.FormatInt(fresh, 10) + "." + repairHostIDForProofs + ".AAAA"},
		{"no dot", proofToken, "not-a-proof"},
		{"empty proof", proofToken, ""},
		// A daemon holding no token has no key to check against, so nothing verifies.
		{"no token held", "", bound(proofToken, fresh)},
	}
	for _, c := range cases {
		if verifyControlProof(c.token, c.wire, "", now, controlProofMaxTTL) {
			t.Errorf("%s: verified, want refused", c.name)
		}
	}
}

// The unbound form names no target, so it would open every host and service
// that shares the key; it is refused whatever audience the caller names, and
// the route an extension service asks answers it as not valid.
func TestVerifyControlProofRefusesAnUnboundProof(t *testing.T) {
	now := time.Now()
	unbound := controlProofFor(proofToken, now.Add(controlProofTTL).Unix())
	for _, audience := range []string{"", repairHostIDForProofs, "svc-stash-service"} {
		if verifyControlProof(proofToken, unbound, audience, now, controlProofMaxTTL) {
			t.Errorf("an unbound proof verified for audience %q", audience)
		}
	}
	s := newPoolState("default", 8080)
	s.internalAuthenticationKey = proofToken
	for _, body := range []string{
		`{"proof":` + strconv.Quote(unbound) + `}`,
		`{"proof":` + strconv.Quote(unbound) + `,"audience":"svc-stash-service"}`,
	} {
		if rec := postProof(t, s, body); rec.Code != http.StatusUnauthorized {
			t.Errorf("POST /api/v1/control-proof %s = %d, want 401", body, rec.Code)
		}
	}
}

// postProof exercises the route an extension service calls when it holds no token of
// its own and so cannot judge an arriving proof.
func postProof(t *testing.T, s *poolState, body string) *httptest.ResponseRecorder {
	t.Helper()
	rec := httptest.NewRecorder()
	s.handleControlProof(rec, httptest.NewRequest("POST", "/api/v1/control-proof", strings.NewReader(body)))
	return rec
}

func TestControlProofRouteAnswersTheVerdictAndNothingElse(t *testing.T) {
	s := newPoolState("default", 8080)
	s.internalAuthenticationKey = proofToken

	rec := postProof(t, s, `{"proof":`+strconv.Quote(mintControlProof(proofToken, "svc-stash-service", controlProofTTL))+`,"audience":"svc-stash-service"}`)
	if rec.Code != http.StatusOK {
		t.Fatalf("fresh proof = %d, want 200", rec.Code)
	}
	var ok struct{ OK bool }
	if err := json.Unmarshal(rec.Body.Bytes(), &ok); err != nil || !ok.OK {
		t.Fatalf("body = %q, want {\"ok\":true}", rec.Body.String())
	}

	rec = postProof(t, s, `{"proof":`+strconv.Quote(mintControlProof("a-different-lab", "svc-stash-service", time.Minute))+`}`)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("proof from another lab = %d, want 401", rec.Code)
	}
}

// No token is not "not valid": a daemon that cannot judge says so with a 503, so the
// asking service reports "could not check" rather than locking an operator out over
// a verdict nobody reached.
func TestControlProofRouteSelfGatesWithoutAToken(t *testing.T) {
	s := newPoolState("default", 8080)
	s.internalAuthenticationKey = ""
	if rec := postProof(t, s, `{"proof":"1900000000.AAAA"}`); rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("no internal authentication key = %d, want 503", rec.Code)
	}
}

// The redirect that carries an operator from the dashboard into a service UI hands
// over the proof in the FRAGMENT, so it never reaches a server or an access log --
// and what it hands over is a proof this daemon will verify.
func TestGoStashCarriesAVerifiableProofInTheFragment(t *testing.T) {
	s := newPoolState("default", 8080)
	s.internalAuthenticationKey = proofToken
	hid := "42512149e3dc437ca677a40828382528"
	s.view().Hosts[hid] = &hostView{
		HostID:           hid,
		ExtensionTargets: map[string]string{"download-agent-service": "http://10.0.0.9"},
		LastSeenUnixMs:   time.Now().UnixMilli(),
	}
	seedExtensionHealth(s, hid, "download-agent-service", "http://10.0.0.9")

	rec := httptest.NewRecorder()
	s.handleGoStash(rec, httptest.NewRequest("GET", "/go/stash?host="+hid+"&area=download-agent-service", nil))
	if rec.Code != http.StatusFound {
		t.Fatalf("status = %d, want 302", rec.Code)
	}
	loc := rec.Header().Get("Location")
	base, frag, found := strings.Cut(loc, "#yctl=")
	if !found {
		t.Fatalf("Location = %q, want a #yctl= fragment", loc)
	}
	if base != "http://10.0.0.9" {
		t.Errorf("redirect target = %q, want http://10.0.0.9", base)
	}
	if !verifyControlProof(proofToken, frag, "svc-download-agent-service", time.Now(), controlProofMaxTTL) {
		t.Errorf("the fragment %q is not a proof this daemon would accept back", frag)
	}
	if verifyControlProof(proofToken, frag, "svc-stash-service", time.Now(), controlProofMaxTTL) || verifyControlProof(proofToken, frag, hid, time.Now(), controlProofMaxTTL) {
		t.Errorf("the fragment %q unlocks a target it was not minted for", frag)
	}
}

// With no token there is nothing to mint, so the link still works and the service UI
// simply asks for the lab token as it always did.
func TestGoStashCarriesNoFragmentWithoutAToken(t *testing.T) {
	s := newPoolState("default", 8080)
	hid := "42512149e3dc437ca677a40828382528"
	s.view().Hosts[hid] = &hostView{
		HostID:           hid,
		ExtensionTargets: map[string]string{"stash-service": "http://10.0.0.5"},
		LastSeenUnixMs:   time.Now().UnixMilli(),
	}
	seedExtensionHealth(s, hid, stashArea, "http://10.0.0.5")

	rec := httptest.NewRecorder()
	s.handleGoStash(rec, httptest.NewRequest("GET", "/go/stash?host="+hid, nil))
	if loc := rec.Header().Get("Location"); loc != "http://10.0.0.5" {
		t.Errorf("Location = %q, want the bare target with no fragment", loc)
	}
}

// A proof /go/host hands a browser opens that host and no other: the key is
// pool-wide, so without the binding a proof lifted from one address bar would
// unlock every host for its lifetime.
func TestGoHostBindsItsProofToTheHost(t *testing.T) {
	s := newPoolState("default", 8080)
	s.internalAuthenticationKey = proofToken
	hid := "42512149e3dc437ca677a40828382528"
	s.view().Hosts[hid] = &hostView{HostID: hid, BaseURL: "http://192.0.2.10:8080", CurrentIP: "192.0.2.10", Reachable: true, LastSeenUnixMs: time.Now().UnixMilli()}
	rec := httptest.NewRecorder()
	s.handleGoHost(rec, httptest.NewRequest(http.MethodGet, "/go/host?host="+hid, nil))
	_, frag, found := strings.Cut(rec.Header().Get("Location"), "#yctl=")
	if rec.Code != http.StatusFound || !found {
		t.Fatalf("status %d, Location %q", rec.Code, rec.Header().Get("Location"))
	}
	if !strings.Contains(frag, "."+hid+".") {
		t.Fatalf("fragment %q is not bound to %s", frag, hid)
	}
	if !verifyControlProof(proofToken, frag, hid, time.Now(), controlProofMaxTTL) {
		t.Fatal("the host the proof was minted for refuses it")
	}
	if verifyControlProof(proofToken, frag, "42bbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", time.Now(), controlProofMaxTTL) {
		t.Fatal("another host accepts it")
	}
}

// pool-control asks /go/host for a pause-scoped proof: it opens that host's
// pause and resume routes and nothing else there, and no other host.
func TestGoHostMintsTheScopeItIsAskedFor(t *testing.T) {
	s := newPoolState("default", 8080)
	s.internalAuthenticationKey = proofToken
	hid := "42512149e3dc437ca677a40828382528"
	s.view().Hosts[hid] = &hostView{HostID: hid, BaseURL: "http://192.0.2.10:8080", CurrentIP: "192.0.2.10", Reachable: true, LastSeenUnixMs: time.Now().UnixMilli()}
	rec := httptest.NewRecorder()
	s.handleGoHost(rec, httptest.NewRequest(http.MethodGet, "/go/host?host="+hid+"&scope=pause", nil))
	_, frag, found := strings.Cut(rec.Header().Get("Location"), "#yctl=")
	if rec.Code != http.StatusFound || !found {
		t.Fatalf("status %d, Location %q", rec.Code, rec.Header().Get("Location"))
	}
	if !controlproof.VerifyScoped(proofToken, frag, hid, []string{controlproof.ScopePause}, time.Now(), controlProofMaxTTL) {
		t.Fatalf("fragment %q does not open %s's pause routes", frag, hid)
	}
	if verifyControlProof(proofToken, frag, hid, time.Now(), controlProofMaxTTL) {
		t.Fatal("a pause-scoped proof also opens the host's other routes")
	}
	if controlproof.VerifyScoped(proofToken, frag, "42bbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", []string{controlproof.ScopePause}, time.Now(), controlProofMaxTTL) {
		t.Fatal("another host accepts it")
	}
	rec = httptest.NewRecorder()
	s.handleGoHost(rec, httptest.NewRequest(http.MethodGet, "/go/host?host="+hid+"&scope=Not.A.Scope", nil))
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("a malformed scope answered %d", rec.Code)
	}
}

func TestControlProofRouteChecksTheAudienceTheServiceNames(t *testing.T) {
	s := newPoolState("default", 8080)
	s.internalAuthenticationKey = proofToken
	proof := mintControlProof(proofToken, "svc-stash-service", controlProofTTL)
	if rec := postProof(t, s, `{"proof":`+strconv.Quote(proof)+`,"audience":"svc-pool-control-service"}`); rec.Code != http.StatusUnauthorized {
		t.Fatalf("another service's proof = %d, want 401", rec.Code)
	}
	// A service that predates audiences names none and is answered for the MAC alone.
	if rec := postProof(t, s, `{"proof":`+strconv.Quote(proof)+`}`); rec.Code != http.StatusOK {
		t.Fatalf("no audience named = %d, want 200", rec.Code)
	}
}
