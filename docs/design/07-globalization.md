# Globalization
This page shows how the server selects a language and how the browser uses the same language for each control.

## Message catalogs

A locale gives the language, the direction of the text, and the rules for numbers and plural forms.
The locale manifest gives PowerShell, Go, and JavaScript the same rules.
For example, the same number is `1.234,5` for `pt-BR` and `1,234.5` for `en-US`.

```mermaid
flowchart TD
    catalogs["catalogs/"] --> build-message-catalog-ps1["Build-MessageCatalog.ps1"]
    locale-manifest-json["locale-manifest.json"] --> build-message-catalog-ps1
    build-message-catalog-ps1 --> generated-powershell["generated/powershell/"]
    build-message-catalog-ps1 --> generated-browser["generated/browser/"]
    build-message-catalog-ps1 --> generated-go-catalog["generated/go/catalog/"]
    generated-browser --> update-embedded-catalog-ps1["Update-EmbeddedCatalog.ps1"]
    generated-go-catalog --> update-embedded-catalog-ps1
```

Each catalog contains messages for one locale and one domain, for example `pt-BR` and `status`.
The compiler compares the keys and placeholders with the English source.
PowerShell reads the `.psd1` tables directly.
`Update-EmbeddedCatalog.ps1` puts the applicable tables in each Go service and browser script.

If a message key is missing, the message formatters try the English catalog.
If the English catalog also has no entry, the formatters show the key.
For HTML, `ConvertTo-CatalogHtml` makes sure that the selected catalog has each key in the markup.
A missing key causes an error.

**Sources**

- `framework/localization/locale-manifest.json`
- `framework/localization/catalogs/en-US/status.json` and `framework/localization/catalogs/pt-BR/status.json`
- `framework/tools/Build-MessageCatalog.ps1` and `framework/tools/Update-EmbeddedCatalog.ps1`
- `framework/runner/modules/Test.Catalog.psm1`
- `framework/runner/extension/extension-sdk/i18n/catalog.go`
- `framework/localization/kernel/yuruna.i18n.js`

## Locale selection

The default locale is `en-US`.
The other locales are `pt-BR`, `zh-CN`, and `he-IL`.
Hebrew text goes from right to left.
For tests, the host service can also use `qps-Ploc` for long text and `qps-Plocm` for right-to-left text.

The resolver reads the `language` setting first.
For `auto` or an empty setting, it uses the first available match.
For all other values, the resolver ignores the other inputs.
If the manifest has no entry for the specified tag or alias, the resolver selects `en-US` and keeps `config` as the source.

```mermaid
flowchart TD
    config-language{"ConfigLanguage"} -->|Tag or alias| resolved-tag["ResolvedTag"]
    config-language -->|Unknown tag| default["en-US"]
    config-language -->|Auto or empty| user-language{"UserLanguage"}
    user-language -.->|Optional match| resolved-tag
    user-language -->|No match| accept-language{"Accept-Language"}
    accept-language -->|Header match| resolved-tag
    accept-language -->|No match| process-culture{"ProcessCulture"}
    process-culture -.->|Optional match| resolved-tag
    process-culture -->|No match| default
    default --> resolved-tag
```

In `Accept-Language`, the resolver selects the available locale with the highest `q` value.
If `q` is missing, the resolver uses `1`.
It ignores `*` and entries with `q=0` or incorrect `q` values.
For equal values, it compares the selected tags, then the tags from the header.
It uses an ordinal comparison for each pair.

| Caller | Inputs for `auto` | When the caller selects the locale |
| --- | --- | --- |
| PowerShell command | The process setting `CurrentUICulture` | At the first operator message |
| Host service | The `Accept-Language` header | For each request for a page |
| Pool control service | The same header and the catalogs in the service | For each request |

The user setting and the process language are optional inputs.
The callers in the table do not supply a user setting.
The HTTP services ignore the language of the server process.

**Sources**

- `config/template/test.config.yml.template`
- `framework/localization/locale-manifest.json`
- `framework/runner/modules/Test.Locale.psm1` and `framework/automation/Yuruna.Globalization.psm1`
- `operate/service/Start-HostServiceListener.ps1`
- `framework/runner/extension/extension-sdk/i18n/locale.go` and `framework/runner/extension/extension-sdk/i18n/http.go`
- `framework/runner/extension/pool-control-service/server/internal/httpsrv/i18nwire.go`

## Host status page

In this example, the host uses `language: auto` and the browser sends `Accept-Language: pt-PT`.
The host service selects `pt-BR` because the manifest gives `pt-PT` as an alias.
It puts the label `Pausa após o ciclo` on the button with the key `status.pause_after_cycle`.

```mermaid
sequenceDiagram
    participant browser as Browser
    participant start-host-service-listener as Host service
    participant test-locale-psm1 as Test.Locale
    participant test-catalog-psm1 as Test.Catalog
    participant yuruna-common-js as yuruna.common.js
    participant yuruna-i18n-js as YurunaI18n
    browser->>start-host-service-listener: GET /index.html, pt-PT
    start-host-service-listener->>test-locale-psm1: auto and pt-PT
    test-locale-psm1-->>start-host-service-listener: pt-BR, ltr, http
    start-host-service-listener->>test-catalog-psm1: ConvertTo-CatalogHtml for pt-BR
    test-catalog-psm1-->>start-host-service-listener: HTML with labels
    start-host-service-listener-->>browser: HTML, Content-Language pt-BR
    browser->>start-host-service-listener: GET /yuruna.common.js
    start-host-service-listener-->>browser: Script with English catalog
    browser->>start-host-service-listener: GET pt-BR catalog
    start-host-service-listener-->>browser: pt-BR.status.js
    browser->>yuruna-common-js: DOMContentLoaded
    yuruna-common-js->>yuruna-i18n-js: init(document)
    yuruna-i18n-js-->>yuruna-common-js: pt-BR
```

The HTML gives the browser `lang="pt-BR"` and `dir="ltr"`.
The attributes `data-yuruna-requested-language` and `data-yuruna-locale-source` keep the initial tag (`pt-PT`) and the source (`http`).
The URL `/pt-BR.<hash>.status.js` changes when the catalog changes.
For English, `yuruna.common.js` contains all the necessary messages.

`YurunaI18n.init` reads the language from the page at startup.
When the operator selects the button during a cycle, `updatePauseButton` uses `status.cycle_resume_action` to change the label to `Continuar`.
The initial label and the new label use the same locale.

**Sources**

- `operate/service/Start-HostServiceListener.ps1`
- `framework/runner/modules/Test.Locale.psm1` and `framework/runner/modules/Test.Catalog.psm1`
- `framework/runner/status/index.html` and `framework/runner/status/yuruna.common.js`
- `framework/runner/status/pt-BR.status.js` and `framework/localization/kernel/yuruna.i18n.js`

<a id="pool-control-request-context"></a>

## Pool control service

At startup, the pool control service prepares the HTML for each possible locale selection.
For each request, the Go middleware puts the selected locale in the request context.
In this example, the browser sends `Accept-Language: he`.
The `If-None-Match` header contains the `ETag` of a previous copy.

```mermaid
sequenceDiagram
    participant browser as Browser
    participant http-go as HTTP middleware
    participant handlers-go as HTTP handlers
    participant assets-go as Page assets
    participant diagnostics-go as Diagnostics
    browser->>http-go: GET /, he, If-None-Match
    http-go->>handlers-go: Request with he-IL
    handlers-go->>assets-go: Select page
    assets-go-->>handlers-go: Prepared page
    handlers-go->>assets-go: serveAsset
    alt ETag match
        assets-go-->>browser: 304, Content-Language he-IL
    else No ETag match
        assets-go-->>browser: 200, HTML, he-IL
    end
    opt Diagnostics request
        browser->>http-go: GET /api/diagnostics, he
        http-go->>handlers-go: Request with he-IL
        handlers-go->>diagnostics-go: collectDiagnostics with he-IL
        diagnostics-go-->>handlers-go: Report with messages
        handlers-go-->>browser: JSON, Content-Language he-IL
    end
```

The `ETag` identifies the bytes of the selected page.
The service uses different values for the page with and without gzip compression.
The headers include `Content-Language` and `Vary` for `200` and `304`.
The `Vary` fields tell the cache to compare `Accept-Language` and `Accept-Encoding` before it uses a copy.
For example, an English `ETag` cannot give a `304` for the Hebrew page.

For a request for diagnostics, the service selects the language again.
A client that sends the same header gets the same locale for the page and the diagnostic messages.

**Sources**

- `framework/runner/extension/extension-sdk/i18n/http.go`
- `framework/runner/extension/pool-control-service/server/internal/httpsrv/httpsrv.go`
- `framework/runner/extension/pool-control-service/server/internal/httpsrv/i18nwire.go`
- `framework/runner/extension/pool-control-service/server/internal/httpsrv/handlers.go`
- `framework/runner/extension/pool-control-service/server/internal/httpsrv/assets.go`
- `framework/runner/extension/pool-control-service/server/internal/httpsrv/diagnostics.go`

## Project messages

The runner uses the selected tag to read `descriptionLocalized`.
If the map has no entry for this tag, the runner shows `description`.
The test step stays the same in each language.
For example, the website test uses `expect heading 'Privacy'` when the operator reads the instructions in Portuguese.

The Text-to-SQL application uses ASP.NET to select the language for each request.
`ServiceMessages` uses `CurrentUICulture` for the message and `CurrentCulture` for the values.
The HTML layout keeps `lang="en"`.

**Sources**

- `framework/runner/modules/Test.SequenceEngine.psm1` and `framework/runner/modules/Test.SequencePlanner.psm1`
- `framework/automation/Yuruna.Globalization.psm1`
- `yuruna-project/example/website/test/workload.guest.ubuntu.server.26.k8s.website.page.ssh.yml`
- `yuruna-project/example/text-to-sql/components/frontend/text-to-sql-ui/Program.cs`
- `yuruna-project/example/text-to-sql/components/frontend/text-to-sql-ui/Services/ServiceMessages.cs`
- `yuruna-project/example/text-to-sql/components/frontend/text-to-sql-ui/Pages/Shared/_Layout.cshtml`

## Translation interchange

`Test.LocalizationExchange.psm1` compares the rows in a translation with `request.json`.
It reads JSON, CSV, and XLIFF 2.0 tables.
It rejects rows with the same identifier, unknown identifiers, and changes to the English source.
If the translation is empty, the row stays open.
Each document uses one file.

The selection of XLIFF in `tooling-decision.json` is temporary.
The translator can select a different format.
The tools for documents and projects compare the hashes of the English sources with the recorded hashes.
A difference identifies a translation for review.

**Sources**

- `framework/runner/modules/Test.LocalizationExchange.psm1`
- `framework/localization/manifests/tooling-decision.json` and `framework/localization/manifests/doc-translations.json`
- `framework/tools/Test-DocTranslation.ps1` and `framework/tools/Invoke-ProjectLocaleMap.ps1`
- `yuruna-project/globalization/project-locale-source-hashes.json`

---

[Architecture](../architecture.md) · [Design overview](README.md)
