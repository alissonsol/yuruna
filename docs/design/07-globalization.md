# Globalization

Follow a language preference from the request to the server response, browser controls, and companion project messages.

## Catalog authority and delivery

The [locale manifest](../../globalization/locale-manifest.json) defines
the default `en-US`, the other supported locales `pt-BR`, `zh-CN`, and
`he-IL`, and the aliases each resolver accepts. Hebrew uses right-to-left
layout. Shared plural rules and number separators keep formatting
consistent across runtimes. The compiler also produces `qps-Ploc` for
expansion tests and `qps-Plocm` for mirrored layout tests.

The [compiler](../../tools/Build-MessageCatalog.ps1) checks
[message catalogs](../../globalization/catalogs/) by locale and domain,
validates arguments, and records the results in the
[catalog set](../../globalization/manifests/catalog-set.json).
The diagram groups the PowerShell, Go, and browser files under
[generated/](../../globalization/generated/).

```mermaid
flowchart TD
    locale-manifest-json["locale-manifest.json"] --> build-message-catalog-ps1["Build-MessageCatalog.ps1"]
    globalization-catalogs["catalogs/"] --> build-message-catalog-ps1
    build-message-catalog-ps1 --> globalization-generated["generated/"]
    globalization-generated -->|PowerShell tables| test-catalog-psm1["Test.Catalog.psm1"]
    globalization-generated -->|Go and JavaScript| update-embedded-catalog-ps1["Update-EmbeddedCatalog.ps1"]
    yuruna-i18n-js["yuruna.i18n.js"] --> update-embedded-catalog-ps1
```

[PowerShell](../../test/modules/Test.Catalog.psm1) loads a
`<locale>.<domain>.psd1` table on first use and caches it.
[Update-EmbeddedCatalog](../../tools/Update-EmbeddedCatalog.ps1) builds
service-specific Go registries and packages the [browser kernel](../../globalization/kernel/yuruna.i18n.js)
with the domains each page needs. The [Go renderer](../../test/extension/extension-sdk/i18n/catalog.go)
and browser kernel try the default catalog for a missing translation.
If both lookups fail, the reader sees the message key.

## Locale decisions at boundaries

The [PowerShell resolver](../../test/modules/Test.Locale.psm1) and
[Go resolver](../../test/extension/extension-sdk/i18n/locale.go) record
the requested tag, resolved tag, writing direction, and source of the
decision. The context also carries the UTC time policy, catalog version,
and catalog hash.

A nonblank [configured language](../../config/template/test.config.yml.template)
other than `auto` locks the choice. An unsupported lock still wins.
It selects `en-US` with `config` as the source. Otherwise each resolver
tries the available inputs in order, skipping missing preferences.

```mermaid
flowchart TD
    config-language{"Language locked?"} -->|Supported| locale-context["Locale context"]
    config-language -->|Unsupported| default-locale["en-US"]
    config-language -->|No| user-language{"User match?"}
    %% Optional caller preference
    user-language -.->|Yes| locale-context
    user-language -->|No| accept-language{"Header match?"}
    accept-language -->|Yes| locale-context
    accept-language -->|No| process-culture{"Culture match?"}
    %% Optional caller culture
    process-culture -.->|Yes| locale-context
    process-culture -->|No| default-locale
    default-locale --> locale-context
```

The manifest maps `pt-PT` to `pt-BR` and has no mapping for `pt-AO`.
The resolvers accept a supported tag or an explicit alias, with a
35-character tag limit and a 512-character header limit. They ignore an
oversized header, wildcards, and entries with malformed or zero weights.
Highest quality wins. Ties use ordinal order by resolved tag, then by
requested tag.

| Caller | Inputs and lifetime |
| --- | --- |
| [PowerShell operator](../../automation/Yuruna.Globalization.psm1) | Reads configuration and the process UI culture on first use. Caches the decision for later messages. |
| [Host service](../../test/service/Start-HostServiceListener.ps1) | Rereads the configured language and checks `Accept-Language` for each localized response. |
| [Go HTTP negotiator](../../test/extension/extension-sdk/i18n/http.go) | Combines the service setting with each request's header. Services restrict choices to the catalogs in their binary. |

Both HTTP paths omit a separate user preference and the server process
culture. Pseudo-locales require explicit enablement.

The [automation MCP server](../../test/service/Start-FrameworkMcpServer.ps1) and
[workload MCP server](../../test/service/Start-WorkloadMcpServer.ps1)
use the operator formatter for tool descriptions.

## Status browser exchange

With `language: auto`, a browser asking for `pt-PT` receives
`pt-BR`. The [host service](../../test/service/Start-HostServiceListener.ps1)
uses [Test.Locale](../../test/modules/Test.Locale.psm1) to select the language
and [Test.Catalog](../../test/modules/Test.Catalog.psm1) to escape and fill
the [status page's marked text and attributes](../../test/status/index.html).
It computes the ETag over the localized bytes.

```mermaid
sequenceDiagram
    participant browser as Browser
    participant start-host-service-listener-ps1 as Host service
    participant test-locale-psm1 as Test.Locale
    participant test-catalog-psm1 as Test.Catalog
    participant yuruna-common-js as yuruna.common.js
    participant yuruna-i18n-js as Browser kernel
    browser->>start-host-service-listener-ps1: GET index.html, pt-PT
    start-host-service-listener-ps1->>test-locale-psm1: auto and pt-PT
    test-locale-psm1-->>start-host-service-listener-ps1: pt-BR, ltr, http
    start-host-service-listener-ps1->>test-catalog-psm1: Render pt-BR labels
    test-catalog-psm1-->>start-host-service-listener-ps1: Escaped HTML
    start-host-service-listener-ps1-->>browser: Localized HTML and ETag
    browser->>start-host-service-listener-ps1: GET yuruna.common.js
    start-host-service-listener-ps1-->>browser: Runtime with English
    opt Non-English status page
        browser->>start-host-service-listener-ps1: GET hashed catalog
        start-host-service-listener-ps1-->>browser: Selected JavaScript table
        browser->>browser: Populate YurunaCatalog
    end
    browser->>yuruna-common-js: DOMContentLoaded
    yuruna-common-js->>yuruna-i18n-js: Initialize from document
```

The HTML carries `lang="pt-BR"`, `dir="ltr"`,
`data-yuruna-requested-language="pt-PT"`, and
`data-yuruna-locale-source="http"`. The
[translated script](../../globalization/generated/browser/pt-BR.status.js)
registers messages before [yuruna.common.js](../../test/status/yuruna.common.js)
initializes the [kernel](../../globalization/kernel/yuruna.i18n.js) on page
readiness. The first initialization fixes the locale for dynamic labels
such as Pause and Resume. A transcript without `yuruna.common.js`
receives the language metadata without the extra catalog download.

## Go pages and response caching

The [Go page store](../../test/extension/extension-sdk/i18n/page.go)
prepares variants keyed by page name, resolved tag, requested tag,
and source. A request for `pt-PT` and one for `pt-BR` can share translated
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
    participant negotiator as HTTP negotiator
    participant handlers-go as Pool handlers
    participant assets-go as Asset store
    browser->>negotiator: GET /, pt-PT
    negotiator->>handlers-go: Request with pt-BR
    handlers-go->>assets-go: Select board.html variant
    assets-go-->>handlers-go: Prepared board
    handlers-go->>handlers-go: Set language headers
    handlers-go->>assets-go: Select encoding and ETag
    alt If-None-Match matches
        assets-go-->>browser: 304 with ETag
    else Missing or different ETag
        assets-go-->>browser: 200 with HTML
    end
    opt Diagnostics request
        browser->>negotiator: GET /api/diagnostics
        negotiator->>handlers-go: Request with locale
        handlers-go-->>browser: Localized JSON
    end
```

A second request negotiates independently, including a call to
`/api/diagnostics`. The [pool control MCP registry](../../test/extension/pool-control-service/server/internal/httpsrv/mcp.go)
also exposes diagnostics. Its [route adapter](../../test/extension/extension-sdk/mcp/mcp.go)
passes the incoming context to the wrapped HTTP handler.

### Catalog delivery and validators

Negotiated HTML carries `Content-Language` and `Vary: Accept-Language`,
including on a `304`. The pool control service adds `Vary: Accept-Encoding`
and keeps separate ETags for gzip and uncompressed bytes. A hashed catalog
URL identifies its bytes and can be cached as immutable.

| Surface | Delivery |
| --- | --- |
| [Host status](../../test/service/Start-HostServiceListener.ps1) | English in `yuruna.common.js`, other locales in `<tag>.<hash>.status.js` |
| [Pool control service](../../test/extension/pool-control-service/server/internal/httpsrv/assets.go) | Shared runtime plus `<tag>.<hash>.pool.js` for other locales |
| [Stash service](../../test/extension/stash-service/server/internal/httpsrv/localization.go) and [download agent](../../test/extension/download-agent-service/server/internal/httpsrv/localization.go) | [Shared page support](../../test/extension/extension-sdk/webui/localized.go) adds `locale.<hash>.js` after `common.js` for other locales |
| [Caching proxy](../../test/extension/caching-proxy-service/localization.go) and [parser](../../test/extension/caching-proxy-parser-service/localization.go) | Prepared dashboard HTML includes the kernel and selected messages inline |

The [Syzygy landing page](../../test/extension/caching-proxy-service/lab_dashboard.go)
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
for the same four supported cultures with `en-US` as default. A response
that supplies both SQL and a refusal reason fails validation. Follow the
request from the
[page model](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Pages/Index.cshtml.cs)
through the [orchestrator](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Services/AgentOrchestrator.cs)
and [decision validator](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Services/ISqlGenerator.cs).

```mermaid
sequenceDiagram
    participant browser as Browser
    participant request-localization as ASP.NET localization
    participant index-cshtml-cs as Index page
    participant agent-orchestrator-cs as AgentOrchestrator
    participant sql-decision as SqlDecision
    participant service-messages-cs as ServiceMessages
    browser->>request-localization: Submit question
    request-localization->>index-cshtml-cs: Set request cultures
    index-cshtml-cs->>agent-orchestrator-cs: RunAsync
    agent-orchestrator-cs->>sql-decision: Validate generated decision
    sql-decision->>service-messages-cs: InvalidDecision
    service-messages-cs-->>sql-decision: Localized message
    sql-decision-->>agent-orchestrator-cs: LlmClientException
    agent-orchestrator-cs-->>index-cshtml-cs: Failed generation step
    index-cshtml-cs-->>browser: Page with failure
```

[ServiceMessages](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Services/ServiceMessages.cs)
selects a string by UI culture and formats it with the current culture.
The [agent timeline](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Pages/Index.cshtml)
shows the translated exception in the failed step's note. The summary
still reads `SQL generation failed (LLM/API error).` The
[Text-to-SQL layout](https://github.com/alissonsol/yuruna-project/blob/main/example/text-to-sql/components/frontend/text-to-sql-ui/Pages/Shared/_Layout.cshtml)
and [website layout](https://github.com/alissonsol/yuruna-project/blob/main/example/website/components/frontend/website/Pages/Shared/_Layout.cshtml)
both declare `lang="en"`. Their page labels remain in English.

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

Last review: 2026.12.14

[Architecture](../architecture.md) | [Design overview](README.md)
