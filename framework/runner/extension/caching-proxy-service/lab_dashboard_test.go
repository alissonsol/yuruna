// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 420eb0be-a4a2-437f-a4cc-01f7d5a003a5

package main

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"yuruna.com/framework/runner/extension/extension-sdk/pool"
)

// fakeGrafana answers /api/search with the uids given, which is how this page
// decides a dashboard exists at all.
func fakeGrafana(t *testing.T, uids ...string) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasPrefix(r.URL.Path, "/api/search") {
			http.NotFound(w, r)
			return
		}
		var b strings.Builder
		b.WriteString("[")
		for i, uid := range uids {
			if i > 0 {
				b.WriteString(",")
			}
			b.WriteString(`{"uid":"` + uid + `","url":"/d/` + uid + `/board"}`)
		}
		b.WriteString("]")
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(b.String()))
	}))
	t.Cleanup(srv.Close)
	return srv
}

// fakeAggregator answers the extension registry with one entry per area named.
func fakeAggregator(t *testing.T, areas map[string]string) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/extension-hosts" {
			http.NotFound(w, r)
			return
		}
		var b strings.Builder
		b.WriteString(`{"pool":"default","areas":{`)
		first := true
		for area, hostID := range areas {
			if !first {
				b.WriteString(",")
			}
			first = false
			b.WriteString(`"` + area + `":{"area":"` + area + `","hostID":"` + hostID +
				`","target":"http://10.0.0.9:8080","host":"10.0.0.9","healthy":true}`)
		}
		b.WriteString(`},"services":[]}`)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(b.String()))
	}))
	t.Cleanup(srv.Close)
	return srv
}

func getLabDashboard(t *testing.T, d *daemon, host string) (string, *http.Response) {
	t.Helper()
	req := httptest.NewRequest(http.MethodGet, "/landing", nil)
	if host != "" {
		req.Host = host
	}
	rec := httptest.NewRecorder()
	d.handleLabDashboard(rec, req)
	resp := rec.Result()
	body, _ := readAllString(resp)
	return body, resp
}

func readAllString(resp *http.Response) (string, error) {
	defer func() { _ = resp.Body.Close() }()
	var b strings.Builder
	buf := make([]byte, 4096)
	for {
		n, err := resp.Body.Read(buf)
		b.Write(buf[:n])
		if err != nil {
			return b.String(), nil
		}
	}
}

// The page's whole job: name every destination, whether or not it is reachable.
// An operator hunting a service that is down needs to be told it is down, which
// an omitted row does not do.
func TestLabDashboardListsEveryDashboardAndServiceEvenWhenAbsent(t *testing.T) {
	d := &daemon{}
	body, _ := getLabDashboard(t, d, "10.0.0.2")

	for _, want := range []string{
		"Dashboards (may demand a compatible browser)", "Extension hosts",
		"Yuruna hosts dashboard", "Hosts and test execution progress",
		"Caching proxy dashboard", "Caching proxy statistics",
		"Zot (official, Grafana ID 20501)", "Community Zot statistics",
		"Caching proxy", "Statistics summary",
		"Download agent", "Download agent control",
		"Pool control service", "Assign hosts to pools and pools to test sequences",
		"Stash service", "Stash inspection and creating",
	} {
		if !strings.Contains(body, want) {
			t.Errorf("the lab dashboard does not name %q", want)
		}
	}
	// Nothing was reachable, so every one of the seven says so.
	if got := strings.Count(body, "(unavailable)"); got != 7 {
		t.Errorf("marked %d entries unavailable, want all 7", got)
	}
}

func landingWithSyzygy(t *testing.T, syzygy string) string {
	t.Helper()
	agg := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/v1/syzygy":
			_, _ = w.Write([]byte(syzygy))
		case "/api/v1/extension-hosts":
			_, _ = w.Write([]byte(`{"areas":{"stash-service":{"hostID":"builder","target":"http://192.0.2.8"}}}`))
		default:
			t.Errorf("unexpected request to %s", r.URL.Path)
			http.NotFound(w, r)
		}
	}))
	defer agg.Close()
	d := &daemon{aggregatorURL: agg.URL, poolClient: pool.New(pool.Options{BaseURL: agg.URL})}
	body, _ := getLabDashboard(t, d, "192.0.2.1")
	if !strings.Contains(body, "area=stash-service") {
		t.Error("the storage read disrupted the stash service link")
	}
	return body
}

func TestLabDashboardStorageShowsOnlyEscapedNASDetails(t *testing.T) {
	body := landingWithSyzygy(t, `{"configured":true,"reachable":true,"nas":{
		"poolParentDirectory":"//files/a&b","poolAccount":"pool-user",
		"stashParentDirectory":"//files/stash","stashAccount":"<script>bad</script>",
		"imagesParentDirectory":"//files/images","imagesAccount":"images-user",
		"password":"must-not-pass"}}`)
	links, storage, ok := strings.Cut(body, ">Storage</h2>")
	if !ok || !strings.Contains(links, "Extension hosts") {
		t.Fatal("expected Storage after Extension hosts")
	}
	for _, forbidden := range []string{"<script", "<a ", "<input", "must-not-pass"} {
		if strings.Contains(storage, forbidden) {
			t.Errorf("storage contains %q", forbidden)
		}
	}
	for _, want := range []string{
		"NAS parent directory for the pool:", "//files/a&amp;b", "Pool NAS account:", "pool-user",
		"NAS parent directory for the stash:", "//files/stash", "Stash NAS account:", "&lt;script&gt;bad&lt;/script&gt;",
		"NAS parent directory for images:", "//files/images", "Images NAS account:", "images-user",
	} {
		_, storage, ok = strings.Cut(storage, want)
		if !ok {
			t.Fatalf("storage missing or out of order: %q", want)
		}
	}
}

func TestLabDashboardStorageHandlesMissingOrStaleData(t *testing.T) {
	for _, tc := range []struct {
		name, response string
		missing        int
	}{
		{"older builder", `{"configured":true,"reachable":true}`, 6},
		{"unreachable", `{"configured":true,"reachable":false,"nas":{"poolAccount":"stale"}}`, 6},
		{"unconfigured", `{"configured":false,"reachable":true,"nas":{"poolAccount":"stale"}}`, 6},
		{"malformed", `{"configured":true,"reachable":true,"nas":{"poolAccount":"stale","stashAccount":{}}}`, 6},
		{"partial", `{"configured":true,"reachable":true,"nas":{"poolAccount":"current","imagesAccount":"  "}}`, 5},
	} {
		t.Run(tc.name, func(t *testing.T) {
			body := landingWithSyzygy(t, tc.response)
			_, storage, ok := strings.Cut(body, ">Storage</h2>")
			if !ok || strings.Count(storage, "Unavailable") != tc.missing || strings.Contains(storage, "stale") {
				t.Fatalf("expected %d unavailable storage values, got %q", tc.missing, storage)
			}
			if tc.missing == 5 && !strings.Contains(storage, "current") {
				t.Error("partial response lost the reported account")
			}
		})
	}
}

// The cache-health board is a canary the alerting rules read, not a page anyone
// browses to. Listing it would answer a question the operator did not ask.
func TestLabDashboardDoesNotOfferTheCacheHealthBoard(t *testing.T) {
	d := &daemon{}
	body, _ := getLabDashboard(t, d, "10.0.0.2")
	if strings.Contains(body, "cache health") || strings.Contains(body, "yuruna-cache-health") {
		t.Error("the lab dashboard offers the cache-health board, which is not an operator page")
	}
}

// A link is the page's claim that something is there, so it may only appear for
// a dashboard Grafana actually holds. The Zot board is downloaded at boot and
// genuinely may be missing.
func TestLabDashboardLinksOnlyTheDashboardsGrafanaHolds(t *testing.T) {
	graf := fakeGrafana(t, "yuruna-pool", "yuruna-squid")
	d := &daemon{grafanaURL: graf.URL}
	body, _ := getLabDashboard(t, d, "10.0.0.2")

	if !strings.Contains(body, `href="http://10.0.0.2:3000/d/yuruna-pool/board"`) {
		t.Error("the hosts dashboard is not linked, though Grafana holds it")
	}
	if !strings.Contains(body, `href="http://10.0.0.2:3000/d/yuruna-squid/board"`) {
		t.Error("the caching-proxy dashboard is not linked, though Grafana holds it")
	}
	if strings.Contains(body, "yuruna-zot-official/board") {
		t.Error("the Zot dashboard is linked, though Grafana does not hold it")
	}
	if !strings.Contains(body, "Zot (official, Grafana ID 20501)</span> <span class=\"what\">&mdash; Community Zot statistics (unavailable)") {
		t.Error("the missing Zot dashboard is not reported as unavailable")
	}
}

// Grafana being unreachable must read as "no dashboards", not as a page full of
// links into nothing.
func TestLabDashboardUnlinksEveryDashboardWhenGrafanaIsDown(t *testing.T) {
	d := &daemon{grafanaURL: "http://127.0.0.1:1"}
	body, _ := getLabDashboard(t, d, "10.0.0.2")
	if strings.Contains(body, ":3000/d/") {
		t.Error("a dashboard is linked though Grafana could not be asked")
	}
}

// The service link goes through the aggregator's redirect, exactly as the
// dashboard's Extension hosts cell does: that is what resolves the service's
// current address and hands over the control proof that opens its UI unlocked.
func TestLabDashboardLinksServicesThroughTheAggregatorRedirect(t *testing.T) {
	agg := fakeAggregator(t, map[string]string{
		"stash-service":        "426d17ef0b88426b922180dad1a9e921",
		"pool-control-service": "426d17ef0b88426b922180dad1a9e922",
	})
	d := &daemon{aggregatorURL: agg.URL, poolClient: pool.New(pool.Options{BaseURL: agg.URL})}
	body, _ := getLabDashboard(t, d, "10.0.0.2")

	// Built from the address the browser reached this page on, carrying the
	// aggregator's port -- NOT from the URL this daemon read the pool over.
	// Those are the same machine and, off a port map, different addresses.
	port := agg.URL[strings.LastIndex(agg.URL, ":")+1:]
	want := "http://10.0.0.2:" + port + "/go/stash?host=426d17ef0b88426b922180dad1a9e921&amp;area=stash-service"
	if !strings.Contains(body, want) {
		t.Errorf("the stash row does not link through the aggregator redirect; want %q", want)
	}
	if !strings.Contains(body, "area=pool-control-service") {
		t.Error("the pool-control row does not link through the aggregator redirect")
	}
	// The two areas nothing announced are still listed, and still say so.
	for _, absent := range []string{"Download agent", "Caching proxy"} {
		if !strings.Contains(body, absent) {
			t.Errorf("%s dropped off the page when the pool could not locate it", absent)
		}
	}
	if got := strings.Count(body, "(unavailable)"); got != 5 {
		t.Errorf("marked %d entries unavailable, want 5 (3 dashboards + 2 services)", got)
	}
}

// The aggregator is configured with https here -- which is right for the read
// this daemon makes, and wrong for a link. Its TLS leaf is signed by the squid
// CA: this VM trusts it, an operator's browser does not, so an https link puts
// a certificate warning in front of a redirect that lands on a plain-http page.
// The scheme is forced back down for the browser, and only for the browser.
func TestLabDashboardLinksServicesOverPlainHttpEvenWhenTheReadIsTls(t *testing.T) {
	agg := fakeAggregator(t, map[string]string{"stash-service": "426d17ef0b88426b922180dad1a9e921"})
	d := &daemon{
		// The scheme the seed writes into caching-proxy-service.env.
		aggregatorURL: "https://10.0.0.9:9400",
		poolClient:    pool.New(pool.Options{BaseURL: agg.URL}),
	}
	body, _ := getLabDashboard(t, d, "10.0.0.2")

	if strings.Contains(body, "https://") {
		t.Error("the lab dashboard emits an https link; the operator's browser does not hold the squid CA and is asked to accept a warning")
	}
	want := "http://10.0.0.2:9400/go/stash?host=426d17ef0b88426b922180dad1a9e921&amp;area=stash-service"
	if !strings.Contains(body, want) {
		t.Errorf("the stash link is not %q", want)
	}
}

// The port follows the configured aggregator; the host follows the request.
// Neither is guessed, and neither is taken from the other.
func TestAggregatorLinkBaseKeepsThePortAndDropsTheScheme(t *testing.T) {
	cases := []struct{ configured, host, want string }{
		{"https://10.0.0.9:9400", "10.0.0.2", "http://10.0.0.2:9400"},
		{"http://10.0.0.9:9400", "192.168.7.5", "http://192.168.7.5:9400"},
		// No port configured: the lab-wide default, not an empty authority.
		{"https://10.0.0.9", "10.0.0.2", "http://10.0.0.2:9400"},
		// A lab that moved the aggregator is followed.
		{"https://10.0.0.9:9999", "10.0.0.2", "http://10.0.0.2:9999"},
		// An IPv6 literal keeps the brackets an authority needs.
		{"https://[fd00::9]:9400", "[fd00::2]", "http://[fd00::2]:9400"},
		// Nothing to build from.
		{"", "10.0.0.2", ""},
		{"https://10.0.0.9:9400", "", ""},
	}
	for _, c := range cases {
		if got := aggregatorLinkBase(c.configured, c.host); got != c.want {
			t.Errorf("aggregatorLinkBase(%q, %q) = %q, want %q", c.configured, c.host, got, c.want)
		}
	}
}

// A suppressed entry is an address the pool has never reached or has stopped
// reaching, and it refuses to resolve through it. Linking it would offer a door
// the aggregator itself will not open.
func TestLabDashboardWillNotLinkASuppressedService(t *testing.T) {
	agg := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{"pool":"default","areas":{"stash-service":` +
			`{"area":"stash-service","hostID":"426d17ef0b88426b922180dad1a9e921","target":"",` +
			`"suppressed":true,"suppressedTarget":"http://10.0.0.9:8080","suppressReason":"never reached"}},"services":[]}`))
	}))
	defer agg.Close()
	d := &daemon{aggregatorURL: agg.URL, poolClient: pool.New(pool.Options{BaseURL: agg.URL})}
	body, _ := getLabDashboard(t, d, "10.0.0.2")
	if strings.Contains(body, "area=stash-service") {
		t.Error("a suppressed stash service is linked, though the pool refuses to resolve it")
	}
}

// The operator reached this page on some address -- its own LAN address, or a
// port map on their machine -- and every link has to be built from that one.
// Loopback would be right only for a browser running on the VM.
func TestLabDashboardBuildsLinksFromTheAddressTheBrowserUsed(t *testing.T) {
	graf := fakeGrafana(t, "yuruna-pool")
	d := &daemon{grafanaURL: graf.URL}

	for _, host := range []string{"10.0.0.2", "10.0.0.2:80", "192.168.7.5:8080"} {
		body, _ := getLabDashboard(t, d, host)
		bare := host
		if i := strings.LastIndex(bare, ":"); i >= 0 {
			bare = bare[:i]
		}
		want := "http://" + bare + ":3000/d/yuruna-pool/board"
		if !strings.Contains(body, want) {
			t.Errorf("reached on %q, the dashboard link is not %q", host, want)
		}
	}
}

// The reason this page exists. A browser that cannot run Grafana must still get
// a usable page, so there is nothing here to run: no script, and a policy that
// forbids one rather than merely omitting it.
func TestLabDashboardCarriesNoScriptAtAll(t *testing.T) {
	graf := fakeGrafana(t, "yuruna-pool")
	d := &daemon{grafanaURL: graf.URL}
	body, resp := getLabDashboard(t, d, "10.0.0.2")

	if strings.Contains(strings.ToLower(body), "<script") {
		t.Error("the lab dashboard carries a script; it is served to browsers that cannot run one")
	}
	for _, attr := range []string{"onclick", "onload", "javascript:"} {
		if strings.Contains(strings.ToLower(body), attr) {
			t.Errorf("the lab dashboard carries %q", attr)
		}
	}
	if strings.Contains(body, "https://") {
		t.Error("the lab dashboard carries an https link; every destination on this VM is plain http to a browser")
	}
	csp := resp.Header.Get("Content-Security-Policy")
	if !strings.Contains(csp, "default-src 'none'") {
		t.Errorf("Content-Security-Policy = %q, want default-src 'none'", csp)
	}
	if strings.Contains(csp, "script-src") {
		t.Errorf("Content-Security-Policy names script-src (%q); default-src 'none' already forbids one", csp)
	}
	if ct := resp.Header.Get("Content-Type"); !strings.HasPrefix(ct, "text/html") {
		t.Errorf("Content-Type = %q", ct)
	}
}

// The page is reached through Apache, and its route has to be the one the
// Apache config proxies to.
func TestLabDashboardIsServedAtItsOwnRouteAndTheStatsPageKeepsRoot(t *testing.T) {
	d := newTestDaemon(t, modeLocal, t.TempDir(), &fakeExec{}, "")
	srv := httptest.NewServer(d.routes())
	defer srv.Close()

	resp, err := http.Get(srv.URL + "/landing")
	if err != nil {
		t.Fatalf("GET /landing: %v", err)
	}
	defer func() { _ = resp.Body.Close() }()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /landing = %d, want 200", resp.StatusCode)
	}
	body, _ := readAllString(resp)
	if !strings.Contains(body, "Extension hosts") {
		t.Error("/landing is not the lab dashboard")
	}

	// The statistics page stays where the dashboard's Extension hosts cell and
	// the lab dashboard's own Caching proxy row both point.
	root, err := http.Get(srv.URL + "/")
	if err != nil {
		t.Fatalf("GET /: %v", err)
	}
	defer func() { _ = root.Body.Close() }()
	rootBody, _ := readAllString(root)
	if strings.Contains(rootBody, `data-i18n="cache.extension_hosts">Extension hosts</h2>`) {
		t.Error("/ now serves the lab dashboard; the service's statistics page has nowhere left to live")
	}
}

// Only the Apache proxy on this VM is believed about the host the operator
// typed: a client reaching the daemon's port directly cannot point the page's
// links somewhere else.
func TestOnlyTheLocalProxyIsBelievedAboutTheHost(t *testing.T) {
	forwarded := func(remote string) *http.Request {
		r := httptest.NewRequest(http.MethodGet, "http://proxy.lan:9310/landing", nil)
		r.RemoteAddr = remote
		r.Header.Set("X-Forwarded-Host", "elsewhere.example")
		return r
	}
	if got := browserHost(forwarded("192.0.2.7:51000")); got != "proxy.lan" {
		t.Errorf("a direct client's X-Forwarded-Host was believed: %q", got)
	}
	for _, remote := range []string{"127.0.0.1:51000", "[::1]:51000"} {
		if got := browserHost(forwarded(remote)); got != "elsewhere.example" {
			t.Errorf("the local proxy's X-Forwarded-Host from %s was ignored: %q", remote, got)
		}
	}
}
