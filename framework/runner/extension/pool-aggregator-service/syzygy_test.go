// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 42c7a3e1-5b9d-4f26-8e0a-3d1f6b2c9e47

package main

import (
	"encoding/json"
	"fmt"
	"maps"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"yuruna.com/framework/runner/extension/pool-aggregator-service/internal/poll"
)

// The Syzygy builds the lab's service VMs and registers them, but it is not a
// pool host: these tests pin that its registration reaches the extension merge
// while the machine itself reaches no host list, metric, scrape document or
// pool gate.

const (
	syzygyTestHostID = "42c0ffee00000000000000000000beef"
	syzygyTestOther  = "42deadbeef0000000000000000000001"
)

func syzygyIdentityJSON(service, hostID string) string {
	return fmt.Sprintf(`{"schemaVersion":1,"service":%q,"hostID":%q,"hostPlatform":"host.ubuntu.kvm","hostname":"builder","version":"2026.12.18"}`, service, hostID)
}

// syzygyTestServer answers /syzygy.json with identity and the registration
// with registration; every other path is 404, as on a Syzygy service.
func syzygyTestServer(t *testing.T, identity, registration string) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/syzygy.json":
			_, _ = w.Write([]byte(identity))
		case "/runtime/host.registration.json":
			_, _ = w.Write([]byte(registration))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(srv.Close)
	return srv
}

// writeHostEnv writes a host.env naming the server's address and expected
// host ID ("" leaves YURUNA_HOST_ID out) and returns its path.
func writeHostEnv(t *testing.T, srv *httptest.Server, hostID string) string {
	t.Helper()
	u, err := url.Parse(srv.URL)
	if err != nil {
		t.Fatalf("parse %q: %v", srv.URL, err)
	}
	text := "# written by the proxy build\nYURUNA_SYZYGY_SERVICE_IP='" + u.Hostname() + "'\nYURUNA_SYZYGY_SERVICE_PORT=\"" + u.Port() + "\"\n"
	if hostID != "" {
		text += "YURUNA_HOST_ID=" + hostID + "\n"
	}
	path := filepath.Join(t.TempDir(), "host.env")
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatalf("write host.env: %v", err)
	}
	return path
}

// syzygyPoll runs one poll with no squid log, no Loki and no host in view, so
// whatever the view holds afterwards came from the Syzygy read.
func syzygyPoll(t *testing.T, s *poolState, now time.Time) {
	t.Helper()
	s.pollOnce(&http.Client{Timeout: 2 * time.Second}, filepath.Join(t.TempDir(), "no-such-squid.log"), "", now)
}

func TestParseHostEnv(t *testing.T) {
	env := poll.ParseHostEnv(strings.Join([]string{
		"# comment",
		"",
		"YURUNA_HOST_ID=42aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
		"  YURUNA_SYZYGY_SERVICE_IP = '192.0.2.10'  ",
		`YURUNA_SYZYGY_SERVICE_PORT="8081"`,
		`YURUNA_MIXED='unbalanced"`,
		"OTHER_KEY=ignored",
		"YURUNA_NO_EQUALS",
	}, "\n"))
	want := map[string]string{
		"YURUNA_HOST_ID":             "42aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
		"YURUNA_SYZYGY_SERVICE_IP":   "192.0.2.10",
		"YURUNA_SYZYGY_SERVICE_PORT": "8081",
		"YURUNA_MIXED":               `'unbalanced"`,
	}
	if len(env) != len(want) {
		t.Fatalf("parsed %v, want %v", env, want)
	}
	for k, v := range want {
		if env[k] != v {
			t.Errorf("%s = %q, want %q", k, env[k], v)
		}
	}
}

func TestReadSyzygyHostEnv(t *testing.T) {
	dir := t.TempDir()
	write := func(text string) string {
		path := filepath.Join(dir, "host.env")
		if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
			t.Fatalf("write: %v", err)
		}
		return path
	}

	if _, ok, err := poll.ReadSyzygyHostEnv(filepath.Join(dir, "missing.env")); ok || err != nil {
		t.Fatalf("a missing file must read as not configured, got ok=%v err=%v", ok, err)
	}
	if _, ok, err := poll.ReadSyzygyHostEnv(write("YURUNA_HOST_ID=" + syzygyTestHostID + "\nYURUNA_SYZYGY_SERVICE_PORT=8081\n")); ok || err != nil {
		t.Fatalf("a file without the IP must read as not configured, got ok=%v err=%v", ok, err)
	}

	addr, ok, err := poll.ReadSyzygyHostEnv(write("YURUNA_SYZYGY_SERVICE_IP=\"192.0.2.10\"\nYURUNA_HOST_ID='" + strings.ToUpper(syzygyTestHostID) + "'\n"))
	if err != nil || !ok {
		t.Fatalf("a valid address must be configured, got ok=%v err=%v", ok, err)
	}
	if addr.IP != "192.0.2.10" || addr.Port != poll.DefaultSyzygyServicePort || addr.HostID != syzygyTestHostID {
		t.Fatalf("address = %+v, want 192.0.2.10:%d host %s", addr, poll.DefaultSyzygyServicePort, syzygyTestHostID)
	}
	if got := addr.BaseURL(); got != "http://192.0.2.10:8081" {
		t.Fatalf("base URL = %q", got)
	}

	for _, bad := range []string{
		"YURUNA_SYZYGY_SERVICE_IP=192.0.2\n",
		"YURUNA_SYZYGY_SERVICE_IP=::1\n",
		"YURUNA_SYZYGY_SERVICE_IP=300.1.1.1\n",
		"YURUNA_SYZYGY_SERVICE_IP=builder.lan\n",
		"YURUNA_SYZYGY_SERVICE_IP=192.0.2.10\nYURUNA_SYZYGY_SERVICE_PORT=0\n",
		"YURUNA_SYZYGY_SERVICE_IP=192.0.2.10\nYURUNA_SYZYGY_SERVICE_PORT=65536\n",
		"YURUNA_SYZYGY_SERVICE_IP=192.0.2.10\nYURUNA_SYZYGY_SERVICE_PORT=http\n",
		"YURUNA_SYZYGY_SERVICE_IP=192.0.2.10\nYURUNA_HOST_ID=not-a-host-id\n",
	} {
		if _, ok, err := poll.ReadSyzygyHostEnv(write(bad)); ok || err == nil {
			t.Errorf("%q must be refused with a reason, got ok=%v err=%v", bad, ok, err)
		}
	}
}

func TestSyzygyPollReadsIdentityAndRegistration(t *testing.T) {
	srv := syzygyTestServer(t, syzygyIdentityJSON("yuruna-syzygy-service", syzygyTestHostID),
		`{"poolID":"ignored","activeExtensions":["pool-control-service"],"extensionTargets":{"pool-control-service":"http://127.0.0.1:1"}}`)
	s := newPoolState("default", defaultHostServicePort)
	s.syzygyHostEnv = writeHostEnv(t, srv, syzygyTestHostID)
	now := time.Now().UTC().Truncate(time.Second)
	syzygyPoll(t, s, now)

	sv := s.view().Syzygy
	if !sv.Configured || !sv.Reachable || sv.LastError != "" {
		t.Fatalf("a valid Syzygy must read configured and reachable, got %+v", sv)
	}
	if sv.HostID != syzygyTestHostID || sv.HostPlatform != "host.ubuntu.kvm" || sv.Version != "2026.12.18" {
		t.Fatalf("identity = %+v", sv)
	}
	if sv.BaseURL != srv.URL || sv.ConfiguredBaseURL != srv.URL || sv.LastSeenUnixMs != now.UnixMilli() {
		t.Fatalf("baseUrl %q lastSeen %d, want %q %d", sv.BaseURL, sv.LastSeenUnixMs, srv.URL, now.UnixMilli())
	}
	if len(sv.ActiveExtensions) != 1 || sv.ActiveExtensions[0] != poolControlServiceArea || sv.ExtensionTargets[poolControlServiceArea] != "http://127.0.0.1:1" {
		t.Fatalf("registration = %v %v", sv.ActiveExtensions, sv.ExtensionTargets)
	}

	rec := httptest.NewRecorder()
	s.handleSyzygy(rec, httptest.NewRequest(http.MethodGet, routeSyzygy, nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d", rec.Code)
	}
	if got := rec.Header().Get("Content-Type"); got != "application/json; charset=utf-8" {
		t.Errorf("Content-Type = %q", got)
	}
	if got := rec.Header().Get("Cache-Control"); got != "no-store" {
		t.Errorf("Cache-Control = %q", got)
	}
	assertKeys(t, "syzygy", rec.Body.Bytes(), "configured", "reachable", "hostID", "hostPlatform", "version",
		"baseUrl", "configuredBaseUrl", "lastSeenUtc", "lastError", "activeExtensions", "extensionTargets")
	if strings.Contains(rec.Body.String(), "builder") {
		t.Errorf("the open Syzygy view disclosed the hostname: %s", rec.Body.String())
	}
	var out struct {
		Configured, Reachable bool
		HostID                string `json:"hostID"`
		BaseURL               string `json:"baseUrl"`
		LastSeenUTC           string `json:"lastSeenUtc"`
		ExtensionTargets      map[string]string
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil {
		t.Fatalf("decode: %v", err)
	}
	if !out.Configured || !out.Reachable || out.HostID != syzygyTestHostID || out.BaseURL != srv.URL ||
		out.LastSeenUTC != now.Format(time.RFC3339) || out.ExtensionTargets[poolControlServiceArea] != "http://127.0.0.1:1" {
		t.Fatalf("/api/v1/syzygy = %s", rec.Body.String())
	}
}

func TestSyzygyNASOnlyReportsCurrentPublicFields(t *testing.T) {
	identity := syzygyIdentityJSON("yuruna-syzygy-service", syzygyTestHostID)
	want := map[string]string{
		"poolParentDirectory": "//nas/pool", "poolAccount": "pool-user",
		"stashParentDirectory": "//nas/stash", "stashAccount": "stash-user",
		"imagesParentDirectory": "//nas/images", "imagesAccount": "images-user",
	}
	input := maps.Clone(want)
	input["password"] = "must-not-pass"
	nas, err := json.Marshal(input)
	if err != nil {
		t.Fatal(err)
	}
	withNAS := strings.TrimSuffix(identity, "}") + `,"nas":` + string(nas) + "}"
	srv := syzygyTestServer(t, withNAS, "{}")
	s := newPoolState("default", defaultHostServicePort)
	s.syzygyHostEnv = writeHostEnv(t, srv, syzygyTestHostID)
	now := time.Now()
	read := func(reachable bool) map[string]string {
		t.Helper()
		syzygyPoll(t, s, now)
		now = now.Add(time.Minute)
		rec := httptest.NewRecorder()
		s.handleSyzygy(rec, httptest.NewRequest(http.MethodGet, routeSyzygy, nil))
		var out struct {
			Configured, Reachable bool
			NAS                   map[string]string `json:"nas"`
		}
		if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil {
			t.Fatal(err)
		}
		if rec.Code != http.StatusOK || !out.Configured || out.Reachable != reachable || strings.Contains(rec.Body.String(), "must-not-pass") {
			t.Fatalf("unexpected Syzygy response: %d %s", rec.Code, rec.Body.String())
		}
		keys := []string{"configured", "reachable", "hostID", "hostPlatform", "version",
			"baseUrl", "configuredBaseUrl", "lastSeenUtc", "lastError", "activeExtensions", "extensionTargets"}
		if out.NAS != nil {
			keys = append(keys, "nas")
		}
		assertKeys(t, "syzygy", rec.Body.Bytes(), keys...)
		return out.NAS
	}
	if got := read(true); !maps.Equal(got, want) {
		t.Fatalf("nas = %v, want only %v", got, want)
	}
	srv.Close()
	if got := read(false); got != nil {
		t.Fatalf("an unreachable builder left stale NAS settings: %v", got)
	}
	s.syzygyHostEnv = writeHostEnv(t, syzygyTestServer(t, withNAS, "{}"), syzygyTestHostID)
	if got := read(true); !maps.Equal(got, want) {
		t.Fatalf("nas after recovery = %v, want %v", got, want)
	}
	s.syzygyHostEnv = writeHostEnv(t, syzygyTestServer(t, identity, "{}"), syzygyTestHostID)
	if got := read(true); got != nil {
		t.Fatalf("a builder that stopped publishing NAS settings left old values: %v", got)
	}
	malformed := strings.TrimSuffix(identity, "}") + `,"nas":{"poolAccount":"stale","stashAccount":{"password":"must-not-pass"}}}`
	s.syzygyHostEnv = writeHostEnv(t, syzygyTestServer(t, malformed, "{}"), syzygyTestHostID)
	if got := read(false); got != nil {
		t.Fatalf("a malformed answer published partial NAS settings: %v", got)
	}
}

func TestSyzygyPollRefusesAWrongAnswer(t *testing.T) {
	reg := `{"activeExtensions":["stash-service"]}`
	cases := []struct {
		name     string
		identity string
		expect   string
		wantErr  string
	}{
		{"a host service", `{"hostID":"` + syzygyTestHostID + `","host":"host.ubuntu.kvm"}`, "", "names service"},
		{"another service", syzygyIdentityJSON("yuruna-host-service", syzygyTestHostID), "", "names service"},
		{"a dashed hostID", syzygyIdentityJSON("yuruna-syzygy-service", dashedHostID(syzygyTestHostID)), "", "not 32 lowercase hex"},
		{"an uppercase hostID", syzygyIdentityJSON("yuruna-syzygy-service", strings.ToUpper(syzygyTestHostID)), "", "not 32 lowercase hex"},
		{"another machine", syzygyIdentityJSON("yuruna-syzygy-service", syzygyTestOther), syzygyTestHostID, "is not YURUNA_HOST_ID"},
		{"not JSON", "<html>", "", "parse"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			srv := syzygyTestServer(t, tc.identity, reg)
			s := newPoolState("default", defaultHostServicePort)
			s.syzygyHostEnv = writeHostEnv(t, srv, tc.expect)
			syzygyPoll(t, s, time.Now())
			sv := s.view().Syzygy
			if !sv.Configured || sv.Reachable || sv.HostID != "" || len(sv.ActiveExtensions) != 0 {
				t.Fatalf("a wrong answer must not be accepted, got %+v", sv)
			}
			if !strings.Contains(sv.LastError, tc.wantErr) {
				t.Fatalf("lastError = %q, want it to mention %q", sv.LastError, tc.wantErr)
			}
		})
	}
}

// An unanswered poll keeps what the last confirmed one read, as a host row
// does, until the host TTL passes; an unconfigured host.env clears it.
func TestSyzygyUnreachableKeepsTheLastReadingUntilTheTTL(t *testing.T) {
	srv := syzygyTestServer(t, syzygyIdentityJSON("yuruna-syzygy-service", syzygyTestHostID),
		`{"activeExtensions":["stash-service"],"extensionTargets":{"stash-service":"http://127.0.0.1:1"}}`)
	s := newPoolState("default", defaultHostServicePort)
	s.syzygyHostEnv = writeHostEnv(t, srv, "")
	now := time.Now()
	syzygyPoll(t, s, now)
	if !s.view().Syzygy.Reachable {
		t.Fatalf("first poll must reach the Syzygy: %+v", s.view().Syzygy)
	}

	srv.Close()
	syzygyPoll(t, s, now.Add(time.Minute))
	sv := s.view().Syzygy
	if sv.Reachable || sv.LastError == "" || !sv.Configured {
		t.Fatalf("a closed Syzygy must read unreachable with a reason, got %+v", sv)
	}
	if sv.HostID != syzygyTestHostID || sv.ExtensionTargets[stashArea] == "" || sv.LastSeenUnixMs != now.UnixMilli() {
		t.Fatalf("the last confirmed reading must survive a miss, got %+v", sv)
	}

	syzygyPoll(t, s, now.Add(s.hostTtl+time.Minute))
	if sv := s.view().Syzygy; sv.HostID != "" || len(sv.ExtensionTargets) != 0 || sv.LastSeenUnixMs != 0 || !sv.Configured {
		t.Fatalf("a reading older than the host TTL must be dropped, got %+v", sv)
	}

	if err := os.Remove(s.syzygyHostEnv); err != nil {
		t.Fatalf("remove host.env: %v", err)
	}
	syzygyPoll(t, s, now.Add(s.hostTtl+2*time.Minute))
	if sv := s.view().Syzygy; sv.Configured || sv.BaseURL != "" || sv.LastError != "" {
		t.Fatalf("a missing host.env must read as not configured, got %+v", sv)
	}
	rec := httptest.NewRecorder()
	s.handleSyzygy(rec, httptest.NewRequest(http.MethodGet, routeSyzygy, nil))
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"configured":false`) ||
		!strings.Contains(rec.Body.String(), `"activeExtensions":[]`) || !strings.Contains(rec.Body.String(), `"extensionTargets":{}`) {
		t.Fatalf("/api/v1/syzygy unconfigured = %d %s", rec.Code, rec.Body.String())
	}
}

// A service-only Syzygy belongs outside Hosts so its registration cannot
// add a stopped runner to the dashboard or the pool totals.
func TestSyzygyIsNeverAPoolHost(t *testing.T) {
	srv := syzygyTestServer(t, syzygyIdentityJSON("yuruna-syzygy-service", syzygyTestHostID),
		`{"activeExtensions":["stash-service"],"extensionTargets":{"stash-service":"http://127.0.0.1:1"}}`)
	s := newPoolState("default", defaultHostServicePort)
	s.syzygyHostEnv = writeHostEnv(t, srv, syzygyTestHostID)
	syzygyPoll(t, s, time.Now())
	if !s.view().Syzygy.Reachable {
		t.Fatalf("the Syzygy must be read: %+v", s.view().Syzygy)
	}
	if n := len(s.view().Hosts); n != 0 {
		t.Fatalf("the Syzygy must not enter Hosts, found %d rows", n)
	}

	rec := httptest.NewRecorder()
	s.handlePoolStatus(rec, httptest.NewRequest(http.MethodGet, routePoolStatus, nil))
	var status struct {
		Hosts []json.RawMessage `json:"hosts"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &status); err != nil || len(status.Hosts) != 0 {
		t.Fatalf("pool-status hosts = %s (err %v), want none", rec.Body.String(), err)
	}

	rec = httptest.NewRecorder()
	s.handlePrometheusTargets(rec, httptest.NewRequest(http.MethodGet, routePromTargets, nil))
	if strings.Contains(rec.Body.String(), syzygyTestHostID) {
		t.Fatalf("the Syzygy must not be a scrape target: %s", rec.Body.String())
	}

	rec = httptest.NewRecorder()
	s.handleMetricsBody(rec)
	body := rec.Body.String()
	if !strings.Contains(body, "yuruna_pool_hosts_total 0\n") {
		t.Errorf("yuruna_pool_hosts_total must stay 0 with only a Syzygy:\n%s", body)
	}
	// A Syzygy that runs no test runner is no pool host: only the rows of the
	// service VMs it registered name its Host ID, because each of those is a
	// machine at its own address.
	for line := range strings.SplitSeq(body, "\n") {
		if strings.Contains(line, syzygyTestHostID) && !strings.HasPrefix(line, "#") &&
			!strings.HasPrefix(line, "yuruna_pool_host_extension") && !strings.HasPrefix(line, "yuruna_pool_extension_unreachable{") {
			t.Errorf("a host series names the Syzygy: %s", line)
		}
	}

	rec = httptest.NewRecorder()
	s.handlePoolHealth(rec, httptest.NewRequest(http.MethodGet, routePoolHealth, nil))
	var health struct {
		MembersTotal int `json:"membersTotal"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &health); err != nil || health.MembersTotal != 0 {
		t.Fatalf("the pool gate must count no member, got %s (err %v)", rec.Body.String(), err)
	}
}

// A Syzygy host that also runs the test runner answers on its host service
// like any other host, so it is a pool host under the same Host ID it
// answers with as the Syzygy.
func TestSyzygyRunningTheRunnerIsAPoolHost(t *testing.T) {
	s := newPoolState("default", defaultHostServicePort)
	now := time.Now()
	v := s.view()
	v.Syzygy.Configured, v.Syzygy.Reachable, v.Syzygy.HostID = true, true, syzygyTestHostID
	v.Syzygy.BaseURL = "http://192.0.2.10:8081"
	v.Syzygy.LastSeenUnixMs = now.UnixMilli()
	v.Hosts[syzygyTestHostID] = &hostView{
		HostID: syzygyTestHostID, BaseURL: "http://192.0.2.10:8080", CurrentIP: "192.0.2.10",
		Reachable: true, LastSeenUnixMs: now.UnixMilli(),
	}

	rec := httptest.NewRecorder()
	s.handlePoolStatus(rec, httptest.NewRequest(http.MethodGet, routePoolStatus, nil))
	var status struct {
		Hosts []struct {
			HostID string `json:"hostID"`
		} `json:"hosts"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &status); err != nil || len(status.Hosts) != 1 || status.Hosts[0].HostID != syzygyTestHostID {
		t.Fatalf("pool-status = %s (err %v), want the Syzygy's runner as its one host", rec.Body.String(), err)
	}

	rec = httptest.NewRecorder()
	s.handleMetricsBody(rec)
	body := rec.Body.String()
	if !strings.Contains(body, "yuruna_pool_hosts_total 1\n") {
		t.Errorf("yuruna_pool_hosts_total must count the Syzygy's runner:\n%s", body)
	}
	if !strings.Contains(body, `yuruna_pool_host_info{pool="default",poolGuid=`) || !strings.Contains(body, `hostID="`+syzygyTestHostID+`"`) {
		t.Errorf("the Pool hosts row for the Syzygy's runner is missing:\n%s", body)
	}
}

// The services the Syzygy builds stay resolvable through its registration
// alone: no host and no announce names the area.
func TestExtensionHostsResolvesAnAreaOnlyTheSyzygyRegisters(t *testing.T) {
	s := newPoolState("default", defaultHostServicePort)
	now := time.Now()
	const target = "http://192.0.2.7"
	v := s.view()
	v.Syzygy.Configured, v.Syzygy.Reachable, v.Syzygy.HostID = true, true, syzygyTestHostID
	v.Syzygy.LastSeenUnixMs = now.UnixMilli()
	v.Syzygy.ActiveExtensions = []string{poolControlServiceArea}
	v.Syzygy.ExtensionTargets = map[string]string{poolControlServiceArea: target}
	seedExtensionHealth(s, syzygyTestHostID, poolControlServiceArea, target)

	rec := httptest.NewRecorder()
	s.handleExtensionHosts(rec, httptest.NewRequest(http.MethodGet, routeExtensionHosts+"?area="+poolControlServiceArea, nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d %s", rec.Code, rec.Body.String())
	}
	var entry extensionHostEntry
	if err := json.Unmarshal(rec.Body.Bytes(), &entry); err != nil {
		t.Fatalf("decode: %v", err)
	}
	if entry.HostID != syzygyTestHostID || entry.Target != target || entry.Host != "192.0.2.7" ||
		entry.Source != extSourceRegistration || entry.LastSeenUnixMs != now.UnixMilli() {
		t.Fatalf("entry = %+v", entry)
	}

	// The same merge answers the dashboard's /go/stash link for that service.
	rec = httptest.NewRecorder()
	s.handleGoStash(rec, httptest.NewRequest(http.MethodGet, "/go/stash?host="+syzygyTestHostID+"&area="+poolControlServiceArea, nil))
	if loc := rec.Header().Get("Location"); rec.Code != http.StatusFound || !strings.HasPrefix(loc, target) {
		t.Fatalf("/go/stash = %d %q, want a redirect to %s", rec.Code, loc, target)
	}

	// The service VM is a machine of its own, so the Extension hosts panel
	// lists it under the Host ID that built it, at the VM's own address.
	rec = httptest.NewRecorder()
	s.handleMetricsBody(rec)
	want := `yuruna_pool_host_extension{pool="default",hostID="` + syzygyTestHostID + `",hostIdDashed="` + dashedHostID(syzygyTestHostID) +
		`",area="` + poolControlServiceArea + `",address="192.0.2.7",baseUrl="",target="` + target + `"`
	if body := rec.Body.String(); !strings.Contains(body, want) {
		t.Fatalf("the metrics do not list the Syzygy's service VM.\nwant: %s\ngot:\n%s", want, body)
	}
}

// The route is registered through its constant, and the host service port
// flag carries its current name only.
func TestSyzygyRouteAndHostServicePortFlag(t *testing.T) {
	if routeSyzygy != "/api/v1/syzygy" {
		t.Fatalf("routeSyzygy = %q", routeSyzygy)
	}
	src, err := os.ReadFile("main.go")
	if err != nil {
		t.Fatalf("read main.go: %v", err)
	}
	body := string(src)
	for _, want := range []string{"mux.HandleFunc(routeSyzygy,", `flag.Int("host-service-port",`, `flag.String("syzygy-host-env", defaultSyzygyHostEnv,`} {
		if !strings.Contains(body, want) {
			t.Errorf("main.go lacks %s", want)
		}
	}
	if strings.Contains(body, `"status-port"`) {
		t.Error("main.go still defines the retired -status-port flag")
	}
	if defaultSyzygyHostEnv != "/etc/yuruna/host.env" || strconv.Itoa(poll.DefaultSyzygyServicePort) != "8081" {
		t.Fatalf("defaults = %q %d", defaultSyzygyHostEnv, poll.DefaultSyzygyServicePort)
	}
}

// movedSyzygySetup serves identity on a loopback port, names a different
// loopback address on that same port in host.env, and lists the server's
// address in a fresh squid log, so the configured read fails and the server is
// reachable only as a discovery candidate. It returns the collector, the squid
// log, the server and a count of its /syzygy.json requests.
func movedSyzygySetup(t *testing.T, identity, expectHostID string, now time.Time) (*poolState, string, *httptest.Server, *atomic.Int32) {
	t.Helper()
	var asked atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/syzygy.json":
			asked.Add(1)
			_, _ = w.Write([]byte(identity))
		case "/runtime/host.registration.json":
			_, _ = w.Write([]byte(`{"activeExtensions":["stash-service"],"extensionTargets":{"stash-service":"http://127.0.0.1:1"}}`))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(srv.Close)
	u, err := url.Parse(srv.URL)
	if err != nil {
		t.Fatalf("parse %q: %v", srv.URL, err)
	}
	dir := t.TempDir()
	// 127.0.0.2 is loopback but not the server's listener, so the configured
	// read is refused at once instead of waiting out a probe timeout.
	text := "YURUNA_SYZYGY_SERVICE_IP=127.0.0.2\nYURUNA_SYZYGY_SERVICE_PORT=" + u.Port() + "\n"
	if expectHostID != "" {
		text += "YURUNA_HOST_ID=" + expectHostID + "\n"
	}
	env := filepath.Join(dir, "host.env")
	squid := filepath.Join(dir, "access.log")
	line := fmt.Sprintf("%d.000      5 %s TCP_MISS/200 512 GET http://archive.example/ - HIER_DIRECT/192.0.2.1 -\n", now.Unix(), u.Hostname())
	if err := os.WriteFile(env, []byte(text), 0o600); err != nil {
		t.Fatalf("write host.env: %v", err)
	}
	if err := os.WriteFile(squid, []byte(line), 0o600); err != nil {
		t.Fatalf("write squid log: %v", err)
	}
	// Port 1 keeps the host probe of the same candidate from finding anything.
	s := newPoolState("default", 1)
	s.syzygyHostEnv = env
	return s, squid, srv, &asked
}

func TestSyzygyFoundAtACandidateAfterItMoved(t *testing.T) {
	now := time.Now().UTC().Truncate(time.Second)
	s, squid, srv, asked := movedSyzygySetup(t, syzygyIdentityJSON("yuruna-syzygy-service", syzygyTestHostID), syzygyTestHostID, now)
	s.pollOnce(&http.Client{Timeout: 2 * time.Second}, squid, "", now)

	u, _ := url.Parse(srv.URL)
	configured := "http://127.0.0.2:" + u.Port()
	sv := s.view().Syzygy
	if !sv.Configured || !sv.Reachable || sv.LastError != "" || sv.HostID != syzygyTestHostID {
		t.Fatalf("a moved Syzygy at a candidate must be found, got %+v", sv)
	}
	if sv.BaseURL != srv.URL || sv.ConfiguredBaseURL != configured {
		t.Fatalf("baseUrl %q configuredBaseUrl %q, want %q and %q", sv.BaseURL, sv.ConfiguredBaseURL, srv.URL, configured)
	}
	if sv.ExtensionTargets[stashArea] == "" {
		t.Fatalf("the registration must be read from the discovered address, got %v", sv.ExtensionTargets)
	}
	if asked.Load() != 1 {
		t.Fatalf("/syzygy.json asked %d times, want once", asked.Load())
	}
	if len(s.view().Hosts) != 0 {
		t.Fatalf("a discovered Syzygy must not enter Hosts: %v", s.view().Hosts)
	}

	rec := httptest.NewRecorder()
	s.handleSyzygy(rec, httptest.NewRequest(http.MethodGet, routeSyzygy, nil))
	var out struct {
		BaseURL           string `json:"baseUrl"`
		ConfiguredBaseURL string `json:"configuredBaseUrl"`
		Reachable         bool   `json:"reachable"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil || !out.Reachable || out.BaseURL != srv.URL || out.ConfiguredBaseURL != configured {
		t.Fatalf("/api/v1/syzygy = %s (err %v)", rec.Body.String(), err)
	}
	rec = httptest.NewRecorder()
	s.handleMetricsBody(rec)
	if !strings.Contains(rec.Body.String(), "yuruna_pool_hosts_total 0\n") {
		t.Fatalf("a discovered Syzygy must not count as a host:\n%s", rec.Body.String())
	}
}

func TestSyzygyCandidateWithAnotherIdentityIsRefused(t *testing.T) {
	for name, identity := range map[string]string{
		"another machine": syzygyIdentityJSON("yuruna-syzygy-service", syzygyTestOther),
		"another service": syzygyIdentityJSON("yuruna-host-service", syzygyTestHostID),
	} {
		t.Run(name, func(t *testing.T) {
			now := time.Now().UTC().Truncate(time.Second)
			s, squid, _, asked := movedSyzygySetup(t, identity, syzygyTestHostID, now)
			s.pollOnce(&http.Client{Timeout: 2 * time.Second}, squid, "", now)
			sv := s.view().Syzygy
			if sv.Reachable || sv.HostID != "" || sv.LastError == "" || sv.BaseURL != sv.ConfiguredBaseURL {
				t.Fatalf("a candidate that is not the expected Syzygy must be refused, got %+v", sv)
			}
			if asked.Load() != 1 {
				t.Fatalf("the candidate was asked %d times, want once", asked.Load())
			}
		})
	}
}

func TestSyzygyCandidatesAreNotProbedWithoutAHostID(t *testing.T) {
	now := time.Now().UTC().Truncate(time.Second)
	s, squid, _, asked := movedSyzygySetup(t, syzygyIdentityJSON("yuruna-syzygy-service", syzygyTestHostID), "", now)
	s.pollOnce(&http.Client{Timeout: 2 * time.Second}, squid, "", now)
	if sv := s.view().Syzygy; sv.Reachable || sv.HostID != "" || !sv.Configured {
		t.Fatalf("without YURUNA_HOST_ID no candidate may be trusted, got %+v", sv)
	}
	if n := asked.Load(); n != 0 {
		t.Fatalf("without YURUNA_HOST_ID the candidates must not be asked, got %d requests", n)
	}
}
