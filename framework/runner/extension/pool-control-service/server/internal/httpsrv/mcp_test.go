// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 424f792c-7dd5-4523-8baf-922f7b0e455a

package httpsrv

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"testing"

	"pool-control-service/internal/configuration"
	"yuruna.com/framework/runner/extension/extension-sdk/mcp"
)

func mcpPost(t *testing.T, base, body string) map[string]any {
	t.Helper()
	resp, err := http.Post(base+"/mcp", "application/json", strings.NewReader(body))
	if err != nil {
		t.Fatalf("POST /mcp: %v", err)
	}
	defer func() { _ = resp.Body.Close() }()
	raw, _ := io.ReadAll(resp.Body)
	var out map[string]any
	if err := json.Unmarshal(raw, &out); err != nil {
		t.Fatalf("/mcp body is not JSON: %v (%s)", err, raw)
	}
	return out
}

func TestMcpToolsArePinnedAndReadOnly(t *testing.T) {
	srv := newTestServer(&fakeConfiguration{})
	defer srv.Close()
	got := mcpPost(t, srv.URL, `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`)
	tools := got["result"].(map[string]any)["tools"].([]any)
	// Read tools and control tools, in the order tools/list sorts them. Every
	// tool declares which it is here, and the assertion below keeps the
	// declarations honest.
	readOnly := map[string]bool{
		"pool_control_board":                 true,
		"pool_control_diagnostics":           true,
		"pool_control_host_control_state":    true,
		"pool_control_host_facts":            true,
		"pool_control_hostinfo":              true,
		"pool_control_hosts":                 true,
		"pool_control_scan_status":           true,
		"pool_control_state":                 true,
		"pool_control_add_host":              false,
		"pool_control_move_host":             false,
		"pool_control_remove_host":           false,
		"pool_control_set_host_control":      false,
		"pool_control_set_pool_repositories": false,
	}
	want := []string{
		"pool_control_add_host",
		"pool_control_board",
		"pool_control_diagnostics",
		"pool_control_host_control_state",
		"pool_control_host_facts",
		"pool_control_hostinfo",
		"pool_control_hosts",
		"pool_control_move_host",
		"pool_control_remove_host",
		"pool_control_scan_status",
		"pool_control_set_host_control",
		"pool_control_set_pool_repositories",
		"pool_control_state",
	}
	if len(tools) != len(want) {
		t.Fatalf("tools/list returned %d tools, want %d", len(tools), len(want))
	}
	for i, raw := range tools {
		m := raw.(map[string]any)
		if m["name"] != want[i] {
			t.Fatalf("tool %d = %v, want %s", i, m["name"], want[i])
		}
		name := m["name"].(string)
		ro, known := readOnly[name]
		if !known {
			t.Fatalf("%s is not in the read-only/mutating table; a new tool must declare which it is", name)
		}
		if m["annotations"].(map[string]any)["readOnlyHint"] != ro {
			t.Errorf("%s: readOnlyHint is %v, want %v", name, m["annotations"].(map[string]any)["readOnlyHint"], ro)
		}
	}
}

func TestEveryMutatingToolPassesTheGate(t *testing.T) {
	// The invariant that makes the control tools safe to ship: a ReadOnly:false
	// tool is checked against the daemon's OWN gate on the incoming request
	// before its handler runs, so "may an agent do this" and "may a curl do
	// this" cannot drift apart. Enumerated from the registry rather than
	// eyeballed, so a tool added later cannot quietly skip it.
	srv := newTestServer(&fakeConfiguration{})
	defer srv.Close()
	got := mcpPost(t, srv.URL, `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`)
	tools := got["result"].(map[string]any)["tools"].([]any)
	mutating := 0
	for _, raw := range tools {
		m := raw.(map[string]any)
		if m["annotations"].(map[string]any)["readOnlyHint"] == true {
			continue
		}
		mutating++
		name := m["name"].(string)
		// An ungated daemon refuses every mutating tool with a NAMED reason.
		// newTestServer wires no internal authentication key, so this is the refusal path.
		call := `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"` + name + `","arguments":{}}}`
		res := mcpPost(t, srv.URL, call)
		errObj, ok := res["error"].(map[string]any)
		if !ok {
			t.Errorf("%s answered without passing the gate: %v", name, res)
			continue
		}
		data, _ := errObj["data"].(map[string]any)
		if data == nil || data["reason"] == "" {
			t.Errorf("%s refused without a machine-readable reason: %v", name, errObj)
		}
	}
	if mutating == 0 {
		t.Fatal("no mutating tool found; this test would pass vacuously")
	}
}

func TestMcpToolAnswersExactlyWhatTheRouteAnswers(t *testing.T) {
	// FromRoute invokes the handler, so tool and route come from one function.
	// hostinfo is the pairing that proves it without a fixture: it touches no
	// configuration store, so it answers the same either way. The routes that DO need
	// one are covered by the failure test below.
	srv := newTestServer(&fakeConfiguration{})
	defer srv.Close()

	resp, err := http.Get(srv.URL + "/api/hostinfo")
	if err != nil {
		t.Fatalf("GET /api/hostinfo: %v", err)
	}
	defer func() { _ = resp.Body.Close() }()
	routeBody, _ := io.ReadAll(resp.Body)
	var viaRoute map[string]any
	if err := json.Unmarshal(routeBody, &viaRoute); err != nil {
		t.Fatalf("route body is not JSON: %v (%s)", err, routeBody)
	}

	got := mcpPost(t, srv.URL, `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"pool_control_hostinfo"}}`)
	res := got["result"].(map[string]any)
	if res["isError"] != false {
		t.Fatalf("hostinfo tool errored where the route did not: %v", res)
	}
	var viaTool map[string]any
	text := res["content"].([]any)[0].(map[string]any)["text"].(string)
	if err := json.Unmarshal([]byte(text), &viaTool); err != nil {
		t.Fatalf("tool text is not JSON: %v (%s)", err, text)
	}
	for key := range viaRoute {
		// heartbeatUtc and the like move between the two calls; the shape is
		// what must match, not a timestamp.
		if _, present := viaTool[key]; !present {
			t.Errorf("the tool dropped %q, which the route carries", key)
		}
	}
}

// The repository tool is its route: both URLs set the pair, both omitted clear
// it, and an argument the route does not take is refused by name rather than
// silently dropped, so a caller that sends one learns why nothing happened.
func TestSetPoolRepositoriesToolSharesTheRoute(t *testing.T) {
	call := func(f *fakeConfiguration, args string) map[string]any {
		t.Helper()
		srv := newTestServer(f)
		defer srv.Close()
		body := `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"pool_control_set_pool_repositories","arguments":` + args + `}}`
		req, _ := http.NewRequest(http.MethodPost, srv.URL+"/mcp", strings.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Authorization", "Bearer "+testBearer)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("POST /mcp: %v", err)
		}
		defer func() { _ = resp.Body.Close() }()
		raw, _ := io.ReadAll(resp.Body)
		var out map[string]any
		if err := json.Unmarshal(raw, &out); err != nil {
			t.Fatalf("/mcp body is not JSON: %v (%s)", err, raw)
		}
		return out
	}

	f := &fakeConfiguration{ret: configuration.Result{OK: true}}
	res := call(f, `{"poolID":"lab","frameworkUrl":"https://x/f","projectUrl":"https://x/p"}`)
	if res["error"] != nil || f.lastCall != "SetPoolRepositories" || strings.Join(f.lastArgs, " ") != "lab https://x/f https://x/p" {
		t.Fatalf("set: %v, forwarded %s %q", res, f.lastCall, f.lastArgs)
	}

	f = &fakeConfiguration{ret: configuration.Result{OK: true}}
	res = call(f, `{"poolID":"lab"}`)
	if res["error"] != nil || f.lastCall != "ClearPoolRepositories" || strings.Join(f.lastArgs, " ") != "lab" {
		t.Fatalf("clear: %v, forwarded %s %q", res, f.lastCall, f.lastArgs)
	}

	f = &fakeConfiguration{ret: configuration.Result{OK: true}}
	res = call(f, `{"poolID":"lab","name":"x","frameworkUrl":"https://x/f","projectUrl":"https://x/p"}`)
	errObj, _ := res["error"].(map[string]any)
	if msg, _ := errObj["message"].(string); !strings.Contains(msg, "unsupported argument name") || f.lastCall != "" {
		t.Fatalf("an unknown argument must be refused before the route runs: %v, called %q", res, f.lastCall)
	}
}

// A route that fails must fail THROUGH the tool, carrying its own body -- not
// be smoothed into an empty success.
func TestMcpToolSurfacesARouteFailure(t *testing.T) {
	srv := newTestServer(&fakeConfiguration{})
	defer srv.Close()
	got := mcpPost(t, srv.URL, `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"pool_control_board"}}`)
	res := got["result"].(map[string]any)
	if res["isError"] != true {
		t.Fatalf("a failing route must reach the agent as isError: %v", res)
	}
	text := res["content"].([]any)[0].(map[string]any)["text"].(string)
	if !strings.Contains(text, "pool configuration read failed") {
		t.Errorf("the route's own message must survive: %q", text)
	}
}

// The repair tool's argument reader refuses what a map decode would hide --
// a repeated key keeps only its last value there -- and never echoes a key
// name that is not shaped like one.
func TestStrictStringArgsRefusesWhatAMapDecodeHides(t *testing.T) {
	required, optional := []string{"hostID", "requestId", "tier"}, []string{"maxRung"}
	longName := strings.Repeat("x", 200)
	cases := map[string]struct {
		args    string
		refused bool
		inMsg   string
		notMsg  string
	}{
		"valid":                {`{"hostID":"h","requestId":"r","tier":"restart","maxRung":"probe"}`, false, "", ""},
		"optional omitted":     {`{"hostID":"h","requestId":"r","tier":"restart"}`, false, "", ""},
		"repeated key":         {`{"hostID":"h","requestId":"r","tier":"full","tier":"restart"}`, true, "tier is given more than once", ""},
		"repeated optional":    {`{"hostID":"h","requestId":"r","tier":"restart","maxRung":"probe","maxRung":"reclaim"}`, true, "maxRung is given more than once", ""},
		"unknown key":          {`{"hostID":"h","requestId":"r","tier":"restart","force":"true"}`, true, "unsupported argument force", ""},
		"unbounded key name":   {`{"hostID":"h","requestId":"r","tier":"restart","` + longName + `":"x"}`, true, "unsupported argument " + repairFieldNamePlaceholder, longName},
		"markup in a key name": {`{"<b>force</b>":"x"}`, true, "unsupported argument " + repairFieldNamePlaceholder, "<b>"},
		"non-string value":     {`{"hostID":"h","requestId":"r","tier":"restart","maxRung":2}`, true, "maxRung must be a string", ""},
		"object value":         {`{"hostID":{"a":"b"},"requestId":"r","tier":"restart"}`, true, "hostID must be a string", ""},
		"not an object":        {`["hostID","h"]`, true, "object of strings", ""},
		"null":                 {`null`, true, "object of strings", ""},
		"trailing data":        {`{"hostID":"h","requestId":"r","tier":"restart"} {"force":"true"}`, true, "object of strings", ""},
		"truncated":            {`{"hostID":"h","requestId":"r","tier":`, true, "object of strings", ""},
		"missing required":     {`{"hostID":"h","tier":"restart"}`, true, "requestId is required", ""},
		"no arguments":         {``, true, "hostID is required", ""},
	}
	for name, c := range cases {
		out, err := strictStringArgs(json.RawMessage(c.args), required, optional)
		if !c.refused {
			if err != nil {
				t.Errorf("%s: refused: %v", name, err)
			} else if out["hostID"] != "h" || out["tier"] != "restart" {
				t.Errorf("%s: out = %v", name, out)
			}
			continue
		}
		if err == nil {
			t.Errorf("%s: accepted %v", name, out)
			continue
		}
		msg := err.Error()
		if !strings.Contains(msg, c.inMsg) || (c.notMsg != "" && strings.Contains(msg, c.notMsg)) {
			t.Errorf("%s: message %q", name, msg)
		}
		if reason := refusalToken(err); reason != "invalid-arguments" {
			t.Errorf("%s: reason %q", name, reason)
		}
	}
}

func refusalToken(err error) string {
	var re *mcp.ReasonError
	if errors.As(err, &re) {
		return re.Reason
	}
	return ""
}
