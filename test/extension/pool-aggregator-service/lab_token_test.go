// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 429c0751-1dca-4667-bb92-9dcf9eb98797

package main

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/pbkdf2"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// The lab-token exchange (POST /api/v1/lab-token): the dashboard shows a
// rotating 6-char lab token; a joining host redeems it here for the
// internal authentication key (Register-LabHost.ps1). These cover the token generator's
// alphabet, the rotation's retention window, the handler's verify /
// grace-window / throttle / self-disable behavior, and the /metrics exposition
// the dashboard tile reads.

// newLabState returns a poolState with an internal authentication key,
// rotation enabled, and a seeded lab token.
func newLabState(tokens ...string) *poolState {
	s := newPoolState("default", 8080)
	s.internalAuthenticationKey = "sekret-internal-auth-key"
	s.labRotate = time.Minute
	for i := len(tokens) - 1; i >= 0; i-- {
		s.view().StoreLabToken(tokens[i], len(tokens), time.Time{})
	}
	return s
}

func postLabToken(s *poolState, remoteAddr, body string) *httptest.ResponseRecorder {
	req := httptest.NewRequest("POST", "/api/v1/lab-token", strings.NewReader(body))
	req.RemoteAddr = remoteAddr
	rec := httptest.NewRecorder()
	s.handleLabToken(rec, req)
	return rec
}

// metricsRequest builds a /metrics request from THIS machine. httptest defaults
// RemoteAddr to 192.0.2.1 (TEST-NET-1), which the handler now refuses: the
// exposition carries the live lab token, so it is served to loopback only.
func metricsRequest() *http.Request {
	r := httptest.NewRequest("GET", "/metrics", nil)
	r.RemoteAddr = "127.0.0.1:54321"
	return r
}

func TestMetricsRefusesARemoteCaller(t *testing.T) {
	// The exposition includes yuruna_pool_lab_token{token="..."} -- the current
	// enrollment credential in plain text. A LAN client that could read it held
	// the key to every gated control in the pool.
	s := newLabState("bqilzj")
	rec := httptest.NewRecorder()
	r := httptest.NewRequest("GET", "/metrics", nil)
	r.RemoteAddr = "192.168.7.99:41000"
	s.handleMetrics(rec, r)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("a LAN caller got %d, want %d -- /metrics must not serve the lab token off-host", rec.Code, http.StatusForbidden)
	}
	if strings.Contains(rec.Body.String(), "lab_token") {
		t.Errorf("the refusal body still leaks the token:\n%s", rec.Body.String())
	}
}

func TestNewLabTokenShape(t *testing.T) {
	for i := 0; i < 32; i++ {
		token, err := newLabToken()
		if err != nil {
			t.Fatalf("newLabToken: %v", err)
		}
		if !labTokenRE.MatchString(token) {
			t.Fatalf("token %q does not match ^[a-z0-9]{6}$", token)
		}
	}
}

func TestRotateLabTokenRetainsGraceWindow(t *testing.T) {
	s := newLabState()
	now := time.Now().UTC()
	var minted []string
	for i := 0; i < labTokenHistoryLimit+2; i++ {
		s.rotateLabToken(now)
		minted = append(minted, s.view().LabTokens()[0])
	}
	tokens := s.view().LabTokens()
	if len(tokens) != labTokenHistoryLimit {
		t.Fatalf("retained %d tokens, want %d", len(tokens), labTokenHistoryLimit)
	}
	if tokens[0] != minted[len(minted)-1] {
		t.Errorf("LabTokens()[0] = %q, want the most recently minted %q", tokens[0], minted[len(minted)-1])
	}
}

// labEnvelope is the sealed exchange response; openLabEnvelope is the Go-side
// twin of Test.HostConfigSync\Unprotect-LabTokenEnvelope, so these tests
// exercise the same seal/open contract the PowerShell client depends on.
type labEnvelope struct {
	Ok         bool   `json:"ok"`
	V          int    `json:"v"`
	Salt       string `json:"salt"`
	Nonce      string `json:"nonce"`
	Ciphertext string `json:"ciphertext"`
	Tag        string `json:"tag"`
}

func openLabEnvelope(t *testing.T, token string, env labEnvelope) (string, error) {
	t.Helper()
	salt, err := base64.StdEncoding.DecodeString(env.Salt)
	if err != nil {
		return "", err
	}
	nonce, err := base64.StdEncoding.DecodeString(env.Nonce)
	if err != nil {
		return "", err
	}
	ct, err := base64.StdEncoding.DecodeString(env.Ciphertext)
	if err != nil {
		return "", err
	}
	tag, err := base64.StdEncoding.DecodeString(env.Tag)
	if err != nil {
		return "", err
	}
	key, err := pbkdf2.Key(sha256.New, token, salt, labEnvelopeIters, 32)
	if err != nil {
		return "", err
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return "", err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return "", err
	}
	plain, err := gcm.Open(nil, nonce, append(ct, tag...), []byte(labEnvelopeLabel))
	if err != nil {
		return "", err
	}
	return string(plain), nil
}

func TestLabTokenExchangeCurrentAndPrevious(t *testing.T) {
	s := newLabState("abc123", "old456", "old789")
	for _, token := range []string{"abc123", "old456", "old789"} {
		rec := postLabToken(s, "10.0.0.7:5555", fmt.Sprintf(`{"labToken":%q}`, token))
		if rec.Code != 200 {
			t.Fatalf("token %q: status = %d, want 200", token, rec.Code)
		}
		var env labEnvelope
		if err := json.Unmarshal(rec.Body.Bytes(), &env); err != nil {
			t.Fatalf("token %q: unmarshal: %v", token, err)
		}
		if !env.Ok || env.V != 1 {
			t.Errorf("token %q: response %+v, want ok with v=1", token, env)
		}
		got, err := openLabEnvelope(t, token, env)
		if err != nil {
			t.Fatalf("token %q: envelope did not open: %v", token, err)
		}
		if got != s.internalAuthenticationKey {
			t.Errorf("token %q: opened %q, want the internal authentication key %q", token, got, s.internalAuthenticationKey)
		}
	}
}

// The seal is what authenticates the ANSWER to an enrolling host that cannot
// verify the aggregator's TLS leaf: an envelope must not open under any token
// other than the one redeemed, or an on-path responder could plant a key.
func TestLabTokenEnvelopeOnlyOpensWithRedeemedToken(t *testing.T) {
	s := newLabState("abc123", "old456")
	rec := postLabToken(s, "10.0.0.7:5555", `{"labToken":"abc123"}`)
	var env labEnvelope
	if err := json.Unmarshal(rec.Body.Bytes(), &env); err != nil {
		t.Fatalf("unmarshal: %v", err)
	}
	if _, err := openLabEnvelope(t, "old456", env); err == nil {
		t.Error("envelope opened under a different retained token")
	}
	if _, err := openLabEnvelope(t, "zzz999", env); err == nil {
		t.Error("envelope opened under an unrelated token")
	}
}

// The response must never expose the internal authentication key. The
// listener uses plain HTTP whenever the proxy has no TLS leaf.
func TestLabTokenExchangeBodyNeverCarriesRawKey(t *testing.T) {
	s := newLabState("abc123")
	rec := postLabToken(s, "10.0.0.7:5555", `{"labToken":"abc123"}`)
	if strings.Contains(rec.Body.String(), s.internalAuthenticationKey) {
		t.Errorf("exchange body carries the raw internal authentication key:\n%s", rec.Body.String())
	}
}

// A pasted token arrives however the operator typed it; surrounding space and
// upper case are normalized rather than refused.
func TestLabTokenExchangeNormalizesInput(t *testing.T) {
	s := newLabState("abc123")
	rec := postLabToken(s, "10.0.0.7:5555", `{"labToken":" ABC123 "}`)
	if rec.Code != 200 {
		t.Errorf("normalized token: status = %d, want 200", rec.Code)
	}
}

func TestLabTokenExchangeRefusesUnknownToken(t *testing.T) {
	s := newLabState("abc123")
	rec := postLabToken(s, "10.0.0.7:5555", `{"labToken":"zzz999"}`)
	if rec.Code != 403 {
		t.Fatalf("wrong token: status = %d, want 403", rec.Code)
	}
	if strings.Contains(rec.Body.String(), s.internalAuthenticationKey) {
		t.Error("refusal body leaks the internal authentication key")
	}
}

func TestLabTokenExchangeRejectsMalformed(t *testing.T) {
	s := newLabState("abc123")
	cases := map[string]string{
		"not json":       `not-json`,
		"wrong shape":    `{"labToken":"toolongcode"}`,
		"empty token":    `{"labToken":""}`,
		"invalid chars":  `{"labToken":"ab!123"}`,
		"uppercase only": `{"labToken":"ABC12"}`,
	}
	for name, body := range cases {
		rec := postLabToken(s, "10.0.0.7:5555", body)
		if rec.Code != 400 {
			t.Errorf("%s: status = %d, want 400", name, rec.Code)
		}
	}
}

func TestLabTokenExchangeSelfDisables(t *testing.T) {
	noRotate := newLabState("abc123")
	noRotate.labRotate = 0
	if rec := postLabToken(noRotate, "10.0.0.7:1", `{"labToken":"abc123"}`); rec.Code != 503 {
		t.Errorf("rotation off: status = %d, want 503", rec.Code)
	}
	noToken := newLabState("abc123")
	noToken.internalAuthenticationKey = ""
	if rec := postLabToken(noToken, "10.0.0.7:1", `{"labToken":"abc123"}`); rec.Code != 503 {
		t.Errorf("no internal authentication key: status = %d, want 503", rec.Code)
	}
}

func TestLabTokenExchangeMethodNotAllowed(t *testing.T) {
	s := newLabState("abc123")
	req := httptest.NewRequest("GET", "/api/v1/lab-token", nil)
	req.RemoteAddr = "10.0.0.7:5555"
	rec := httptest.NewRecorder()
	s.handleLabToken(rec, req)
	if rec.Code != 405 {
		t.Errorf("GET: status = %d, want 405", rec.Code)
	}
}

// Once an IP burns its failed-attempt budget, even the CORRECT token answers
// 429 until the window drains -- the throttle decision precedes verification
// so a guesser gets no oracle after tripping it.
func TestLabTokenExchangeThrottlesPerIP(t *testing.T) {
	s := newLabState("abc123")
	for i := 0; i < labFailLimit; i++ {
		if rec := postLabToken(s, "10.0.0.7:5555", `{"labToken":"zzz999"}`); rec.Code != 403 {
			t.Fatalf("attempt %d: status = %d, want 403", i, rec.Code)
		}
	}
	if rec := postLabToken(s, "10.0.0.7:5555", `{"labToken":"abc123"}`); rec.Code != 429 {
		t.Errorf("throttled correct token: status = %d, want 429", rec.Code)
	}
	// Another address is unaffected: the throttle is per source IP.
	if rec := postLabToken(s, "10.0.0.8:5555", `{"labToken":"abc123"}`); rec.Code != 200 {
		t.Errorf("other IP: status = %d, want 200", rec.Code)
	}
}

// Rotation prunes throttle records that have aged out of the window, so a
// host that mistyped a while ago is not still locked out.
func TestRotateLabTokenPrunesExpiredFails(t *testing.T) {
	s := newLabState("abc123")
	old := time.Now().UTC().Add(-labFailWindow - time.Minute)
	for range 2 {
		s.view().RedeemLabToken("10.0.0.7", "zzz999", old, old.Add(-labFailWindow), labFailLimit, maxLabFailKeys)
	}
	if len(s.view().LabFailures("10.0.0.7")) != 2 {
		t.Fatal("the two failed attempts were not recorded")
	}
	s.rotateLabToken(time.Now().UTC())
	if s.view().LabFailures("10.0.0.7") != nil {
		t.Error("expired throttle records survived rotation")
	}
}

// A single delegated IPv6 prefix offers more addresses than the map could ever
// hold, so per-address buckets there would throttle nothing: v6 callers share a
// /64 bucket while v4 stays per-address.
func TestLabThrottleKeyGroupsIPv6By64(t *testing.T) {
	a := labThrottleKey("2001:db8:1:2:3:4:5:6")
	b := labThrottleKey("2001:db8:1:2:ffff:ffff:ffff:ffff")
	if a != b {
		t.Errorf("addresses in one /64 got different buckets: %q vs %q", a, b)
	}
	if c := labThrottleKey("2001:db8:1:3::1"); c == a {
		t.Error("a different /64 shares the bucket")
	}
	if labThrottleKey("10.0.0.7") != "10.0.0.7" {
		t.Error("IPv4 must stay per-address")
	}
}

// An anonymous caller must not be able to grow the throttle map without bound
// by spraying source addresses.
func TestLabFailsMapIsBounded(t *testing.T) {
	s := newLabState("abc123")
	for i := 0; i < maxLabFailKeys+200; i++ {
		postLabToken(s, fmt.Sprintf("10.%d.%d.%d:5555", i/65536, (i/256)%256, i%256), `{"labToken":"zzz999"}`)
	}
	if n := s.view().LabFailureBuckets(); n > maxLabFailKeys {
		t.Errorf("throttle map holds %d keys, want <= %d", n, maxLabFailKeys)
	}
	// Overflow must fail SAFE: a correct token still redeems.
	if rec := postLabToken(s, "10.99.99.99:5555", `{"labToken":"abc123"}`); rec.Code != 200 {
		t.Errorf("correct token at map capacity: status = %d, want 200", rec.Code)
	}
}

func TestMetricsExposeLabToken(t *testing.T) {
	s := newLabState("abc123")
	rec := httptest.NewRecorder()
	s.handleMetrics(rec, metricsRequest())
	want := `yuruna_pool_lab_token{pool="default",token="abc123"} 1`
	if !strings.Contains(rec.Body.String(), want) {
		t.Errorf("/metrics missing the lab-token gauge.\nwant: %s\ngot:\n%s", want, rec.Body.String())
	}
}

// A disabled exchange exports NO lab-token series: the tile shows "No data"
// instead of a token nobody can redeem.
func TestMetricsOmitLabTokenWhenDisabled(t *testing.T) {
	s := newLabState("abc123")
	s.labRotate = 0
	rec := httptest.NewRecorder()
	s.handleMetrics(rec, metricsRequest())
	if strings.Contains(rec.Body.String(), "yuruna_pool_lab_token") {
		t.Error("/metrics exports a lab-token series while the exchange is disabled")
	}
}
