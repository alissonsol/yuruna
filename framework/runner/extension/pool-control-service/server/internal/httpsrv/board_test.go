// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 42b495ad-3420-4429-b6b3-ab3d405ae1f8

package httpsrv

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"reflect"
	"sort"
	"strconv"
	"strings"
	"testing"
	"time"

	"pool-control-service/internal/configuration"
	"yuruna.com/framework/runner/extension/extension-sdk/labgate"
)

// The board's server side. The properties worth defending are the ones a wrong
// implementation would get subtly wrong: the join is on members[] (not the Loki
// pool label), a silent pool still renders, an empty window is n/a and not 100%,
// a card names only repositories its members actually run, and a dead
// aggregator does not hide the cards.

// boardConfiguration serves a canned Get-PoolConfiguration document and records EVERY write.
// Distinct from handlers_test.go's fakeConfiguration, which keeps only the last call --
// the sweep tests need the full sequence to prove what was and was not written.
type boardConfiguration struct {
	doc    string
	calls  []string
	failOn string
}

func (f *boardConfiguration) res(ok bool, name string) configuration.Result {
	f.calls = append(f.calls, name)
	if f.failOn == name {
		return configuration.Result{OK: false, Error: "boom"}
	}
	return configuration.Result{OK: ok}
}
func (f *boardConfiguration) State(context.Context) configuration.Result {
	return configuration.Result{OK: true, Stdout: f.doc}
}
func (f *boardConfiguration) NewPool(_ context.Context, id, _, _ string) configuration.Result {
	return f.res(true, "NewPool:"+id)
}
func (f *boardConfiguration) RemovePool(context.Context, string, bool) configuration.Result {
	return f.res(true, "RemovePool")
}
func (f *boardConfiguration) SetConfiguredState(context.Context, string, string) configuration.Result {
	return f.res(true, "SetConfiguredState")
}
func (f *boardConfiguration) AddHost(_ context.Context, pool, host string, moveExisting ...bool) configuration.Result {
	if len(moveExisting) > 0 && moveExisting[0] {
		return f.res(true, "MoveHost:"+pool+":"+host)
	}
	return f.res(true, "AddHost:"+pool+":"+host)
}
func (f *boardConfiguration) RemoveHost(_ context.Context, pool, host string, exclude ...bool) configuration.Result {
	if len(exclude) > 0 && exclude[0] {
		return f.res(true, "ExcludeHost:"+host)
	}
	return f.res(true, "RemoveHost:"+pool+":"+host)
}
func (f *boardConfiguration) MoveHostIdentity(_ context.Context, oldID, newID string) configuration.Result {
	return f.res(true, "MoveHostIdentity:"+oldID+":"+newID)
}
func (f *boardConfiguration) SetPoolRepositories(_ context.Context, pool, _, _ string) configuration.Result {
	return f.res(true, "SetPoolRepositories:"+pool)
}
func (f *boardConfiguration) ClearPoolRepositories(_ context.Context, pool string) configuration.Result {
	return f.res(true, "ClearPoolRepositories:"+pool)
}

const configurationTwoPools = `{"ok":true,
 "autoEnrollment":{"enabled":true,"targetPoolID":"default","excluded":["42ex"]},
 "pools":[
  {"poolID":"default","poolGuid":"42d","members":["42aa","42bb"]},
  {"poolID":"lab","poolGuid":"42l","displayName":"Lab pool","members":["42cc"],
   "repositories":{"frameworkUrl":"https://f","projectUrl":"https://p"}},
  {"poolID":"silent","poolGuid":"42s","members":["42zz"]}
 ]}`

// aggStub serves pool-status and pool-stats.
func aggStub(t *testing.T, statusJSON, statsJSON string) *httptest.Server {
	t.Helper()
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasSuffix(r.URL.Path, "/pool-status"):
			_, _ = w.Write([]byte(statusJSON))
		case strings.HasSuffix(r.URL.Path, "/pool-stats"):
			_, _ = w.Write([]byte(statsJSON))
		default:
			http.NotFound(w, r)
		}
	}))
}

func boardPayload(t *testing.T, s *Server, query string) map[string]any {
	t.Helper()
	rec := httptest.NewRecorder()
	s.handleBoard(rec, httptest.NewRequest(http.MethodGet, "/api/board"+query, nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("status %d: %s", rec.Code, rec.Body.String())
	}
	var out map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil {
		t.Fatalf("decode: %v", err)
	}
	return out
}

func cardsByID(t *testing.T, payload map[string]any) map[string]map[string]any {
	t.Helper()
	out := map[string]map[string]any{}
	for _, c := range payload["cards"].([]any) {
		m := c.(map[string]any)
		out[m["poolID"].(string)] = m
	}
	return out
}

func TestBoardJoinsStatsOntoMembers(t *testing.T) {
	// 42aa/42bb are in default, 42cc in lab. 42no belongs to NO pool: its cycles
	// must land in no card at all -- attributing by the Loki `pool` label would
	// have folded it into "default", which is exactly the bug this avoids.
	agg := aggStub(t,
		`{"hosts":[{"hostID":"42aa","control":"ready"},{"hostID":"42bb","control":"ready"},
                    {"hostID":"42cc","control":"ready"},{"hostID":"42no","control":"ready"}]}`,
		`{"range":"24h","hosts":[
            {"hostID":"42aa","passed":10,"failed":0,"degraded":2,"quarantinedGuestCount":4},
            {"hostID":"42bb","passed":5,"failed":5,"degraded":3,"quarantinedGuestCount":3},
            {"hostID":"42cc","passed":99,"failed":1},
            {"hostID":"42no","passed":1000,"failed":1000,"degraded":99,"quarantinedGuestCount":99}]}`)
	defer agg.Close()
	s := New(&boardConfiguration{doc: configurationTwoPools}, Options{AggregatorURL: agg.URL})

	cards := cardsByID(t, boardPayload(t, s, "?range=24h"))

	def := cards["default"]
	if def["degraded"] != float64(5) || def["quarantinedGuestCount"] != float64(7) {
		t.Errorf("member coverage not reported: %v", def)
	}
	if def["total"].(float64) != 20 || def["failed"].(float64) != 5 {
		t.Errorf("default totals = %v/%v, want 20/5 (members only)", def["total"], def["failed"])
	}
	if pct := def["successPct"].(float64); pct < 74.9 || pct > 75.1 {
		t.Errorf("default successPct = %v, want 75", pct)
	}
	lab := cards["lab"]
	if lab["total"].(float64) != 100 {
		t.Errorf("lab total = %v, want 100", lab["total"])
	}
	// The unpooled host's 2000 cycles must appear nowhere.
	for id, c := range cards {
		if c["total"].(float64) >= 2000 {
			t.Errorf("pool %s absorbed the unpooled host's cycles: %v", id, c["total"])
		}
	}
}

func TestBoardSilentPoolStillRenders(t *testing.T) {
	// "silent" has a member the aggregator has never heard from and no Loki
	// rows. It must still render -- that is the pool most worth looking at.
	agg := aggStub(t, `{"hosts":[]}`, `{"range":"24h","hosts":[]}`)
	defer agg.Close()
	s := New(&boardConfiguration{doc: configurationTwoPools}, Options{AggregatorURL: agg.URL})

	cards := cardsByID(t, boardPayload(t, s, ""))
	sil, ok := cards["silent"]
	if !ok {
		t.Fatal("the silent pool vanished from the board")
	}
	if sil["hostsTotal"].(float64) != 1 || sil["hostsReporting"].(float64) != 0 {
		t.Errorf("silent hosts = %v total / %v reporting, want 1/0", sil["hostsTotal"], sil["hostsReporting"])
	}
	// No terminal cycle in range -> null, which the UI renders n/a. NOT 100.
	if sil["successPct"] != nil {
		t.Errorf("successPct = %v, want null (n/a) for a pool with no cycles", sil["successPct"])
	}
}

// accessAggStub reports two lab members to the aggregator and serves each one's
// own registration record: 42cc cannot read the pool's project, 42dd can.
func accessAggStub(t *testing.T) *httptest.Server {
	t.Helper()
	base := ""
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasSuffix(r.URL.Path, "/pool-status"):
			_, _ = w.Write([]byte(`{"hosts":[
                {"hostID":"42cc","control":"ready","baseUrl":"` + base + `/42cc"},
                {"hostID":"42dd","control":"ready","baseUrl":"` + base + `/42dd"}]}`))
		case strings.HasSuffix(r.URL.Path, "/pool-stats"):
			_, _ = w.Write([]byte(`{"range":"24h","hosts":[]}`))
		case r.URL.Path == "/42cc/runtime/host.registration.json":
			_, _ = w.Write([]byte(`{"hostID":"42cc","projectAccess":{"url":"https://example.test/yuruna-project","status":"denied","detail":"repository not found"}}`))
		case r.URL.Path == "/42dd/runtime/host.registration.json":
			_, _ = w.Write([]byte(`{"hostID":"42dd","projectAccess":{"url":"https://example.test/yuruna-project","status":"ok"}}`))
		default:
			http.NotFound(w, r)
		}
	}))
	base = "http://" + srv.Listener.Addr().String()
	srv.Start()
	t.Cleanup(srv.Close)
	return srv
}

// A card names the repositories its members will actually run. A pool with no
// pair, and the auto-enrollment target pool (whose runners ignore a stored
// pair and keep their own), both carry empty URLs, which the board reads as
// "the hosts' own projects". The card and payload key sets are pinned whole:
// a key this test does not name fails it rather than widening the wire
// contract unnoticed.
func TestBoardCardCarriesThePoolRepositories(t *testing.T) {
	const doc = `{"ok":true,
 "autoEnrollment":{"enabled":true,"targetPoolID":"default","excluded":[]},
 "pools":[
  {"poolID":"default","poolGuid":"42d","members":["42aa"],
   "repositories":{"frameworkUrl":"https://example.test/stray-framework","projectUrl":"https://example.test/stray-project"}},
  {"poolID":"lab","poolGuid":"42l","members":["42cc","42dd"],
   "repositories":{"frameworkUrl":"https://example.test/yuruna","projectUrl":"https://example.test/yuruna-project"}},
  {"poolID":"plain","poolGuid":"42p","members":["42ee"]}
 ]}`
	agg := accessAggStub(t)
	s := New(&boardConfiguration{doc: doc}, Options{AggregatorURL: agg.URL})
	payload := boardPayload(t, s, "")

	if got, want := sortedKeys(payload), []string{"cards", "computedAt", "ok", "range", "statsError"}; !reflect.DeepEqual(got, want) {
		t.Errorf("payload keys = %v, want %v", got, want)
	}
	cards := cardsByID(t, payload)
	wantCard := []string{"blocked", "degraded", "displayName", "failed", "frameworkUrl", "hostsReporting", "hostsTotal",
		"passed", "poolGuid", "poolID", "projectUrl", "quarantinedGuestCount", "successPct", "total"}
	for id, card := range cards {
		if got := sortedKeys(card); !reflect.DeepEqual(got, wantCard) {
			t.Errorf("%s card keys = %v, want %v", id, got, wantCard)
		}
	}

	lab := cards["lab"]
	if lab["frameworkUrl"] != "https://example.test/yuruna" || lab["projectUrl"] != "https://example.test/yuruna-project" {
		t.Errorf("lab repositories = %v / %v, want the pool's pair", lab["frameworkUrl"], lab["projectUrl"])
	}
	for _, id := range []string{"default", "plain"} {
		if cards[id]["frameworkUrl"] != "" || cards[id]["projectUrl"] != "" {
			t.Errorf("%s repositories = %v / %v, want both empty", id, cards[id]["frameworkUrl"], cards[id]["projectUrl"])
		}
	}
	// The registration fan-out feeds the access warning: only the member that
	// reported it cannot read the project is flagged.
	blocked, _ := lab["blocked"].([]any)
	if len(blocked) != 1 || blocked[0] != "42cc" {
		t.Errorf("lab blocked = %v, want [42cc]", lab["blocked"])
	}
	if cards["plain"]["blocked"] != nil {
		t.Errorf("plain blocked = %v, want none", cards["plain"]["blocked"])
	}
}

func sortedKeys(m map[string]any) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

func TestBoardSurvivesDeadAggregator(t *testing.T) {
	// Numbers gray out; the cards keep rendering, because which pools exist and
	// what they run come from the configuration store, not the aggregator.
	s := New(&boardConfiguration{doc: configurationTwoPools}, Options{AggregatorURL: "http://127.0.0.1:1"})
	p := boardPayload(t, s, "")
	if p["statsError"].(string) == "" {
		t.Error("a dead aggregator should be reported in statsError")
	}
	if len(p["cards"].([]any)) != 3 {
		t.Errorf("cards = %d, want 3 even with no stats", len(p["cards"].([]any)))
	}
}

func TestBoardRejectsUnknownRange(t *testing.T) {
	s := New(&boardConfiguration{doc: configurationTwoPools}, Options{})
	rec := httptest.NewRecorder()
	s.handleBoard(rec, httptest.NewRequest(http.MethodGet, "/api/board?range=99d", nil))
	if rec.Code != http.StatusBadRequest {
		t.Errorf("status = %d, want 400", rec.Code)
	}
}

// --- REGION: Hosts page
// hostsAggStub answers BOTH hops handleHosts makes: the aggregator's pool-status
// and the registration record each host serves for itself. 42aa's status was
// readable at poll time and 42bb's was not, which is the case that decides where
// a type may come from.
func hostsAggStub(t *testing.T) *httptest.Server {
	t.Helper()
	// Unstarted, because pool-status has to quote this stub's OWN address as each
	// host's baseUrl: the listener exists before Start, so the address is known
	// before the first request can read it.
	base := ""
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasSuffix(r.URL.Path, "/pool-status"):
			_, _ = w.Write([]byte(`{"hosts":[
                {"hostID":"42aa","control":"ready","baseUrl":"` + base + `/42aa","status":{"host":"host.ubuntu.kvm"}},
                {"hostID":"42bb","control":"none","baseUrl":"` + base + `/42bb"}]}`))
		case r.URL.Path == "/42aa/runtime/host.registration.json":
			_, _ = w.Write([]byte(`{"hostname":"syzor202607a","hostPlatform":"host.ubuntu.kvm","projectAccess":{"status":"granted"}}`))
		case r.URL.Path == "/42bb/runtime/host.registration.json":
			_, _ = w.Write([]byte(`{"hostname":"syzor202607b","hostPlatform":"host.windows.hyper-v"}`))
		default:
			http.NotFound(w, r)
		}
	}))
	base = "http://" + srv.Listener.Addr().String()
	srv.Start()
	t.Cleanup(srv.Close)
	return srv
}

// hostsPayload reads /api/hosts through the mux, with or without the bearer, and
// returns the whole answer plus its rows keyed by host ID.
func hostsPayload(t *testing.T, s *Server, bearer string) (map[string]any, map[string]map[string]any) {
	t.Helper()
	req := httptest.NewRequest(http.MethodGet, "/api/hosts", nil)
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	rec := httptest.NewRecorder()
	s.routes().ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /api/hosts = %d: %s", rec.Code, rec.Body.String())
	}
	var out map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil {
		t.Fatalf("decode: %v", err)
	}
	rows := map[string]map[string]any{}
	for _, h := range out["hosts"].([]any) {
		m := h.(map[string]any)
		rows[m["hostID"].(string)] = m
	}
	return out, rows
}

// The hostname is the one field on this open read that the pool itself refuses
// to publish, so it travels only to a request that is through the write gate --
// and the answer says which kind of read it was, or the page could not tell a
// withheld name from a host that has never reported one.
func TestHostsCarryTheHostnameOnlyToAnUnlockedRead(t *testing.T) {
	const internalAuthKey = "shared-internal-auth-key"
	agg := hostsAggStub(t)
	s := New(&boardConfiguration{doc: configurationTwoPools}, Options{AggregatorURL: agg.URL, InternalAuthenticationKey: internalAuthKey})

	openRead, openRows := hostsPayload(t, s, "")
	if openRead["hostnamesVisible"] != false {
		t.Errorf("hostnamesVisible = %v on an uncredentialed read, want false", openRead["hostnamesVisible"])
	}
	if got := openRows["42aa"]["hostname"]; got != "" {
		t.Errorf("hostname = %q on an uncredentialed read, want it withheld", got)
	}
	// Withholding the name must not cost the row the rest of that same record.
	if got := openRows["42aa"]["access"]; got != "granted" {
		t.Errorf("access = %v, want granted even while the hostname is withheld", got)
	}

	unlocked, rows := hostsPayload(t, s, internalAuthKey)
	if unlocked["hostnamesVisible"] != true {
		t.Errorf("hostnamesVisible = %v for an unlocked read, want true", unlocked["hostnamesVisible"])
	}
	if got := rows["42aa"]["hostname"]; got != "syzor202607a" {
		t.Errorf("hostname = %v, want syzor202607a", got)
	}
}

// Type is public -- it names a platform, not a machine -- and reaches the page
// with the "host." prefix already off, from whichever of the two sources could
// answer for that host.
func TestHostsTypeDropsThePrefixAndFallsBackToTheHostsOwnRecord(t *testing.T) {
	agg := hostsAggStub(t)
	s := New(&boardConfiguration{doc: configurationTwoPools}, Options{AggregatorURL: agg.URL})

	_, rows := hostsPayload(t, s, "")
	if got := rows["42aa"]["type"]; got != "ubuntu.kvm" {
		t.Errorf("type = %v from the aggregator's poll, want ubuntu.kvm", got)
	}
	// The aggregator could not read 42bb's status, so its own record is the only
	// thing that names its type -- and a blank column would read as "unknown"
	// for a host that answered perfectly well.
	if got := rows["42bb"]["type"]; got != "windows.hyper-v" {
		t.Errorf("type = %v from the host's own record, want windows.hyper-v", got)
	}
	// A member the aggregator has never heard from has no source for either, and
	// still has to appear: that is the row worth looking at.
	if _, ok := rows["42zz"]; !ok {
		t.Error("a member the aggregator has not seen must still be listed")
	}
}

// --- REGION: Write gate
// The gate's own semantics live in the SDK's labgate suite. What is covered here
// is which of THIS service's routes sit behind it: every route that rewrites pool
// configuration, and nothing else.

func TestReadsAreOpenAndPoolConfigWritesAreNot(t *testing.T) {
	s := New(&boardConfiguration{doc: configurationTwoPools}, Options{InternalAuthenticationKey: "shared-internal-auth-key"})

	// Reads render on a wall display with no credential, matching the
	// aggregator's own pool-status posture.
	for _, path := range []string{"/healthz", "/api/session", "/api/board", "/api/hosts", "/api/state", "/api/diagnostics"} {
		rec := httptest.NewRecorder()
		s.routes().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, path, nil))
		if rec.Code == http.StatusUnauthorized {
			t.Errorf("GET %s = 401; reads are open", path)
		}
	}

	// Every mutation rewrites pool configuration, so every one of them is gated.
	for _, tc := range []struct{ method, path string }{
		{http.MethodPost, "/api/pool"},
		{http.MethodDelete, "/api/pool"},
		{http.MethodPost, "/api/pool/configured-state"},
		{http.MethodPost, "/api/pool/host"},
		{http.MethodDelete, "/api/pool/host"},
		{http.MethodPost, "/api/pool/move-host"},
		{http.MethodPost, "/api/pool/adopt-rekey"},
		{http.MethodPost, "/api/pool/repositories"},
	} {
		rec := httptest.NewRecorder()
		s.routes().ServeHTTP(rec, httptest.NewRequest(tc.method, tc.path, strings.NewReader("{}")))
		if rec.Code != http.StatusUnauthorized {
			t.Errorf("%s %s = %d with no credential, want 401", tc.method, tc.path, rec.Code)
		}
	}
}

func TestTheBearerOpensThePoolConfigWrites(t *testing.T) {
	s := New(&boardConfiguration{doc: configurationTwoPools}, Options{InternalAuthenticationKey: "shared-internal-auth-key"})

	req := httptest.NewRequest(http.MethodPost, "/api/pool/move-host", strings.NewReader("{}"))
	req.Header.Set("Authorization", "Bearer wrong")
	rec := httptest.NewRecorder()
	s.routes().ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Errorf("wrong bearer = %d, want 401", rec.Code)
	}

	req = httptest.NewRequest(http.MethodPost, "/api/pool/move-host", strings.NewReader("{}"))
	req.Header.Set("Authorization", "Bearer shared-internal-auth-key")
	rec = httptest.NewRecorder()
	s.routes().ServeHTTP(rec, req)
	if rec.Code == http.StatusUnauthorized {
		t.Error("the internal authentication key must open a pool-config write")
	}
}

// An operator who reached this UI by clicking it out of the Yuruna hosts
// dashboard arrives holding a control proof in the URL fragment instead of a
// code, and the page spends it on /api/unlock-proof. What is covered here is the
// wiring -- that the route is mounted, takes the proof bound to this service and
// refuses the unbound form, and that its session opens the same writes; the
// proof's own rules (window, ceiling, forgery, who verifies it) live in the SDK.
func TestAControlProofFromTheDashboardOpensThePoolConfigWrites(t *testing.T) {
	const internalAuthKey = "shared-internal-auth-key"
	s := New(&boardConfiguration{doc: configurationTwoPools}, Options{InternalAuthenticationKey: internalAuthKey})

	sign := func(data string) string {
		mac := hmac.New(sha256.New, []byte(internalAuthKey))
		mac.Write([]byte(data))
		return base64.StdEncoding.EncodeToString(mac.Sum(nil))
	}
	unlock := func(proof string) *httptest.ResponseRecorder {
		rec := httptest.NewRecorder()
		s.routes().ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/api/unlock-proof",
			strings.NewReader(`{"proof":`+strconv.Quote(proof)+`}`)))
		return rec
	}
	expiry := strconv.FormatInt(time.Now().Add(15*time.Minute).Unix(), 10)
	if rec := unlock(expiry + "." + sign("yuruna-control|proof|"+expiry)); rec.Code != http.StatusBadRequest || len(rec.Result().Cookies()) != 0 {
		t.Errorf("unlock with an unbound proof = %d with %d cookie(s), want 400 and none", rec.Code, len(rec.Result().Cookies()))
	}
	const audience = "svc-pool-control-service"
	rec := unlock(expiry + "." + audience + "." + sign("yuruna-control|proof|v2|"+audience+"|"+expiry))
	if rec.Code != http.StatusOK {
		t.Fatalf("unlock with a fresh proof bound to this service = %d, want 200", rec.Code)
	}

	req := httptest.NewRequest(http.MethodPost, "/api/pool/move-host", strings.NewReader("{}"))
	for _, c := range rec.Result().Cookies() {
		req.AddCookie(c)
	}
	rec2 := httptest.NewRecorder()
	s.routes().ServeHTTP(rec2, req)
	if rec2.Code == http.StatusUnauthorized {
		t.Error("the proof session must open a pool-config write")
	}
}

// With no aggregator to validate a lab token and no bearer configured, a write
// is refused with a machine-readable reason. It is never allowed through because
// there is no gate to fail: this service rewrites the whole lab's pool configuration.
func TestAnUnconfiguredGateRefusesPoolConfigWrites(t *testing.T) {
	s := New(&boardConfiguration{doc: configurationTwoPools}, Options{})
	rec := httptest.NewRecorder()
	s.routes().ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/api/pool/move-host", strings.NewReader("{}")))
	if rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("write with nothing configured = %d, want 503", rec.Code)
	}
	var body struct {
		Reason string `json:"reason"`
	}
	_ = json.Unmarshal(rec.Body.Bytes(), &body)
	if body.Reason != labgate.ReasonUnconfigured {
		t.Fatalf("reason = %q, want %q", body.Reason, labgate.ReasonUnconfigured)
	}
}

// The session route tells the UI which prompt to render; it must answer without
// a credential, or the prompt could never appear.
func TestSessionReportsTheWaysIn(t *testing.T) {
	s := New(&boardConfiguration{doc: configurationTwoPools}, Options{AggregatorURL: "http://aggregator.invalid", InternalAuthenticationKey: "t"})
	rec := httptest.NewRecorder()
	s.routes().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/api/session", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /api/session = %d", rec.Code)
	}
	var body map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
		t.Fatalf("session body %q: %v", rec.Body.String(), err)
	}
	for _, key := range []string{"labToken", "bearer", "configured"} {
		if body[key] != true {
			t.Errorf("session %s = %v, want true", key, body[key])
		}
	}
	if body["authed"] != false || body["mutationsOpen"] != false {
		t.Errorf("a request with no credential reported authed: %+v", body)
	}
}

// --- REGION: Auto-enrollment sweep
func TestSweepOnlyEnrollsReadyUnpooledHosts(t *testing.T) {
	agg := aggStub(t, `{"hosts":[
        {"hostID":"42aa","control":"ready"},
        {"hostID":"42new","control":"ready"},
        {"hostID":"42ex","control":"ready"},
        {"hostID":"42skew","control":"skew"},
        {"hostID":"42mis","control":"mismatch"},
        {"hostID":"42none","control":"none"},
        {"hostID":"42blank"}]}`, `{}`)
	defer agg.Close()
	f := &boardConfiguration{doc: configurationTwoPools}
	s := New(f, Options{AggregatorURL: agg.URL})

	s.sweepOnce(context.Background())

	var added []string
	for _, c := range f.calls {
		if strings.HasPrefix(c, "AddHost:") {
			added = append(added, c)
		}
	}
	if len(added) != 1 || added[0] != "AddHost:default:42new" {
		// 42aa is already pooled; 42ex is excluded; skew/mismatch/none/absent
		// are not ready. Only 42new qualifies.
		t.Errorf("added = %v, want exactly [AddHost:default:42new]", added)
	}
}

func TestSweepDoesNothingWhenNoCandidates(t *testing.T) {
	agg := aggStub(t, `{"hosts":[{"hostID":"42aa","control":"ready"}]}`, `{}`)
	defer agg.Close()
	f := &boardConfiguration{doc: configurationTwoPools}
	s := New(f, Options{AggregatorURL: agg.URL})
	s.sweepOnce(context.Background())
	for _, c := range f.calls {
		if strings.HasPrefix(c, "AddHost") || strings.HasPrefix(c, "NewPool") {
			t.Errorf("sweep wrote configuration with nothing to do: %v", f.calls)
		}
	}
}

func TestSweepInertWhenNotOptedIn(t *testing.T) {
	// enabled:false must make the sweep a complete no-op even with candidates.
	doc := strings.Replace(configurationTwoPools, `"enabled":true`, `"enabled":false`, 1)
	agg := aggStub(t, `{"hosts":[{"hostID":"42new","control":"ready"}]}`, `{}`)
	defer agg.Close()
	f := &boardConfiguration{doc: doc}
	s := New(f, Options{AggregatorURL: agg.URL})
	s.sweepOnce(context.Background())
	if len(f.calls) != 0 {
		t.Errorf("sweep acted while disabled: %v", f.calls)
	}
}

func TestSweepSkipsTickWhenAggregatorDown(t *testing.T) {
	f := &boardConfiguration{doc: configurationTwoPools}
	s := New(f, Options{AggregatorURL: "http://127.0.0.1:1"})
	s.sweepOnce(context.Background())
	if len(f.calls) != 0 {
		t.Errorf("sweep wrote configuration despite an unreachable aggregator: %v", f.calls)
	}
}

func TestMoveToNonePersistsExclusionEvenWhenAlreadyUnpooled(t *testing.T) {
	for _, host := range []string{"42cc", "42aa", "42unpooled"} {
		for _, fail := range []bool{false, true} {
			f := &boardConfiguration{doc: configurationTwoPools}
			if fail {
				f.failOn = "ExcludeHost:" + host
			}
			s := New(f, Options{})
			w := httptest.NewRecorder()
			s.handleMoveHost(w, httptest.NewRequest(http.MethodPost, "/api/pool/move-host", strings.NewReader(`{"hostID":"`+host+`","poolID":""}`)))
			want := http.StatusOK
			if fail {
				want = http.StatusInternalServerError
			}
			if w.Code != want {
				t.Fatalf("host=%s fail=%t code=%d body=%s", host, fail, w.Code, w.Body.String())
			}
			if len(f.calls) != 1 || f.calls[0] != "ExcludeHost:"+host {
				t.Fatalf("membership and exclusion must share one write: %v", f.calls)
			}
		}
	}
}

func TestMoveHostUsesOnePublicationEvenWhenAddFails(t *testing.T) {
	for _, fail := range []bool{false, true} {
		f := &boardConfiguration{doc: configurationTwoPools}
		if fail {
			f.failOn = "MoveHost:target:42aa"
		}
		s := New(f, Options{})
		w := httptest.NewRecorder()
		s.handleMoveHost(w, httptest.NewRequest(http.MethodPost, "/api/pool/move-host", strings.NewReader(`{"hostID":"42aa","poolID":"target"}`)))
		if len(f.calls) != 1 || f.calls[0] != "MoveHost:target:42aa" {
			t.Fatalf("move published a separate removal: %v", f.calls)
		}
		want := http.StatusOK
		if fail {
			want = http.StatusInternalServerError
		}
		if w.Code != want {
			t.Fatalf("fail=%t reply %d", fail, w.Code)
		}
	}
}
