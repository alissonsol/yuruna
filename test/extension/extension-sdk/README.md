# extension-sdk

The shared half of the Yuruna extension interface: the things every extension
service needs, written once -- Go packages for the daemon, and one that
carries the browser runtime its UI is built on.

| Package | What it is |
|---|---|
| [`beacon`](beacon/) | The presence beacon. A hello at startup, a re-announce every interval (any failed announce retried on a doubling catch-up cadence until one lands), an `active:false` goodbye at shutdown -- so the dashboard's **Extension hosts** row survives the owning host's host service being down. |
| [`controlproof`](controlproof/) | Verifies the bounded, HMAC-backed host-control proof carried by dashboard links. |
| [`hostcheck`](hostcheck/) | The Host-header allow-list against DNS rebinding: any address, `localhost`, the machine's host name and its first label, and the names a service is configured with pass; any other name answers `421` (`auth.host_not_served`) before a route runs. A loopback peer's `X-Forwarded-Host` names are judged too. |
| [`hostinfo`](hostinfo/) | Reads active host IP addresses for extension-service UIs. |
| [`i18n`](i18n/) | Serves compiled message catalogs, locale selection and localized HTTP/page text. |
| [`jsonbody`](jsonbody/) | Decodes bounded, single-document JSON request bodies. |
| [`pool`](pool/) | The read client for the pool-aggregator service: `Status`, `ExtensionHost(s)`, `ExtensionTarget` (a pool host's row first, then the extension registry for an identity with no row, such as the Syzygy), `Healthz`, plus `Get`/`GetURL` for the routes it does not type. One TLS posture, one timeout policy, one snapshot cache, and `SanitizeBaseURL` applied to every URL-valued field a response carries. |
| [`labgate`](labgate/) | The write gate. A session unlocked with the dashboard's rotating Lab token, or the internal authentication key as a bearer, in front of any route that changes host or pool configuration. Ships `Require`, `RequireBearer`, `HandleLogin` and `Session`. |
| [`hostrepair`](hostrepair/) | Remote host repair authorization: the versioned repair proof bound to one host, request id, tier and ceiling (`Proof`, and `Verify` with an explicit clock and two-sided skew), the `Signer` that mints it from the provisioned signing authority, the owner-only secret-file loader, and the operator credential `Gate`, which reads only `X-Yuruna-Operator-Credential` and never a cookie or a bearer. Its `testdata/vectors.json` is the golden vector file the Go services and the host's PowerShell verifier all pin. Only pool-control imports it. |
| [`mcp`](mcp/) | The Model Context Protocol server every daemon except `caching-proxy-parser-service` mounts at `POST /mcp`, with `FromRoute`-style wrappers so a tool is the route it wraps. A tool may carry its own `Gate`, evaluated on the incoming request after the daemon's. |
| [`servicecfg`](servicecfg/) | Shared daemon configuration readers for UI ports and authentication files. |
| [`strictjson`](strictjson/) | Validates one JSON object with known, unique string fields. |
| [`webui`](webui/) | The browser assets every service UI shares, embedded and handed over through `Asset(name)`. Today that is [`yuruna.core.js`](webui/assets/yuruna.core.js): the page chrome (header, menu, footer, countdown), the JSON client, and the table furniture. |

Nothing here imports anything outside the standard library and this module.
`pool` imports only the standard library; `mcp` imports `jsonbody`. The
caching-proxy-service seed stages the SDK packages its build needs, including
`mcp` and `jsonbody`, so adding a package dependency requires updating that
seed. `labgate`, `hostcheck` and `hostrepair` use `i18n` for their refusal
text, and `hostrepair` uses `pool` for the rung vocabulary.

## The browser runtime, and why it is a Go package

A service embeds its own pages and page scripts and serves them as before; it
asks `webui` only for the names it does not have, so a service overrides a
shared asset by shipping a file of that name itself.

The indirection through Go exists because `//go:embed` cannot reach outside a
module. The shared assets could not be referenced in place from three separate
service modules, so they are embedded HERE and handed over across the boundary:

```go
shared, contentType, ok := webui.Asset("yuruna.core.js")
```

That there is one copy is the point, and it is not only about duplication.
These assets carry a browser baseline -- Safari 16 / iOS 16, see the [browser
baseline](../../../docs/definition.md#defining-the-status-page-browser-baseline)
-- and a service holding its own copy of the runtime is a service that can fall
off that baseline on its own, at whatever pace that copy is maintained. Open a
page in an engine at the floor after changing anything under `webui/assets/`.

## Why the services stage it instead of vendoring it

There are no copies. Each service is its own Go module, compiled **inside its
own VM** at bring-up, and the bring-up stages this directory beside `server/`
in the build dir so the module resolves with

```
require yuruna.com/test/extension/extension-sdk v0.0.0
replace yuruna.com/test/extension/extension-sdk => ../extension-sdk
```

One copy of this code, shared by every service that asks for it.

Mirroring it into each `server/internal/yex/` instead would mean 4,290
duplicated lines kept honest only by a byte-identity check. A `go.work` file is
no substitute for the staging: only `server/` and this directory are copied
into the guest's build dir, so a workspace file left in the enlistment never
reaches the build that needs it. (In the enlistment itself the layout differs
-- the SDK is one directory further out than `../extension-sdk` -- which is why
`tools/Invoke-GoTest.ps1` reproduces the guest's arrangement in a throwaway
directory rather than running the modules where they sit.)

`Test.ExtensionService.Tests.ps1` guards the three pieces that make it resolve:
no service carries a reintroduced mirror, every service that imports the SDK
also requires and replaces it, and every guest bring-up stages the SDK beside
`server/`. A service missing any one of them fails to build ON THE GUEST, which
is why the check lives here rather than in a build script.

## Using it

```go
import (
    "yuruna.com/test/extension/extension-sdk/beacon"
    "yuruna.com/test/extension/extension-sdk/labgate"
    "yuruna.com/test/extension/extension-sdk/pool"
)

// Presence: appear in the dashboard's Extension hosts table. The interval must
// stay under the aggregator's five-minute health grace -- a re-announce is also
// how a renumbered service reports its new address.
bcn := beacon.New(aggregatorURL, hostID, "myservice", uiPort, 2*time.Minute)
if bcn.Enabled() {
    go bcn.Run(ctx)
}

// Reads: ask the information provider about the rest of the lab.
p := pool.New(pool.Options{BaseURL: aggregatorURL})
status, err := p.Status(ctx)
where, err := p.ExtensionHost(ctx, "stash-service") // ErrAreaNotServed when nobody does

// Writes: the lab-token gate on anything that changes configuration.
gate := labgate.New(labgate.Options{
    AggregatorURL: aggregatorURL,
    BearerToken:   authToken,
    CookieName:    "yuruna_myservice",
    Audit:         auditUnlock,
})
mux.HandleFunc("POST /api/login", gate.HandleLogin)
mux.HandleFunc("POST /api/change", gate.Require(handleChange))
```

## Building

```
go vet ./... && go test ./...
```

There is nothing to mirror afterward -- the services resolve this module by
path. Confirm the wiring still holds:

```
pwsh -NoProfile -File test/modules/Test.ExtensionService.Tests.ps1
pwsh -NoProfile -File tools/Invoke-GoTest.ps1
```

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Back to [Extensions API](../../../docs/extensions-api.md)
