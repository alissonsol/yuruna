# Globalization

Trace how a client requests a language, how a server selects a response, and how the browser keeps dynamic text in that language.

## Catalog authority and delivery

The [locale manifest](../../globalization/locale-manifest.json) defines
`en-US` as the default and supports `pt-BR`, `zh-CN`, and `he-IL`.
It supplies aliases, writing direction, plural rules, and number separators.
Hebrew uses right-to-left layout. The generated pseudo-locales `qps-Ploc`
and `qps-Plocm` expose expansion and mirroring problems in tests.

The [compiler](../../tools/Invoke-CatalogCompile.ps1) validates
[message catalogs](../../globalization/catalogs/) by locale and domain,
prepares message arguments, and records the resulting files in the
[catalog set](../../globalization/manifests/catalog-set.json).
The diagram groups the [PowerShell, Go and browser outputs](../../globalization/generated/)
in one directory.

```mermaid
flowchart TD
    locale-manifest["locale-manifest.json"] --> invoke-catalog-compile["Invoke-CatalogCompile.ps1"]
    catalogs["catalogs/"] --> invoke-catalog-compile
    invoke-catalog-compile --> generated["generated/"]
    generated -->|PowerShell tables| test-catalog["Test.Catalog.psm1"]
    generated -->|Go and JavaScript| invoke-catalog-embed["Invoke-CatalogEmbed.ps1"]
    yuruna-i18n["yuruna.i18n.js"] --> invoke-catalog-embed
```

[PowerShell](../../test/modules/Test.Catalog.psm1) loads a
`<locale>.<domain>.psd1` table on first use and caches it.
[Embedding](../../tools/Invoke-CatalogEmbed.ps1) builds service-specific
Go registries and packages the [browser kernel](../../globalization/kernel/yuruna.i18n.js)
with the domains each page needs. The [Go renderer](../../test/extension/extension-sdk/i18n/catalog.go)
and browser kernel try the default catalog if a translated key is
missing. If neither contains it, the reader sees the key.

## Locale decisions at boundaries

The [PowerShell resolver](../../test/modules/Test.Locale.psm1) and
[Go resolver](../../test/extension/extension-sdk/i18n/locale.go) produce a
context with the requested tag, resolved tag, writing direction, and
decision source. The context also records the UTC time policy, catalog
version, and catalog hash. Inputs depend on the caller. A nonblank
[configured language](../../config/template/test.config.yml.template)
other than `auto` locks the choice. An unsupported lock selects
`en-US` and keeps `config` as the source.

```mermaid
flowchart TD
    config-language{"Config lock?"} -->|Yes| locale-context["Locale context"]
    config-language -->|No| user-language{"User match?"}
    %% Optional caller input
    user-language -.->|Yes| locale-context
    user-language -->|No| accept-language{"Header match?"}
    accept-language -->|Yes| locale-context
    accept-language -->|No| process-culture{"Culture match?"}
    %% Optional caller input
    process-culture -.->|Yes| locale-context
    process-culture -->|No| default-locale["en-US"]
    default-locale --> locale-context
```

A tag must match a supported locale or an explicit alias. For example,
`pt-PT` maps to `pt-BR`, while `pt-AO` has no mapping. The manifest limits
tags to 35 characters and the header to 512. An oversized header supplies no
preference. Both resolvers ignore wildcards and entries with malformed or
zero weights. They prefer the highest quality and break ties by resolved
tag, then requested tag, in ordinal order.

| Boundary | Inputs and lifetime |
| --- | --- |
| [PowerShell operator](../../automation/Yuruna.Globalization.psm1) | Reads configuration and the process UI culture on first use. Caches the decision for subsequent messages. |
| [Host service](../../test/service/Invoke-HostServiceRuntime.ps1) | Reads the configured language and the request's `Accept-Language` for each localized response. |
| [Go HTTP negotiator](../../test/extension/extension-sdk/i18n/http.go) | Combines service configuration with each request's header and limits choices to available catalogs. |

These HTTP paths supply neither a separate user preference nor the
server's process culture. Pseudo-locales require explicit enablement.
The [automation MCP server](../../test/service/Start-McpServer.ps1) and
[workload MCP server](../../test/service/Start-WorkloadMcpServer.ps1)
use the operator formatter for tool descriptions.

## Status browser exchange

Suppose `language: auto` and the browser sends
`Accept-Language: pt-PT`. The [host service](../../test/service/Invoke-HostServiceRuntime.ps1)
resolves the request to `pt-BR`, fills the
[status page's marked text and attributes](../../test/status/index.html),
and hashes the localized HTML for its ETag.

```mermaid
sequenceDiagram
    participant browser as Browser
    participant host-service as Host service
    participant test-locale as Test.Locale
    participant yuruna-common as yuruna.common.js
    browser->>host-service: GET index.html, pt-PT
    host-service->>test-locale: auto and pt-PT
    test-locale-->>host-service: pt-BR, ltr, http
    host-service-->>browser: Localized HTML and ETag
    browser->>host-service: GET yuruna.common.js
    host-service-->>browser: Runtime with English
    opt Non-English status page
        browser->>host-service: GET hashed catalog
        host-service-->>browser: Selected JavaScript table
        browser->>browser: Register translated messages
    end
    browser->>yuruna-common: DOMContentLoaded
    yuruna-common->>yuruna-common: Read document locale
```

The HTML carries `lang="pt-BR"`, `dir="ltr"`,
`data-yuruna-requested-language="pt-PT"` and
`data-yuruna-locale-source="http"`. The
[server-side formatter](../../test/modules/Test.Catalog.psm1) escapes
catalog text before inserting it into the page.
[`yuruna.common.js`](../../test/status/yuruna.common.js) initializes the
[kernel](../../globalization/kernel/yuruna.i18n.js) from the document.
The [translated script](../../globalization/generated/browser/pt-BR.status.js)
registers its messages before the page handles `DOMContentLoaded`. The
first initialization fixes the locale for dynamic labels such as Pause
and Resume.

The host inserts the extra script only on non-English pages that load
`yuruna.common.js`. A transcript without that script receives the language
metadata without a catalog download.

## Go pages and response caching

The [Go page store](../../test/extension/extension-sdk/i18n/page.go)
prepares variants keyed by page name, resolved tag, requested tag, and
source. A request for `pt-PT` and one for `pt-BR` can share translated
text while carrying different request metadata. A page lookup selects
the matching representation before the handler checks `If-None-Match`.

<a id="pool-control-request-context"></a>

### Pool control service request context

At startup, the [pool control service](../../test/extension/pool-control-service/server/internal/httpsrv/httpsrv.go)
builds a [negotiator](../../test/extension/pool-control-service/server/internal/httpsrv/i18nwire.go)
and prepares its pages. [Middleware](../../test/extension/extension-sdk/i18n/http.go)
attaches the locale to each request. The [handlers](../../test/extension/pool-control-service/server/internal/httpsrv/handlers.go)
set language headers for the localized page or diagnostics response.
The [asset store](../../test/extension/pool-control-service/server/internal/httpsrv/assets.go)
selects the encoding and ETag.

```mermaid
sequenceDiagram
    participant browser as Browser
    participant negotiator as Negotiator
    participant handlers as HTTP handlers
    participant assets as Asset store
    browser->>negotiator: GET /
    negotiator->>handlers: Request with locale
    handlers->>assets: Select board variant
    assets-->>handlers: Prepared board
    handlers->>handlers: Set language headers
    handlers->>assets: Negotiate encoding
    alt If-None-Match matches
        assets-->>browser: 304 with ETag
    else New representation
        assets-->>browser: 200 with HTML
    end
    opt Diagnostics request
        browser->>negotiator: GET /api/diagnostics
        negotiator->>handlers: Request with locale
        handlers-->>browser: Localized JSON
    end
```

The [pool control MCP registry](../../test/extension/pool-control-service/server/internal/httpsrv/mcp.go)
also exposes diagnostics. Its [route adapter](../../test/extension/extension-sdk/mcp/mcp.go)
passes the incoming context to the wrapped HTTP handler.

### Catalog delivery and validators

Negotiated HTML carries `Content-Language` and `Vary: Accept-Language`,
including on a `304`. The pool control service adds `Vary: Accept-Encoding` and keeps
distinct ETags for gzip and uncompressed bytes. A hashed catalog URL
already identifies its bytes, so it can be cached as immutable.

| Surface | Delivery |
| --- | --- |
| [Host status](../../test/service/Invoke-HostServiceRuntime.ps1) | English in `yuruna.common.js`, other locales in `<tag>.<hash>.status.js` |
| [Pool control service](../../test/extension/pool-control-service/server/internal/httpsrv/assets.go) | Shared runtime plus `<tag>.<hash>.pool.js` for other locales |
| [Stash](../../test/extension/stash-service/server/internal/httpsrv/localization.go) and [download agent](../../test/extension/download-agent-service/server/internal/httpsrv/localization.go) | [Shared page support](../../test/extension/extension-sdk/webui/localized.go) adds `locale.<hash>.js` after `common.js` for other locales |
| [Caching proxy](../../test/extension/caching-proxy-service/localization.go) and [parser](../../test/extension/caching-proxy-parser-service/localization.go) | Prepared dashboard HTML includes the kernel and selected messages inline |

The [Syzygy landing page](../../test/extension/caching-proxy-service/landing.go)
renders on each request with `Cache-Control: no-store`. Its Storage section
translates labels and missing-value messages while escaping the actual
paths and account names. The
[pool aggregator](../../test/extension/pool-aggregator-service/internal/localization/localization.go)
keeps the JSON error `code` stable and translates the `error` text.

## Companion project boundaries

A [website guest sequence](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/workload.guest.ubuntu.server.26.k8s.website.page.ssh.yml)
pairs `description` with `descriptionLocalized`.
The [sequence engine](../../test/modules/Test.SequenceEngine.psm1) calls
the operator formatter to show a description. The [planner](../../test/modules/Test.SequencePlanner.psm1)
selects the exact resolved tag and falls back to the English scalar. A translated
description leaves the authored `step` unchanged. For example, the
[phrase parser](../../test/modules/Test.StepPhrase.psm1) still receives
`expect heading 'Privacy'` when testing the English website.

The Text-to-SQL web app has its own
[ASP.NET request localization](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Program.cs)
for the same four supported cultures with `en-US` as default. The diagram
follows an invalid model decision from the
[page model](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Pages/Index.cshtml.cs)
through the [orchestrator](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Services/AgentOrchestrator.cs)
and [decision validator](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Services/ILlmClient.cs).

```mermaid
sequenceDiagram
    participant browser as Browser
    participant request-localization as ASP.NET
    participant index as Razor page
    participant agent-orchestrator as AgentOrchestrator
    participant llm-decision as LlmDecision
    participant service-messages as ServiceMessages
    browser->>request-localization: Submit question
    request-localization->>index: Set request cultures
    index->>agent-orchestrator: RunAsync
    agent-orchestrator->>llm-decision: Validate decision
    llm-decision->>service-messages: InvalidDecision
    service-messages-->>llm-decision: Localized message
    llm-decision-->>agent-orchestrator: LlmClientException
    agent-orchestrator-->>index: Failed generation step
    index-->>browser: Page with failure
```

[ServiceMessages](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Services/ServiceMessages.cs)
selects a string by UI culture and formats it with the current culture.
The [agent timeline](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Pages/Index.cshtml)
shows the localized exception in the failed step's note. The
[Text-to-SQL layout](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Pages/Shared/_Layout.cshtml)
and [website layout](https://github.com/alissonsol/yuruna-project/blob/main/example/website/components/frontend/website/Pages/Shared/_Layout.cshtml)
both declare `lang="en"`. Service message localization leaves the page
labels in English.

## Translation interchange

The [exchange module](../../test/modules/Test.LocalizationExchange.psm1)
matches answers against `request.json`. It reads JSON, CSV, or XLIFF 2.0
tables and handles translated documents as whole files. It rejects
duplicate rows, unrequested answers, and edits to source text. Blank
answers leave the requested translations open.

[Project map validation](../../tools/Invoke-ProjectLocaleMap.ps1)
checks the English source of each translated field against its
[recorded hash](https://github.com/alissonsol/yuruna-project/blob/main/globalization/project-locale-source-hashes.json)
by path, field, and locale. [Publication](../../tools/Publish-Localization.ps1)
compiles and embeds the catalogs and runs the translation checks.

### Documentation translations

The [document manifest](../../globalization/manifests/doc-translations.json)
records repository, source path, locale, translated path and source digest.
[Document validation](../../tools/Test-DocTranslation.ps1) checks both
repositories after normalizing the review footer and verified-download
release tags. A source change flags the translation for review. Explicit
acceptance advances the digest. An `origin` of `machine` identifies a draft.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.13

[Architecture](../architecture.md) | [Design overview](README.md)
