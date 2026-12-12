# Globalization

These diagrams explain the current catalog pipeline, locale decisions, and client/server exchange for localized Yuruna surfaces.

The operator and contributor guide covers language settings and catalog
maintenance. [Languages and localization](../globalization.md).

## Catalog authority and delivery

```mermaid
flowchart LR
    locale-manifest-json["Locale manifest"]
    catalogs["Source catalogs"]
    invoke-catalog-compile-ps1["Catalog compiler"]
    generated["Generated catalogs"]
    invoke-catalog-embed-ps1["Catalog embedder"]
    internal-catalog["Service catalogs"]
    yuruna-common-js["Browser runtimes"]
    locale-manifest-json --> invoke-catalog-compile-ps1
    catalogs --> invoke-catalog-compile-ps1
    invoke-catalog-compile-ps1 --> generated
    locale-manifest-json --> invoke-catalog-embed-ps1
    generated --> invoke-catalog-embed-ps1
    invoke-catalog-embed-ps1 --> internal-catalog
    invoke-catalog-embed-ps1 --> yuruna-common-js
```

The seven boxes group generated PowerShell, Go, and browser formats; service
catalog copies; and browser consumers. The embedder writes the kernel, locale
data, and default tables into the shared runtimes, service-only tables into
service scripts whose pages already load the shared runtime, and one catalog
asset per non-default locale for each runtime except the SDK's. It also writes
the Go SDK's locale data and one generated `registry.go` into each Go module,
inlining that module's catalog tables. Stash, download-agent, caching-proxy,
parser, and aggregator registries add the browser kernel block; caching-proxy,
parser, and aggregator also add browser tables. The caching-proxy and parser
modules also receive a generated `requestadapter.go`, which gives those pages a
bounded request helper and a local-time formatter; its timeout error text is an
uncataloged English literal. PowerShell reads generated `.psd1` catalogs directly
rather than receiving a service-local copy.

The embedder also copies the
[readiness marker](../../globalization/kernel/yuruna.first-usable.js) into the
shared runtimes and the kernel block. Application renderers call `hold`,
`release`, and `mark`; `YurunaFirstUsable` becomes ready only after every hold is
released, a `data`, `empty`, `error`, or `static` state is marked, and `<html>`
declares `lang` and a valid `dir`. It makes no request and times renders only when
`YurunaMeasureRenders` is true. The performance baseline's browser budgets use
this marker.

Sources: [locale manifest](../../globalization/locale-manifest.json),
[source catalogs](../../globalization/catalogs/),
[compiler](../../tools/Invoke-CatalogCompile.ps1),
[generated catalogs](../../globalization/generated/),
[embedder](../../tools/Invoke-CatalogEmbed.ps1),
[Go locale data](../../test/extension/extension-sdk/i18n/localedata.go),
[request adapter source](../../globalization/kernel/yuruna.rawpage.js),
[service catalog example](../../test/extension/extension-sdk/internal/catalog/),
[status browser runtime](../../test/status/yuruna.common.js),
[browser kernel](../../globalization/kernel/yuruna.i18n.js), and
[PowerShell catalog reader](../../test/modules/Test.Catalog.psm1).

The manifest's default is `en-US`. Supported locales are `en-US`, `pt-BR`,
`zh-CN`, and `he-IL`; diagnostic locales are `qps-Ploc` and `qps-Plocm`.
`he-IL` and `qps-Plocm` have right-to-left direction. Declared aliases, tag and
header bounds, number separators, and pinned plural rules are shared inputs to
the runtimes. Locale matching accepts exact supported tags and declared aliases;
it does not invent a match for an undeclared regional variant.

The compiler validates each source catalog against the
[catalog schema](../../globalization/schema/catalog.schema.json), then checks key
coverage and domain ownership, required descriptions, lifecycle rules,
placeholder contracts, matching message kinds, plural forms, and translation
`sourceHash` values. The hash covers the whole en-US message contract, so editing
a translator description also makes translations stale. Stale translations for
supported locales fail compilation. Names used in hashes and compiled output
are sorted under the invariant culture, so a host running in another culture
(Lithuanian sorts `y` beside `i`) computes the same hashes and writes the same
bytes. A message embedded in a JavaScript string escapes `<`, `>` and
`&`, so catalog text can never close the inline `<script>` of a
self-contained page. The compiler derives both diagnostic
locales from the en-US sources. `origin: machine` records translation
provenance only; draft acceptance follows
[Translating a source revision](../globalization.md#420b66d2-0004). The
[catalog-set manifest](../../globalization/manifests/catalog-set.json) records
input hashes, per-message source hashes, translation provenance, and the
generated artifacts.

## Locale decisions at boundaries

```mermaid
flowchart LR
    test-config-yml["Config language"]
    user-language["User language"]
    accept-language["HTTP preference"]
    current-ui-culture["Process culture"]
    locale-manifest-json["Manifest default"]
    new-locale-context["Locale resolver"]
    locale-context["Locale context"]
    test-config-yml -->|1: lock| new-locale-context
    %% Optional resolver input; HTTP adapters do not supply it.
    user-language -.->|2: supported| new-locale-context
    accept-language -->|3: quality| new-locale-context
    current-ui-culture -->|4: supported| new-locale-context
    locale-manifest-json -->|5: default| new-locale-context
    new-locale-context --> locale-context
```

These seven boxes show the common resolver's inputs and result. Each caller
supplies only the inputs available at its boundary. `UserLanguage` is a resolver
parameter; the current HTTP adapters do not supply a persisted user preference
or expose a language selector.

| Priority | Decision |
| --- | --- |
| Config language | A nonempty value other than `auto` locks the decision. An unsupported lock resolves to the manifest default and still reports `config` as its source. |
| User language | A supported explicit value wins when configuration is unlocked. An unsupported value falls through. |
| `Accept-Language` | Highest-quality supported candidate wins. Zero quality, malformed quality, and a bare wildcard supply no candidate. A header longer than the manifest's 512-character bound supplies none. Ties use ordinal resolved-tag and requested-tag ordering. |
| Process culture | A supported process UI culture wins if earlier inputs supplied no decision. |
| Default | `en-US` is selected when nothing else wins. |

Sources: [PowerShell resolver](../../test/modules/Test.Locale.psm1),
[Go resolver](../../test/extension/extension-sdk/i18n/locale.go), and
[shared matching fixtures](../../globalization/fixtures/locale-matching.json).

| Boundary | Inputs and decision lifetime |
| --- | --- |
| PowerShell operator message | The adapter reads `language` from `config/current/test.config.yml` or the selected `YURUNA_CONFIG_PATH` and uses the process UI culture as a fallback. It caches the context on first use. Runner failure notification subjects and bodies use the same adapter. [Operator adapter](../../automation/Yuruna.Globalization.psm1), [runner notifications](../../test/modules/Test.Notify.psm1). |
| MCP server | The core and workload stdio servers render tool descriptions and result text through the operator adapter. Localized notes and errors carry stable codes. The pool-control HTTP `/mcp` tool descriptions are English literals. [Core stdio server](../../test/service/Start-McpServer.ps1), [workload stdio server](../../test/service/Start-WorkloadMcpServer.ps1), [pool-control tool definitions](../../test/extension/pool-control-service/server/internal/httpsrv/mcp.go). |
| PowerShell status request | Reads the configuration language through the shared config reader on each request that needs localized content. With `auto`, the request header leads directly to the default if it has no supported match. |
| Go service request | Uses its startup language option and `Accept-Language`, with no process-culture fallback. Negotiation is restricted to catalogs the binary carries. Provisioning writes the lab language to `/etc/yuruna/globalization.env`, so a later configuration edit does not reach a running service. |
| Browser page | Initializes from the server's HTML `lang`, requested language, and decision source. The page context is then sealed. |
| Provisioned guest page | Marked static pages, such as the caching proxy's Squid error template, render once at VM provisioning from the seeded language; with `auto`, the provisioning host's UI culture applies. No request negotiates them. A malformed configured tag stops provisioning; a well-formed unsupported tag renders the default. |

Sources: [operator adapter](../../automation/Yuruna.Globalization.psm1),
[status adapter](../../test/service/Invoke-HostServiceRuntime.ps1),
[Go HTTP adapter](../../test/extension/extension-sdk/i18n/http.go),
[pool resolver wiring](../../test/extension/pool-control-service/server/internal/httpsrv/i18nwire.go),
[browser initialization](../../globalization/kernel/yuruna.i18n.js), and
[seed template rendering](../../automation/Yuruna.CloudInitTemplate.psm1).
The service seeds, such as the
[caching-proxy seed](../../host/vmconfig/caching-proxy-service.base.user-data),
write the language environment file. The caching-proxy, parser, and aggregator
units, such as the
[caching-proxy unit](../../test/extension/caching-proxy-service/caching-proxy-service.service),
read it directly; the stash, download-agent, and pool-control guest scripts copy
its values into their own environment before passing startup options.
Status opens diagnostic locales with `YURUNA_ALLOW_PSEUDO_LOCALE`; Go services
use `--allow-pseudo-locale`. Ordinary negotiation excludes them. The framework
status and Go service adapters use `Accept-Language` as their only client
preference. Their browser runtimes use the decision in the HTML. The companion
example below has its own locale policy.

PowerShell contexts are read-only dictionaries, Go contexts are passed by
value, and browser contexts are frozen. They carry requested and resolved tags,
direction, decision source, timezone policy, and catalog version/hash.
Catalog `datetime` arguments render one fixed UTC shape in all three runtimes.
The browser's separate wall-clock helpers use the reader's zone, so its context
records `timeZone: local`. Typed arguments use the manifest's number and plural
tables; operator messages carried over from composite formats still format those
values with .NET culture data for the resolved tag. A missing key falls back to
`en-US`, then to the key itself. The PowerShell HTML marker renderer is
stricter: a marked key missing from the selected locale fails the render.
Typed substitutions receive bidi isolation where needed; see [PowerShell formatting](../../test/modules/Test.Catalog.psm1),
[Go formatting](../../test/extension/extension-sdk/i18n/format.go), and the browser
kernel.

## Status browser exchange

```mermaid
sequenceDiagram
    participant index-html as Browser page
    participant invoke-host-service-runtime-ps1 as Host service
    participant test-locale-psm1 as Locale resolver
    participant test-catalog-psm1 as Catalog renderer
    participant yuruna-common-js as Browser runtime
    index-html->>invoke-host-service-runtime-ps1: GET with Accept-Language
    invoke-host-service-runtime-ps1->>test-locale-psm1: Config and header
    test-locale-psm1-->>invoke-host-service-runtime-ps1: Locale context
    invoke-host-service-runtime-ps1->>test-catalog-psm1: Render marked HTML
    test-catalog-psm1-->>invoke-host-service-runtime-ps1: Escaped localized slots
    alt Validator matches
        invoke-host-service-runtime-ps1-->>index-html: 304 and locale headers
    else Changed representation
        invoke-host-service-runtime-ps1-->>index-html: HTML and locale headers
    end
    opt Non-default catalog
        %% Optional request when the page references that locale's asset.
        index-html->>invoke-host-service-runtime-ps1: GET hashed catalog
        invoke-host-service-runtime-ps1-->>index-html: Immutable catalog script
    end
    index-html->>yuruna-common-js: Initialize HTML decision
    yuruna-common-js->>yuruna-common-js: Render dynamic labels
    yuruna-common-js->>invoke-host-service-runtime-ps1: Fetch request data
    invoke-host-service-runtime-ps1-->>yuruna-common-js: Data or localized error
```

The five participants show the PowerShell status surface. The server fills
explicit text and presentation-attribute markers, writes `lang`, `dir`, and
decision metadata, and sends UTF-8 HTML with escaped catalog text. Its ETag
hashes those localized bytes, so a matching `If-None-Match` from one language
cannot suppress another language's page. English
catalog data is already in the runtime; another selected locale requires its
generated catalog asset. When that asset is missing for a page that loads the
status runtime, the handler logs the failure and aborts the connection instead of
sending the page.

The browser initializes its context from the HTML decision and uses the
selected catalog for dynamic labels. Subsequent API requests resolve their
own locale at the server boundary. A status configuration edit therefore
affects the next request, while an already loaded browser page retains its
context until reload. Stable API fields and message codes keep their machine
meaning alongside localized error text.

Sources: [status HTML](../../test/status/index.html),
[status request handling](../../test/service/Invoke-HostServiceRuntime.ps1),
[HTML catalog renderer](../../test/modules/Test.Catalog.psm1),
[browser runtime](../../test/status/yuruna.common.js), and
[browser kernel](../../globalization/kernel/yuruna.i18n.js).

## Go pages and response caching

```mermaid
sequenceDiagram
    participant index-html as Browser page
    participant httpsrv-go as Go service
    participant page-go as Page store
    participant http-go as Locale resolver
    httpsrv-go->>page-go: Prepare all variants
    index-html->>httpsrv-go: GET with Accept-Language
    httpsrv-go->>page-go: Serve selected page
    page-go->>http-go: Resolve request locale
    http-go-->>page-go: Locale context
    page-go->>page-go: Select bytes and ETag
    alt Validator matches
        page-go-->>index-html: 304 and locale headers
    else Changed representation
        page-go-->>index-html: HTML and locale headers
    end
```

The four participants show how stash and download-agent prepare pages at
startup and select a representation for each request. The SDK page store owns
the bytes, locale headers, and conditional response. [Stash page preparation](../../test/extension/stash-service/server/internal/httpsrv/localization.go), [download-agent page preparation](../../test/extension/download-agent-service/server/internal/httpsrv/localization.go), [SDK page store](../../test/extension/extension-sdk/i18n/page.go), and [HTTP resolver](../../test/extension/extension-sdk/i18n/http.go).

Go page stores build a finite set of localized HTML representations and their
ETags once, before the first page is served. A request selects a variant by
resolved tag, requested tag, and decision source. This keeps the request's
distinct HTML metadata for an alias or default decision and bounds the page
store. The caching-proxy and parser initialize their stores on first use.
[SDK page store](../../test/extension/extension-sdk/i18n/page.go), [caching-proxy localization](../../test/extension/caching-proxy-service/localization.go), and [parser localization](../../test/extension/caching-proxy-parser-service/localization.go).

### Pool-control request context

```mermaid
sequenceDiagram
    participant board-html as Browser
    participant http-go as Locale middleware
    participant handlers-go as Service router
    participant assets-go as Prepared assets
    board-html->>http-go: GET with Accept-Language
    http-go->>handlers-go: Attach locale context
    alt Negotiated page
        handlers-go->>assets-go: Select page variant
        assets-go-->>board-html: HTML or 304
    else Localized API error
        handlers-go-->>board-html: Stable code and text
    end
```

Pool-control builds its supported locale set and prepared page variants at
startup. The middleware attaches one decision to each request. Page handlers
write locale headers before passing the selected page to the asset writer,
which chooses identity or gzip bytes and applies that encoding's ETag. Localized
error handlers also read the request context and return a stable code with the
rendered text. Ordinary assets vary by encoding only. [Startup wiring](../../test/extension/pool-control-service/server/internal/httpsrv/httpsrv.go), [request middleware](../../test/extension/extension-sdk/i18n/http.go), [routes and responses](../../test/extension/pool-control-service/server/internal/httpsrv/handlers.go), and [page assets](../../test/extension/pool-control-service/server/internal/httpsrv/assets.go).

### Catalog delivery and validators

| Surface | Browser catalog delivery |
| --- | --- |
| Status, pool-control, stash, download-agent | Default catalog rides the existing runtime; another selected locale loads a hashed catalog script. |
| Caching-proxy, parser | The prepared HTML embeds the runtime and selected catalog, preserving their self-contained page behavior. |
| Pool aggregator | Renders HTTP and JSON diagnostics through the SDK resolver. CLI messages use `--language` after option parsing, and `YURUNA_LANGUAGE` is an early default when rendering option help. With `auto`, CLI messages consult `LC_ALL`, `LC_MESSAGES`, then `LANG`. |

Sources: [SDK page store](../../test/extension/extension-sdk/i18n/page.go),
[pool page assets](../../test/extension/pool-control-service/server/internal/httpsrv/assets.go),
[stash pages](../../test/extension/stash-service/server/internal/httpsrv/localization.go),
[download pages](../../test/extension/download-agent-service/server/internal/httpsrv/localization.go),
[caching-proxy page](../../test/extension/caching-proxy-service/localization.go),
[parser page](../../test/extension/caching-proxy-parser-service/localization.go), and
[aggregator diagnostics](../../test/extension/pool-aggregator-service/internal/localization/localization.go).

Negotiated representations carry `Content-Language` and `Vary: Accept-Language`.
An ETag identifies the final representation, and a 304 repeats its locale
metadata. Hashed catalog scripts are immutable. Ordinary scripts and styles
keep the same bytes across languages. The caching-proxy landing page assembles
fresh service links on each request and sends `no-store` and locale headers.
[HTTP headers](../../test/extension/extension-sdk/i18n/http.go), [page serving](../../test/extension/extension-sdk/i18n/page.go), [status requests](../../test/service/Invoke-HostServiceRuntime.ps1), and [caching-proxy landing](../../test/extension/caching-proxy-service/landing.go).

| Response | `Cache-Control` | Validator | Locale headers |
| --- | --- | --- | --- |
| Status HTML page | `public, max-age=60, must-revalidate`, with `Last-Modified` | Localized-byte ETag; 304 on match | Yes |
| Status hashed catalog | `public,max-age=31536000,immutable` | Content-hash ETag; 304 on match | No |
| Status script or style | `no-cache` | Content-hash ETag; 304 on match | No |
| Page-store page | `public, max-age=0, must-revalidate` | Localized-byte ETag; 304 on match | Yes |
| Page-store catalog `locale.<hash>.js` | `public, max-age=31536000, immutable` | Content-hash ETag; 304 on match | No |
| Pool-control page | None; `Vary` also names `Accept-Encoding` | Per-encoding ETag; 304 on match | Yes |
| Pool-control catalog `<locale>.<hash>.pool.js` | `public,max-age=31536000,immutable` | Per-encoding ETag; 304 on match | No |
| Caching-proxy landing page | `no-store` | None | Yes |
| Localized messages and errors | `no-store` | Status file errors carry an ETag but never answer 304 | Yes |

Sources: [status request handler](../../test/service/Invoke-HostServiceRuntime.ps1),
[SDK page store](../../test/extension/extension-sdk/i18n/page.go),
[pool page serving](../../test/extension/pool-control-service/server/internal/httpsrv/handlers.go),
[pool page assets](../../test/extension/pool-control-service/server/internal/httpsrv/assets.go),
[caching-proxy landing](../../test/extension/caching-proxy-service/landing.go), and
[aggregator diagnostics](../../test/extension/pool-aggregator-service/internal/localization/localization.go).

Status validates a catalog URL against its current file hash and serves the
same captured bytes used to calculate that hash. A concurrent catalog update
therefore cannot replace the response with different bytes under an immutable
URL; an obsolete hash does not select the replacement catalog.

## Companion project boundaries

Project labels use an additive contract: `descriptionLocalized` or
`displayNameLocalized` accompanies the English scalar. The
[project-label resolver](../../test/modules/Test.SequencePlanner.psm1) looks up
the already resolved canonical tag and falls back to the scalar.
The [operator adapter](../../automation/Yuruna.Globalization.psm1) applies this
contract to command output. The companion
[text-to-SQL sequence](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/test/workload.guest.ubuntu.server.24.k8s.text-to-sql.test.yml)
demonstrates localized sequence and action descriptions. Names, command text,
and sequence references remain stable identifiers.

Sentence steps follow the same contract. A step sentence and the
[phrase library](../../test/sequences/_phrases.yml) sentence it matches are
English source text, like verb names. A sentence step's `descriptionLocalized`
requires its `description`; the
[phrase expander](../../test/modules/Test.StepPhrase.psm1) copies both, with
secrets masked, onto every generated step, and phrase templates may not carry
either. Without a description, the generated label is the masked English
sentence. The guest browser that runs page steps starts with `LANGUAGE=en_US`
in [yuruna-web-browser.sh](../../automation/yuruna-web-browser.sh).

Text-to-SQL uses ASP.NET Core request localization and .NET resource lookup.

```mermaid
sequenceDiagram
    participant index-cshtml as Browser
    participant program-cs as Request localization
    participant index-cshtml-cs as Razor page handler
    participant services as Service diagnostics
    participant service-messages-cs as Resource lookup
    participant service-messages-resx as Localized resources
    index-cshtml->>program-cs: Send culture preferences
    program-cs->>index-cshtml-cs: Set request cultures
    index-cshtml-cs->>services: Run query pipeline
    services->>service-messages-cs: Format diagnostic key
    service-messages-cs->>service-messages-resx: Look up UI culture
    service-messages-resx-->>service-messages-cs: Format string
    service-messages-cs-->>services: Localized diagnostic
    services-->>index-cshtml-cs: Query outcome
    index-cshtml-cs-->>index-cshtml: Render page
```

The six participants group the model, validation, and decision diagnostics
under Service diagnostics and the default and translated `.resx` files under
Localized resources. `Program.cs` supports `en-US`, `pt-BR`, `zh-CN`, and `he-IL`
and defaults to `en-US`. The framework checks `culture` and `ui-culture` query
parameters first, then the `.AspNetCore.Culture` cookie, then
`Accept-Language`. Its header provider sorts the first three entries by quality
before the middleware checks the supported-culture list. The framework matches
.NET culture names and supports parent fallback. `ServiceMessages` selects text with `CurrentUICulture` and formats
arguments with `CurrentCulture`. The app leaves the framework's locale response
header option off. [ASP.NET Core request options](https://github.com/dotnet/aspnetcore/blob/v10.0.0/src/Middleware/Localization/src/RequestLocalizationOptions.cs), [ASP.NET Core header provider](https://github.com/dotnet/aspnetcore/blob/v10.0.0/src/Middleware/Localization/src/AcceptLanguageHeaderRequestCultureProvider.cs).

Sources: companion text-to-SQL
[Program.cs](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Program.cs),
[Razor page handler](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Pages/Index.cshtml.cs),
[project framework](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/text-to-sql-ui.csproj),
[LlmHttpRetry.cs](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Services/LlmHttpRetry.cs),
[SqlValidator.cs](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Services/SqlValidator.cs),
[ILlmClient.cs](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Services/ILlmClient.cs),
[ServiceMessages.cs](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Services/ServiceMessages.cs), and
[resource files](https://github.com/alissonsol/yuruna-project/tree/main/example/text-to-sql/components/frontend/text-to-sql-ui/Services).

The Razor layout declares `lang="en"`. The page and generic orchestrator
errors contain English literals. The resource checker verifies code references,
placeholders, source hashes, and the draft marker in translated resources.
[Razor layout](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Pages/Shared/_Layout.cshtml), [Razor page](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Pages/Index.cshtml), [orchestrator](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Services/AgentOrchestrator.cs), and [resource checker](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/tests/ServiceContracts.Tests/check_messages.py).

The companion website example serves Razor pages with a fixed `lang="en"`
layout. [Website startup](https://github.com/alissonsol/yuruna-project/blob/main/example/website/components/frontend/website/Program.cs), [website layout](https://github.com/alissonsol/yuruna-project/blob/main/example/website/components/frontend/website/Pages/Shared/_Layout.cshtml).

## Translation interchange

The public [exchange module](../../test/modules/Test.LocalizationExchange.psm1)
reads and writes JSON, CSV, and XLIFF 2.0 tables. Entries carry stable IDs,
English source, and translated text; an earlier translation is context rather
than a new answer. Rows cover glossary, style, message, document, and
project-scalar text. The module computes a request digest over each row's
identity, kind, source digest, and English; its answer reader rejects an
unrequested or duplicate row and an answer that alters its English. The XLIFF reader requires version `2.0` and
prohibits DTD processing and external XML resolution. The versioned
[ontology](../ontology/README.md) defines the English concepts translators work
from; glossary rows come from
[globalization/terminology/](../../globalization/terminology/).

The [tooling decision](../../globalization/manifests/tooling-decision.json)
records a provisional requirement for translator interchange and names the
booked native translator's answer as its replacement. Its rationale mentions
XLIFF 2.1; the implemented public codec reads and writes 2.0. After translated
source is placed, [Publish-Localization.ps1](../../tools/Publish-Localization.ps1)
regenerates catalogs, embeddings, and the domain inventory, re-checking each,
then runs the UTF-8, terminology, document-translation, project locale-map,
reference-fixture, and full cross-repository gates. A failing step stops the run;
a missing tool is recorded as a failure and the run continues. `-SkipGate` omits
the cross-repository gate. The project locale-map gate validates each project label map
against the companion repository's source hashes.

### Documentation translations

```mermaid
flowchart LR
    english-documents["English sources"]
    localized-documents["Localized Markdown"]
    doc-translations-json["Translation manifest"]
    test-doc-translation-ps1["Document validator"]
    translation-report["Drift report"]
    english-documents -->|normalized source hashes| test-doc-translation-ps1
    localized-documents -->|files and relative links| test-doc-translation-ps1
    doc-translations-json -->|saved source hashes| test-doc-translation-ps1
    test-doc-translation-ps1 -->|drift and draft counts| translation-report
    %% optional: explicit acceptance of a translation whose file and relative links resolve.
    test-doc-translation-ps1 -.->|accept selected documents| doc-translations-json
```

The source and translated-document boxes each group the framework and companion
project files. The manifest lists 22 accepted `pt-BR` documents across those
repositories. Each row records the source path, localized path, locale, and
English SHA-256 after normalizing the `Last review` footer and verified-download
release tag. The validator checks for missing files or rows, changed source
hashes, and broken relative links. A row with `origin: machine` is reported as a
draft. Explicit `-Accept` updates the record after the translation and its
relative links resolve. `-Accept -Machine` marks the row as a draft. These stored
records concern Markdown review and are separate from request-time catalog
selection. [Document manifest](../../globalization/manifests/doc-translations.json),
[validator](../../tools/Test-DocTranslation.ps1),
[source hash normalization](../../test/modules/Test.LocalizationExchange.psm1),
[framework documents](../pt-BR/), and [project documents](https://github.com/alissonsol/yuruna-project/tree/main/docs/pt-BR).

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.11

[Architecture](../architecture.md) | [Design overview](README.md)
