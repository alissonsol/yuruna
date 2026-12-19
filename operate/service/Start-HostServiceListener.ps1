<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42e0b38b-31d7-437e-bc6b-f7a324adb32c
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna host service runtime
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
.ICONURI
.EXTERNALMODULEDEPENDENCIES
.REQUIREDSCRIPTS
.EXTERNALSCRIPTDEPENDENCIES
.RELEASENOTES
.PRIVATEDATA
#>

#requires -version 7

<#
.SYNOPSIS
    The HTTP runtime of the host service and the Syzygy service: the listener,
    its request loop and every route.

.DESCRIPTION
    Operators start the service with operate/service/Start-HostService.ps1. It
    gets the parameter values and writes a one-line command to
    <runtime>/.host-service.ps1. That command calls this script with those values.
    The service starts the command in a detached pwsh process. The ownership
    check, the runner and the installers use the command path to identify the
    server.

    This is a script rather than a module on purpose: the route handlers and
    the helper functions they call share the request loop's script-scope state
    (the listener, the pending body reads, the caches), which a module would
    split into separate session states.

.PARAMETER Port
    TCP port the listener binds on every interface.
.PARAMETER StatusDir
    The served framework/runner/status directory.
.PARAMETER RuntimeDir
    The owning runtime directory (server.pid, status.json, control files).
.PARAMETER LogDir
    The per-cycle log root.
.PARAMETER RepoRoot
    The framework checkout the service serves and imports its modules from.
.PARAMETER ServerHostPlatform
    The host platform the parent detected; may be empty.
.PARAMETER ServerConfigPath
    The caller-selected test.config.yml used by configuration views, saves,
    performance history limits and watchdog bounds.
.PARAMETER WorkerRoot
    Where the detached workers' entry points resolve from; the repository in
    production.
.PARAMETER Role
    Host serves every route. Syzygy serves only what hosts joining the lab and
    the service VMs it builds need: the configuration, credential and alias
    reads of a join, the framework archives and source files a service VM
    builds from, the CA, the reachability probe, the host registration and the
    identity at /syzygy.json. A Syzygy listener holds no runner state, so the
    pool never mistakes the machine for a test host.
.PARAMETER StateDir
    Where this listener keeps its own liveness lease and error log. Defaults to
    RuntimeDir; the Syzygy service passes a folder of its own, so it can run
    beside the host service of the same checkout.
#>

param(
    [int]$Port,
    [string]$StatusDir,
    [string]$RuntimeDir,
    [string]$LogDir,
    [string]$RepoRoot,
    [string]$ServerHostPlatform,
    [string]$ServerConfigPath,
    [string]$WorkerRoot,
    [ValidateSet('Host', 'Syzygy')][string]$Role = 'Host',
    [string]$StateDir
)

$ErrorActionPreference = 'Stop'
# Every configuration view and save follows the file selected by the runner.
# The checkout default applies only when no configuration path was supplied.
Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.Configuration.psm1') -Global -DisableNameChecking -ErrorAction Stop
$serverConfigPath = Get-YurunaConfigPath -ID test-config -RepoRoot $repoRoot -Path $serverConfigPath
$testConfigFile = $serverConfigPath
$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add("http://*:$Port/")
# Test-IPAddress and Get-CachingProxyServicePort are used to validate
# vmStart.cachingProxyIPAddress at save time in /control/test-config. Detached
# server runspace is fresh -- import the module that exports them.
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.VMUtility.psm1') -Force -DisableNameChecking -Verbose:$false -ErrorAction SilentlyContinue
# Invoke-CachingProxyServiceProbe (used by /control/test-caching-proxy-service) lives in
# Test.CachingProxy.psm1. The parent process imports it for its startup
# probe, but the detached child has its own fresh runspace.
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.CachingProxy.psm1') -Force -DisableNameChecking -Verbose:$false -ErrorAction SilentlyContinue
# The guest-channel key and its proofs answer /livecheck?nonce=.
Import-Module (Join-Path $repoRoot 'framework/automation/Yuruna.Common.psm1') -DisableNameChecking -Verbose:$false -ErrorAction SilentlyContinue
# Read operation-specific values from the configuration mappings returned by the module.
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.Config.psm1')      -Force -DisableNameChecking -Verbose:$false -ErrorAction SilentlyContinue
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.TemplateReconciliation.psm1') -Force -DisableNameChecking -Verbose:$false -ErrorAction Stop
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.PerformanceAggregate.psm1') -Force -DisableNameChecking -Verbose:$false -ErrorAction Stop
# Status negotiation uses the same canonical-tag, alias, qvalue and
# provenance implementation as every command/service boundary. The page then
# narrows only the supported set to the catalog assets it actually ships.
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.Locale.psm1')      -Force -DisableNameChecking -Verbose:$false -ErrorAction Stop
# Directory listings and localized plain-text errors are generated by this
# PowerShell service rather than by the browser, so they use the same compiled
# status catalog and typed number formatter as other PowerShell surfaces.
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.Catalog.psm1')     -Force -DisableNameChecking -Verbose:$false -ErrorAction Stop
# Get-PoolStorageServerName (used by /control/host-aliases) shares the
# networkStorage path grammar with the mount code, so the alias endpoint
# and the mount can never disagree on which token is the server name.
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.PoolStorage.psm1') -Force -DisableNameChecking -Verbose:$false -ErrorAction SilentlyContinue
# Test-ConfigSyncProof / Protect-ConfigSyncCredential (used by
# /control/vault-credential) live with their client-side counterparts in
# one module so the two ends of the shared-token envelope cannot drift.
# Test.Extension supplies Import-Extension for the lazy authentication-
# extension load inside that route.
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.HostConfigSync.psm1') -Force -DisableNameChecking -Verbose:$false -ErrorAction SilentlyContinue
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.Extension.psm1')      -Force -DisableNameChecking -Verbose:$false -ErrorAction SilentlyContinue
# Get-RunnerInstanceState is the single tested implementation of the
# runner PID + StartTime-sidecar identity check; the runner-status and
# start-cycle handlers call it via Test-RunnerAlive below instead of
# each re-deriving that logic. This detached server has its own runspace,
# so the module must be imported here for the command to resolve.
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.SingleInstance.psm1') -Force -DisableNameChecking -Verbose:$false -ErrorAction SilentlyContinue
# Get-YurunaHostBootTimeUtc, read once below for runner-status's lastExit.
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.Recovery.psm1') -DisableNameChecking -Verbose:$false -ErrorAction SilentlyContinue
# Get-HostStorageFact answers /control/host-facts' storage figures. It lives
# in a module because the counting rule it implements -- one figure per space
# pool, permanent devices only -- is platform-specific enough to be worth
# testing directly, which a handler body inside this listener loop is not.
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.HostFacts.psm1') -Force -DisableNameChecking -Verbose:$false -ErrorAction SilentlyContinue
# Unix hosts expose native memory gauges on this listener, using bounded
# reads instead of requiring a second daemon and firewall port.
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.HostMemoryMetrics.psm1') -Force -DisableNameChecking -Verbose:$false -ErrorAction SilentlyContinue
# See https://yuruna.link/42e5cdfd-0045
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.StateFile.psm1')          -Force -DisableNameChecking -Verbose:$false -ErrorAction SilentlyContinue
# Update-StatusDocumentField: the pause routes stamp status.json under the
# shared status-file lock the runner's writes hold.
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.Status.psm1')             -Force -DisableNameChecking -Verbose:$false -ErrorAction SilentlyContinue
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.SingleFlightLock.psm1')   -Force -DisableNameChecking -Verbose:$false -ErrorAction SilentlyContinue
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.CriticalRecord.psm1')     -Force -DisableNameChecking -Verbose:$false -ErrorAction SilentlyContinue
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.InnerSpawn.psm1')         -Force -DisableNameChecking -Verbose:$false -ErrorAction SilentlyContinue
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.HostOperationJournal.psm1')  -Force -DisableNameChecking -Verbose:$false -ErrorAction SilentlyContinue
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.HostRepair.psm1')        -Force -DisableNameChecking -Verbose:$false -ErrorAction SilentlyContinue
# Stop on failure: the control route guard table lives there, and a listener
# without it would leave every state-changing route unguarded.
Import-Module (Join-Path $repoRoot 'framework/runner/modules/Test.HostControlRoute.psm1') -Force -DisableNameChecking -Verbose:$false -ErrorAction Stop
# --- REGION: Secret file policy
# See https://yuruna.link/42185271-000d
# File and archive routes share these shapes, including derived secret files.
$secretNameShapes = @('*.snapshot.json', '*.snapshot.*.json', '*.backup', '*.bak', '*.tmp',
    'host-repair/*', '*/host-repair/*', '*host-operation.journal*',
    '*host-operation.lock', '*host-operation.admission.lock', '*.record', '*.record.prev',
    '*.handshake.json', '*.hop.json', '*.ack.json', '*.key', '*.credential', '*.cred', '*.pfx', '*.p12',
    '*-key', '*_key', '*_rsa', '*_ecdsa', '*_ed25519', '*_dsa', '*.ppk',
    'host-config-ca', 'host-config-ca/*', '*/host-config-ca', '*/host-config-ca/*')

# --- REGION: Served source files
# See https://yuruna.link/42185271-000d
# The repository mount serves what git lists in each checkout; the denylists still apply.
$script:ServedSourceCache = @{}
function Get-ServedSourceSet {
    param([Parameter(Mandatory)][string]$Root, [switch]$Refresh)
    if (-not $script:ServedSourceCache) { $script:ServedSourceCache = @{} }
    $cached = $script:ServedSourceCache[$Root]
    if ($cached) {
        $age = $cached.Watch.Elapsed.TotalSeconds
        if ((-not $Refresh -and $age -lt 30) -or ($Refresh -and $age -lt 2)) { return $cached }
    }
    $comparer = if ($IsLinux) { [StringComparer]::Ordinal } else { [StringComparer]::OrdinalIgnoreCase }
    $set = [System.Collections.Generic.HashSet[string]]::new($comparer)
    $available = $false
    try {
        $psi = [System.Diagnostics.ProcessStartInfo]::new('git')
        foreach ($argument in @('-C', $Root, 'ls-files', '-z', '--cached', '--others', '--exclude-standard')) { $psi.ArgumentList.Add($argument) }
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $psi.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
        $gitProcess = [System.Diagnostics.Process]::Start($psi)
        $listing = $gitProcess.StandardOutput.ReadToEndAsync()
        $null = $gitProcess.StandardError.ReadToEndAsync()
        if ($gitProcess.WaitForExit(10000) -and $gitProcess.ExitCode -eq 0) {
            foreach ($name in $listing.Result.Split([char]0)) { if ($name) { $null = $set.Add($name) } }
            $available = $true
        } else {
            try { $gitProcess.Kill($true) } catch { $null = $_ }
        }
    } catch { $available = $false }
    $entry = @{ Set = $set; Available = $available; Watch = [System.Diagnostics.Stopwatch]::StartNew() }
    $script:ServedSourceCache[$Root] = $entry
    return $entry
}
function Test-ServedSourceFile {
    # True or false when git answered for Root; null when the denylists decide alone.
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Relative)
    $entry = Get-ServedSourceSet -Root $Root
    if (-not $entry.Available) { return $null }
    if ($entry.Set.Contains($Relative)) { return $true }
    $entry = Get-ServedSourceSet -Root $Root -Refresh
    if (-not $entry.Available) { return $null }
    return $entry.Set.Contains($Relative)
}
# Ignored files the repository mount still serves, each published there on
# purpose: the project archive an AmisAd checkout publishes for manual runs.
$servedArtifacts = @('project-poc.tar.gz')
$stepPauseFile  = Join-Path $runtimeDir 'control.step-pause'
$cyclePauseFile = Join-Path $runtimeDir 'control.cycle-pause'
# The lab hold is machine-initiated, not an operator pause: the cycle's
# lab-health gate raises it while a service the host had been reaching is away.
# The service only ever CLEARS it (start-cycle) or hands the gate a release
# request; raising one from here would park a cycle on a verdict nothing probed.
$labHoldFile        = Join-Path $runtimeDir 'control.lab-hold'
$labHoldReleaseFile = Join-Path $runtimeDir 'control.lab-hold-release'
$statusJsonFile = Join-Path $runtimeDir 'status.json'
if ([string]::IsNullOrWhiteSpace($StateDir)) { $StateDir = $runtimeDir }
$serverLogFile  = Join-Path $StateDir 'server.err'
# A Syzygy listener answers only these routes; every other path is 404, as if
# the route did not exist. GET-only routes refuse other methods with 405.
$syzygyRole = $Role -eq 'Syzygy'
$syzygyServiceName = 'yuruna-syzygy-service'
$syzygyReadRoute = @('livecheck', 'syzygy.json', 'ca.crt', 'archive-digest', 'yuruna-archive.tar.gz',
    'yuruna-project-archive.tar.gz', 'control/test-config', 'control/host-aliases', 'control/vault-credential',
    'runtime/host.registration.json')
# --- REGION: Resolve detached worker entry points
# See https://yuruna.link/42e220c4-001c
$hostRepairEntry        = Join-Path $workerRoot 'operate/lab/Invoke-HostRepair.ps1'
$hostDiagnosticWorker    = Join-Path $workerRoot 'framework/runner/modules/Invoke-HostDiagnosticWorker.ps1'
$startCycleWorker        = Join-Path $workerRoot 'framework/runner/modules/Invoke-CycleRequestWorker.ps1'
$diagScriptPath          = Join-Path $workerRoot 'framework/automation/Get-SystemDiagnostic.ps1'
$startCycleCleanupScript = Join-Path $workerRoot 'operate/Remove-TestVM.ps1'
$startCycleRunnerScript  = Join-Path $workerRoot 'operate/Start-TestRunner.ps1'
$hostRepairStateUrl     = '/runtime/host-repair.state.json'
$startCycleStateUrl      = '/runtime/start-cycle.state.json'
$hostUpdateStateUrl      = '/runtime/host-update.state.json'
# What the private state root must never be inside of: everything this
# server hands out.
$servedRootSet = @($repoRoot, $statusDir, $runtimeDir, $logDir)
# --- REGION: Helpers
# See https://yuruna.link/42e5cdfd-0045
function Write-ServerErr {
    param([string]$msg)
    try {
        foreach ($path in @($serverLogFile, "$serverLogFile.old")) {
            if (Test-Path -LiteralPath $path) {
                $item = Get-Item -LiteralPath $path -Force
                if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return }
            }
        }
        if ((Test-Path -LiteralPath $serverLogFile) -and ((Get-Item -LiteralPath $serverLogFile).Length -gt 1MB)) {
            Move-Item -LiteralPath $serverLogFile -Destination "$serverLogFile.old" -Force -ErrorAction SilentlyContinue
        }
        Add-Content -LiteralPath $serverLogFile -Value "[$(Get-Date -Format o)] $msg" -ErrorAction SilentlyContinue
    } catch { Write-Debug $_ }
}
# See https://yuruna.link/42e5cdfd-0045
function Resolve-PageLocale {
    param([string]$AcceptLanguage, [AllowEmptyString()][string]$ConfigLanguage)

    # Read the lab-wide lock at the request boundary so an operator edit takes
    # effect without restarting this detached service. Tests bind the parameter
    # explicitly to exercise the emitted resolver without reading their host's
    # config; production calls omit it and use the validated shared reader.
    if (-not $PSBoundParameters.ContainsKey('ConfigLanguage')) {
        $ConfigLanguage = ''
        try {
            $localeConfig = Get-YurunaConfigContent -ID test-config -RepoRoot $repoRoot -Path $testConfigFile
            if ($localeConfig) {
                $ConfigLanguage = [string](Get-TestConfigValue -Config $localeConfig -Path 'language')
            }
        } catch {
            Write-Verbose "Status locale config read failed: $($_.Exception.Message)"
        }
    }

    $baseManifest = Get-LocaleManifest
    $supported = @($baseManifest.Supported)
    if ($env:YURUNA_ALLOW_PSEUDO_LOCALE -in @('1', 'true')) {
        $supported += @('qps-Ploc', 'qps-Plocm')
    }
    $pageManifest = @{
        Default = $baseManifest.Default
        Supported = $supported
        Aliases = $baseManifest.Aliases
        Direction = $baseManifest.Direction
        MaxTagLength = $baseManifest.MaxTagLength
        MaxHeaderLength = $baseManifest.MaxHeaderLength
    }
    $context = New-LocaleContext -ConfigLanguage "$ConfigLanguage" -AcceptLanguage "$AcceptLanguage" -ProcessCulture '' -Manifest $pageManifest
    return @{
        Tag = [string]$context.ResolvedTag
        RequestedTag = [string]$context.RequestedTag
        Direction = [string]$context.Direction
        Source = [string]$context.Source
    }
}

# Add the selected generated catalog while the document parser is still
# loading. English is already embedded in yuruna.common.js; pseudo catalogs
# are separate assets so an ordinary page pays no extra request.
function Add-PageLocaleCatalog {
    param([string]$Html, [string]$Locale, [string]$CatalogRoot = $statusDir)
    if ($Locale -ceq 'en-US') { return $Html }
    $marker = '<script src="yuruna.common.js"></script>'
    if (-not $Html.Contains($marker)) {
        # Transcript and nested report HTML share this generic file route but
        # do not run the status browser runtime. Label their document without
        # injecting a script into a page that has no catalog consumer.
        return $Html
    }
    $asset = Get-StatusLocaleCatalogAsset -Locale $Locale -Root $CatalogRoot
    if (-not $asset) { throw "Status page selected $Locale but its generated catalog is missing." }
    $catalog = '<script src="/' + $asset.RequestName + '"></script>'
    return $Html.Replace($marker, $marker + "
" + $catalog)
}

# Materialize the exact localized representation before its validator is
# computed. Hashing the English source bytes would give every locale the same
# ETag and let an If-None-Match for one language suppress another language's
# body with a false 304.
function ConvertTo-LocalizedPageHtml {
    param([string]$Html, $Locale, [string]$CatalogRoot = $statusDir)

    if ($null -eq $Locale -or -not $Locale.Tag) { return $Html }
    $localeTagEnc = [System.Net.WebUtility]::HtmlEncode($Locale.Tag)
    $localeRequestedEnc = [System.Net.WebUtility]::HtmlEncode($Locale.RequestedTag)
    $localeDirectionEnc = [System.Net.WebUtility]::HtmlEncode($Locale.Direction)
    $localeSourceEnc = [System.Net.WebUtility]::HtmlEncode($Locale.Source)
    $localized = $Html.Replace('<html lang="en">',
        ('<html lang="' + $localeTagEnc + '" dir="' + $localeDirectionEnc +
            '" data-yuruna-requested-language="' + $localeRequestedEnc +
            '" data-yuruna-locale-source="' + $localeSourceEnc + '">'))
    $localized = ConvertTo-CatalogHtml -Html $localized -Locale $Locale.Tag
    return Add-PageLocaleCatalog -Html $localized -Locale $Locale.Tag -CatalogRoot $CatalogRoot
}

function Get-RepresentationETag {
    param([byte[]]$Bytes)

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $digest = $sha.ComputeHash($Bytes) } finally { $sha.Dispose() }
    $hex = ([System.BitConverter]::ToString($digest)).Replace('-', '').ToLowerInvariant()
    return '"' + $hex + '"'
}

# Describe a pseudo catalog by immutable request name and by the stable file
# that supplies its bytes. The request name carries the complete SHA-256, so a
# catalog may be cached forever without a rebuilt page ever naming stale bytes.
function Get-StatusLocaleCatalogAsset {
    param([string]$Locale, [string]$Root = $statusDir)

    $delivered = @((Get-LocaleManifest).Supported) + @('qps-Ploc', 'qps-Plocm')
    if ($Locale -ceq 'en-US' -or $Locale -cnotin $delivered -or -not $Root) { return $null }
    $sourceName = $Locale + '.status.js'
    $sourcePath = Join-Path $Root $sourceName
    if (-not (Test-Path -LiteralPath $sourcePath -PathType Leaf)) { return $null }
    $bytes = [System.IO.File]::ReadAllBytes($sourcePath)
    $etag = Get-RepresentationETag -Bytes $bytes
    $hash = $etag.Trim('"')
    return @{
        Locale = $Locale
        SourceName = $sourceName
        SourcePath = $sourcePath
        RequestName = $Locale + '.' + $hash + '.status.js'
        Bytes = $bytes
        ETag = $etag
    }
}

function Test-RepresentationETagMatch {
    param([string]$Header, [string]$ETag)

    if (-not $Header -or -not $ETag) { return $false }
    foreach ($raw in ($Header -split ',')) {
        $candidate = $raw.Trim()
        if ($candidate -eq '*') { return $true }
        if ($candidate.StartsWith('W/', [StringComparison]::OrdinalIgnoreCase)) {
            $candidate = $candidate.Substring(2)
        }
        if ([string]::Equals($candidate, $ETag, [StringComparison]::Ordinal)) { return $true }
    }
    return $false
}

function Set-ImmutableAssetValidator {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Sets headers on the response of the request being served; nothing outside that reply changes.')]
    param($Request, $Response, $Asset)

    $Response.Headers.Set('Cache-Control', 'public,max-age=31536000,immutable')
    $Response.Headers.Set('ETag', [string]$Asset.ETag)
    if (Test-RepresentationETagMatch -Header $Request.Headers['If-None-Match'] -ETag $Asset.ETag) {
        $Response.StatusCode = 304
        return $false
    }
    return $true
}

# Set every locale-dependent header before deciding on 304. RFC 9110 allows
# representation metadata on a not-modified response, and keeping these fields
# is essential here: Content-Language identifies which localized validator
# matched, while Vary prevents a shared cache from reusing that decision for a
# different Accept-Language request.
function Set-LocalizedRepresentationValidator {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Sets headers on the response of the request being served; nothing outside that reply changes.')]
    param($Request, $Response, [byte[]]$Bytes, $Locale)

    $etag = Get-RepresentationETag -Bytes $Bytes
    Set-ResponseLocaleHeaders -Response $Response -Locale $Locale
    $Response.Headers.Set('ETag', $etag)
    if (Test-RepresentationETagMatch -Header $Request.Headers['If-None-Match'] -ETag $etag) {
        $Response.StatusCode = 304
        # Leave Content-Length unset. A 304 may advertise only the length of
        # the selected representation that a 200 would have carried; zero
        # would describe neither this nonempty page nor an absent body.
        return $false
    }
    return $true
}

function Set-ResponseLocaleHeaders {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Sets headers on the response of the request being served; nothing outside that reply changes.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'Writes the locale header pair, Content-Language and Vary, together.')]
    param($Response, $Locale)

    $Response.Headers.Set('Content-Language', [string]$Locale.Tag)
    $vary = (@($Response.Headers.GetValues('Vary')) -join ',')
    if ($vary -notmatch '(?i)(?:^|,)\s*Accept-Language\s*(?:,|$)') {
        $Response.Headers.Add('Vary', 'Accept-Language')
    }
}

function Set-StatusErrorRepresentation {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Sets headers on the response of the request being served; nothing outside that reply changes.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Request',
        Justification = 'Takes the request like the other representation builders, so every route calls them the same way.')]
    param($Request, $Response, [int]$StatusCode, [string]$Key, $Locale)

    $text = Format-CatalogMessage -Key $Key -Locale $Locale.Tag
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($text)
    $Response.StatusCode = $StatusCode
    $Response.ContentType = 'text/plain; charset=utf-8'
    $Response.Headers.Set('Cache-Control', 'no-store')
    # A validator still identifies the localized error representation for
    # diagnostics, but conditional 304 applies only to a successful selected
    # representation. Turning a real 404/413 into 304 hides the error itself.
    Set-ResponseLocaleHeaders -Response $Response -Locale $Locale
    $Response.Headers.Set('ETag', (Get-RepresentationETag -Bytes $bytes))
    $Response.ContentLength64 = $bytes.Length
    return @{ Bytes = $bytes; ShouldWrite = $true }
}

function ConvertTo-JsonEscapedString {
    param([string]$s)
    $s -replace '\\','\\' -replace '"','\"' -replace '[\r\n]+',' '
}
# See https://yuruna.link/42e5cdfd-0045
function ConvertTo-IsoUtcString {
    param($Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [DateTime])       { return ([DateTime]$Value).ToUniversalTime().ToString('o') }
    if ($Value -is [DateTimeOffset]) { return ([DateTimeOffset]$Value).UtcDateTime.ToString('o') }
    return "$Value"
}
# See https://yuruna.link/42e5cdfd-0045
function Get-StatusMessageBytes {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'Returns the encoded message as a byte array.')]
    param($Request, $Response, [string]$Key, [hashtable]$Arguments = @{}, [switch]$Json)
    $locale = Resolve-PageLocale -AcceptLanguage $Request.Headers['Accept-Language']
    Set-ResponseLocaleHeaders -Response $Response -Locale $locale
    $Response.Headers.Set('Cache-Control', 'no-store')
    $Response.Headers.Set('X-Yuruna-Message-Code', $Key)
    $text = Format-CatalogMessage -Key $Key -Arguments $Arguments -Locale $locale.Tag
    $Response.ContentType = if ($Json) { 'application/json; charset=utf-8' } else { 'text/plain; charset=utf-8' }
    if ($Json) { $text = @{ ok = $false; code = $Key; error = $text } | ConvertTo-Json -Compress }
    return ,([System.Text.Encoding]::UTF8.GetBytes($text))
}

function Get-ControlIdentityCached {
    try {
        $revision = (@('vault', 'users') | ForEach-Object {
            (Get-YurunaConfigDocument -ID $_ -RepoRoot $repoRoot).Revision
        }) -join '|'
    } catch {
        Write-Verbose 'Control identity configuration could not be read.'
        return @{ Token = ''; Tag = '' }
    }
    if ((Get-Variable -Name ControlIdentityCache -Scope Script -ErrorAction SilentlyContinue) -and $script:ControlIdentityCache.Revision -ceq $revision) { return $script:ControlIdentityCache }
    $token = ''; $tag = ''
    if (-not (Get-Command Get-EffectiveUser -ErrorAction SilentlyContinue) -and (Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.Extension.psm1' -RequiredCommand 'Import-Extension')) {
        try { $null = Import-Extension -Area 'authentication' -RequireSingle } catch { return @{ Token = ''; Tag = '' } }
    }
    if (Get-Command Reset-UsersConfigCache -ErrorAction SilentlyContinue) { Reset-UsersConfigCache -Confirm:$false }
    if (Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.HostConfigSync.psm1' -RequiredCommand 'Get-YurunaControlTag', 'Test-YurunaControlProof', 'Get-InternalAuthenticationKey') {
        try { $token = [string](Get-InternalAuthenticationKey); $tag = [string](Get-YurunaControlTag -Token $token) } catch { return @{ Token = ''; Tag = '' } }
    }
    if ($token -and $tag) { $script:ControlIdentityCache = @{ Token = $token; Tag = $tag; Revision = $revision }; return $script:ControlIdentityCache }
    return @{ Token = ''; Tag = '' }
}

function Send-StatusMessage {
    param($Request, $Response, [string]$Key, [hashtable]$Arguments = @{}, [switch]$Json, [switch]$NoClose)
    $bytes = Get-StatusMessageBytes -Request $Request -Response $Response -Key $Key -Arguments $Arguments -Json:$Json
    $Response.ContentLength64 = $bytes.Length
    if ($Request.HttpMethod -ne 'HEAD') { $Response.OutputStream.Write($bytes, 0, $bytes.Length) }
    if (-not $NoClose) { $Response.OutputStream.Close() }
}

function Send-JsonError {
    param($Response, [int]$StatusCode, [string]$Json, $Request,
        [string]$Key, [hashtable]$Arguments = @{}, [string]$Reason)
    if ($Key) {
        $locale = Resolve-PageLocale -AcceptLanguage $Request.Headers['Accept-Language']
        Set-ResponseLocaleHeaders -Response $Response -Locale $locale
        $Response.ContentType = 'application/json; charset=utf-8'
        $Response.Headers.Set('Cache-Control', 'no-store')
        $payload = [ordered]@{ ok = $false; code = $Key; error = (Format-CatalogMessage -Key $Key -Arguments $Arguments -Locale $locale.Tag) }
        if ($Reason) { $payload.reason = $Reason }
        $Json = $payload | ConvertTo-Json -Compress -Depth 4
    }
    $Response.StatusCode = $StatusCode
    $b = [System.Text.Encoding]::UTF8.GetBytes($Json)
    $Response.ContentLength64 = $b.Length
    if (-not $Request -or $Request.HttpMethod -ne 'HEAD') { $Response.OutputStream.Write($b, 0, $b.Length) }
    $Response.OutputStream.Close()
}
# Every reply the repair, start-cycle and diagnostic routes build: the
# caller's identity fields, plus the catalog key and the sentence localized
# for this request when there is one. Close turns keep-alive off, which is
# what ends a connection whose body was never read (or never finished).
function Send-JsonReply {
    param($Response, $Request, [int]$StatusCode, [System.Collections.IDictionary]$Body,
        [string]$MessageKey, [hashtable]$MessageArguments = @{}, [switch]$Close, [string]$RetryAfter)
    $payload = [ordered]@{ ok = $false }
    if ($Body -and $Body.Contains('ok')) { $payload['ok'] = [bool]$Body['ok'] }
    if ($MessageKey) {
        $replyLocale = Resolve-PageLocale -AcceptLanguage $Request.Headers['Accept-Language']
        Set-ResponseLocaleHeaders -Response $Response -Locale $replyLocale
        $payload['code'] = $MessageKey
        $payload['error'] = Format-CatalogMessage -Key $MessageKey -Arguments $MessageArguments -Locale $replyLocale.Tag
    }
    if ($Body) { foreach ($field in @($Body.Keys)) { if ($field -ne 'ok') { $payload[$field] = $Body[$field] } } }
    $payloadBytes = [System.Text.Encoding]::UTF8.GetBytes(($payload | ConvertTo-Json -Compress -Depth 5))
    $Response.StatusCode = $StatusCode
    $Response.ContentType = 'application/json; charset=utf-8'
    $Response.Headers.Set('Cache-Control', 'no-store')
    if ($RetryAfter) { $Response.Headers.Set('Retry-After', $RetryAfter) }
    if ($Close) { $Response.KeepAlive = $false }
    $Response.ContentLength64 = $payloadBytes.Length
    if ($Request.HttpMethod -ne 'HEAD') {
        $Response.OutputStream.Write($payloadBytes, 0, $payloadBytes.Length)
    }
    $Response.OutputStream.Close()
}
# See https://yuruna.link/42e5cdfd-0045
function Import-RouteModule {
    param(
        [Parameter(Mandatory)][string]$ModuleRelativePath,
        [Parameter(Mandatory)][string[]]$RequiredCommand
    )
    $missing = @($RequiredCommand | Where-Object { -not (Get-Command $_ -ErrorAction SilentlyContinue) })
    if ($missing.Count -eq 0) { return $true }
    try {
        Import-Module (Join-Path $repoRoot $ModuleRelativePath) -Force -DisableNameChecking -Verbose:$false -ErrorAction Stop
    } catch {
        Write-ServerErr "route module $ModuleRelativePath failed to import: $($_.Exception.Message)"
        return $false
    }
    foreach ($c in $RequiredCommand) {
        if (-not (Get-Command $c -ErrorAction SilentlyContinue)) {
            Write-ServerErr "route module $ModuleRelativePath imported but does not export '$c'."
            return $false
        }
    }
    return $true
}
# See https://yuruna.link/42e5cdfd-0045
$script:StatusRouteReady = @{}
function Test-StatusRouteReady {
    param([Parameter(Mandatory)][ValidateSet('host-repair', 'start-cycle', 'host-diagnostic', 'host-update')][string]$Route)
    $checkedAt = [DateTime]::UtcNow
    $cachedReady = $script:StatusRouteReady[$Route]
    if ($cachedReady -and $checkedAt -lt $cachedReady.ValidUntil) { return $cachedReady }
    $routeReady = (Import-RouteModule -ModuleRelativePath 'framework/automation/Yuruna.Common.psm1' -RequiredCommand 'New-YurunaDeadline')
    if ($routeReady) {
        $routeReady = Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.HostControlRoute.psm1' -RequiredCommand 'New-StatusBoundedBodyRead', 'Update-StatusBoundedBodyRead', 'Get-StatusBodyReadWaitMs', 'Close-StatusBoundedBodyRead', 'Test-HostControlContentType', 'ConvertFrom-HostRepairRequestBody', 'Get-HostRepairControlSummary', 'Get-HostRepairAdmissionReply', 'Get-StartCycleAdmissionReply', 'Test-StatusWorkerArgument', 'Get-StatusWorkerDirectory', 'Get-HostDiagnosticRouteState', 'New-StatusOperationID', 'Test-StatusRouteCommandSet', 'Save-StatusLaunchOutcome', 'Get-StatusWorkerTranscriptStem', 'ConvertFrom-HostUpdateRequestBody', 'Test-HostUpdateLoopbackCaller', 'Get-HostUpdateControlSummary', 'Get-HostUpdateAdmissionReply'
    }
    if ($routeReady) {
        $routeReady = Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.InnerSpawn.psm1' -RequiredCommand 'Start-YurunaDetachedProcess'
    }
    $routeRequirement = @{
        'Start-YurunaDetachedProcess' = @('FilePath', 'ArgumentList', 'WorkingDirectory', 'StdOutPath', 'StdErrPath', 'StdInPath', 'PrivateDirectory', 'Environment', 'Deadline')
    }
    $routeWorker = ''
    $routeVector = @()
    switch ($Route) {
        'host-repair' {
            if ($routeReady) {
                $routeReady = Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.HostRepair.psm1' -RequiredCommand 'Get-VirtualizationRepairRung', 'Get-HostRepairCapability', 'New-HostRepairBudget', 'New-HostRepairWorkerArgumentList', 'Publish-HostRepairQueuedState'
            }
            if ($routeReady) {
                $routeReady = Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.HostOperationJournal.psm1' -RequiredCommand 'Request-HostRepairAdmission', 'Set-HostRepairLaunchOutcome', 'Get-HostRepairPrivateWorkDir'
            }
            $routeRequirement['Request-HostRepairAdmission'] = @('RequestID', 'Channel', 'Tier', 'MaxRung', 'RuntimeDir', 'HostPlatform', 'AdmissionLockTimeoutMs')
            $routeRequirement['Set-HostRepairLaunchOutcome'] = @('RequestID', 'Outcome', 'Launch')
            $routeRequirement['New-HostRepairWorkerArgumentList'] = @('RepoRoot', 'RequestID', 'Budget')
            $routeRequirement['Publish-HostRepairQueuedState'] = @('RuntimeDir', 'RequestID', 'Channel')
            $routeRequirement['Get-HostRepairCapability'] = @('HostPlatform', 'RepoRoot')
            $routeRequirement['Get-VirtualizationRepairRung'] = @('HostPlatform')
            $routeWorker = $hostRepairEntry
        }
        'start-cycle' {
            if ($routeReady) {
                $routeReady = Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.HostOperationJournal.psm1' -RequiredCommand 'Request-StartCycleReservation', 'Set-StartCycleLaunch'
            }
            $routeRequirement['Request-StartCycleReservation'] = @('OperationID', 'RuntimeDir', 'AdmissionLockTimeoutMs')
            $routeRequirement['Set-StartCycleLaunch'] = @('OperationID', 'Generation', 'Outcome', 'Launch')
            $routeWorker = $startCycleWorker
            $routeVector = @('-OperationID', '00000000-0000-0000-0000-000000000000', '-Generation', 'probe', '-RuntimeDir', $runtimeDir,
                '-CleanupScriptPath', $startCycleCleanupScript, '-RunnerScriptPath', $startCycleRunnerScript, '-WorkingDirectory', $repoRoot)
        }
        'host-diagnostic' {
            $routeWorker = $hostDiagnosticWorker
            $routeVector = @('-RunID', '00000000-0000-0000-0000-000000000000', '-DiagnosticScriptPath', $diagScriptPath,
                '-WorkDirectory', $runtimeDir, '-WorkingDirectory', $repoRoot)
        }
        # No worker: the host controller claims the queued row itself, so
        # this route launches nothing and has no vector to check.
        'host-update' {
            if ($routeReady) {
                $routeReady = Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.HostOperationJournal.psm1' -RequiredCommand 'Request-HostUpdateAdmission', 'Get-HostUpdateControllerLockState', 'Get-HostUpdateCapability'
            }
            $routeRequirement['Request-HostUpdateAdmission'] = @('RequestID', 'Channel', 'Scope', 'Drain', 'DrainSeconds', 'ExpectCommit', 'RuntimeDir', 'HostPlatform', 'AdmissionLockTimeoutMs')
            $routeRequirement['Get-HostUpdateCapability'] = @('RepoRoot', 'RuntimeDir')
            $routeRequirement['Get-HostUpdateControllerLockState'] = @()
        }
    }
    if ($routeReady) {
        $commandSet = Test-StatusRouteCommandSet -Requirement $routeRequirement
        if (-not $commandSet.Ready) {
            $routeReady = $false
            Write-ServerErr "route $Route cannot run: missing $($commandSet.Missing -join ', ')"
        }
    }
    if ($routeReady -and $Route -eq 'host-repair') {
        try {
            $routeVector = @(New-HostRepairWorkerArgumentList -RepoRoot $workerRoot -RequestID '00000000-0000-0000-0000-000000000000' -Budget (New-HostRepairBudget))
        } catch {
            $routeReady = $false
            Write-ServerErr "route host-repair cannot build its worker vector: $($_.Exception.Message)"
        }
    }
    if ($routeReady -and $routeWorker) {
        $vectorCheck = Test-StatusWorkerArgument -ScriptPath $routeWorker -ArgumentList $routeVector
        if (-not $vectorCheck.Valid) {
            $routeReady = $false
            Write-ServerErr "route $Route refuses its worker vector: $($vectorCheck.Reason) $($vectorCheck.Parameter)"
        }
    }
    $readyRecord = [pscustomobject]@{
        Ready      = [bool]$routeReady
        Reason     = $(if ($routeReady) { '' } else { 'listener_dependency_missing' })
        ValidUntil = $checkedAt.AddSeconds($(if ($routeReady) { 60 } else { 10 }))
    }
    $script:StatusRouteReady[$Route] = $readyRecord
    return $readyRecord
}

# The repair summary /control/control-status carries. The capability is read
# per request (two small file reads, no native call); the remote-repair
# provisioning state is cached for 30 seconds. Never throws into the route:
# any failure reads as unavailable, because this field decides whether a
# disruptive button is shown.
$script:HostRepairRemoteCache = $null
function Get-HostRepairSummaryCached {
    $summaryFallback = [ordered]@{ protocol = 1; availability = 'unavailable'; ceiling = ''; reason = 'capability_unavailable'; remote = 'unqualified'; state = 'unknown' }
    try {
        $summaryAt = [DateTime]::UtcNow
        if (-not $script:HostRepairRemoteCache -or $summaryAt -ge $script:HostRepairRemoteCache.ValidUntil) {
            $remoteState = 'unqualified'
            if (Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.HostOperationAuthorization.psm1' -RequiredCommand 'Get-YurunaHostRepairRemoteState') {
                try { $remoteState = [string](Get-YurunaHostRepairRemoteState -HostID (Get-ArchiveHostID)).Remote } catch { $remoteState = 'unqualified' }
            }
            $script:HostRepairRemoteCache = [pscustomobject]@{ Remote = $remoteState; ValidUntil = $summaryAt.AddSeconds(30) }
        }
        $summaryFallback.remote = [string]$script:HostRepairRemoteCache.Remote
        $repairReady = Test-StatusRouteReady -Route 'host-repair'
        if (-not (Get-Command -Name 'Get-HostRepairControlSummary' -ErrorAction SilentlyContinue)) {
            $summaryFallback.reason = 'listener_dependency_missing'
            return $summaryFallback
        }
        $listenerReady = [bool]$repairReady.Ready
        $listenerReason = [string]$repairReady.Reason
        if ([string]::IsNullOrWhiteSpace($serverHostPlatform)) { $listenerReady = $false; $listenerReason = 'unsupported_host' }
        $repairCapability = $null
        if ($serverHostPlatform -and (Get-Command -Name 'Get-HostRepairCapability' -ErrorAction SilentlyContinue)) {
            try { $repairCapability = Get-HostRepairCapability -HostPlatform $serverHostPlatform -RepoRoot $repoRoot } catch {
                Write-ServerErr "repair capability failed: $($_.Exception.Message)"
                $repairCapability = $null
            }
        }
        return (Get-HostRepairControlSummary -Capability $repairCapability -ListenerReady $listenerReady -ListenerReason $listenerReason -Remote ([string]$script:HostRepairRemoteCache.Remote))
    } catch {
        Write-ServerErr "repair summary failed: $($_.Exception.Message)"
        return $summaryFallback
    }
}

# The host-update summary /control/control-status carries, cached for 5
# seconds: each refresh of the cache costs a lock probe, a journal read and a
# small state file read.
# The pool-control record's state is cached for 30 seconds, as the repair's
# remote state is. Never throws into the route; any failure reads as
# unavailable.
$script:HostUpdateSummaryCache = $null
$script:HostUpdateRemoteCache = $null
function Get-HostUpdateSummaryCached {
    $summaryFallback = [ordered]@{ protocol = -1; availability = 'unavailable'; scopes = ''; reason = 'journal_unreadable'; remote = 'missing'; state = 'unknown' }
    try {
        $summaryAt = [DateTime]::UtcNow
        if ($script:HostUpdateSummaryCache -and $summaryAt -lt $script:HostUpdateSummaryCache.ValidUntil) { return $script:HostUpdateSummaryCache.Summary }
        if (-not $script:HostUpdateRemoteCache -or $summaryAt -ge $script:HostUpdateRemoteCache.ValidUntil) {
            $remoteState = @{ Remote = 'invalid'; PoolControl = '' }
            if (Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.HostOperationAuthorization.psm1' -RequiredCommand 'Get-YurunaHostUpdateRemoteState') {
                try { $remoteState = Get-YurunaHostUpdateRemoteState } catch { $remoteState = @{ Remote = 'invalid'; PoolControl = '' } }
            }
            $script:HostUpdateRemoteCache = [pscustomobject]@{ Remote = [string]$remoteState.Remote; PoolControl = [string]$remoteState.PoolControl; ValidUntil = $summaryAt.AddSeconds(30) }
        }
        $summaryFallback.remote = [string]$script:HostUpdateRemoteCache.Remote
        $updateReady = Test-StatusRouteReady -Route 'host-update'
        if (-not (Get-Command -Name 'Get-HostUpdateControlSummary' -ErrorAction SilentlyContinue)) {
            $summaryFallback.reason = 'listener_dependency_missing'
            return $summaryFallback
        }
        $summaryArguments = @{ ListenerReady = [bool]$updateReady.Ready; ListenerReason = [string]$updateReady.Reason
            Remote = [string]$script:HostUpdateRemoteCache.Remote; PoolControl = [string]$script:HostUpdateRemoteCache.PoolControl }
        if ($updateReady.Ready) {
            $capability = Get-HostUpdateCapability -RepoRoot $repoRoot -RuntimeDir $runtimeDir
            $summaryArguments += @{
                LockState = [string]$capability.LockState; JournalStatus = [string]$capability.JournalStatus; ControllerState = $capability.ControllerState
                Protocol = [int]$capability.Protocol; UpdateState = [string]$capability.UpdateState
            }
        }
        $summary = Get-HostUpdateControlSummary @summaryArguments
        $script:HostUpdateSummaryCache = [pscustomobject]@{ Summary = $summary; ValidUntil = $summaryAt.AddSeconds(5) }
        return $summary
    } catch {
        Write-ServerErr "host-update summary failed: $($_.Exception.Message)"
        return $summaryFallback
    }
}

# See https://yuruna.link/42e5cdfd-0045
function Start-StatusWorker {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Runs inside the non-interactive listener after the route admitted the request; there is no caller a -WhatIf could serve.')]
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][string]$StdInPath,
        [Parameter(Mandatory)][string]$ScriptPath,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ArgumentList,
        [Parameter(Mandatory)][string]$TranscriptStem
    )
    $workerVector = Test-StatusWorkerArgument -ScriptPath $ScriptPath -ArgumentList $ArgumentList
    if (-not $workerVector.Valid) {
        Write-ServerErr "worker $ScriptPath refused its vector: $($workerVector.Reason) $($workerVector.Parameter)"
        return [pscustomobject]@{ Launched = $false; Reason = 'worker_unavailable' }
    }
    try {
        $launchArguments = @{
            FilePath         = $ScriptPath
            ArgumentList     = $ArgumentList
            WorkingDirectory = $repoRoot
            StdOutPath       = (Join-Path $Directory ($TranscriptStem + '.out'))
            StdErrPath       = (Join-Path $Directory ($TranscriptStem + '.err'))
            StdInPath        = $StdInPath
            PrivateDirectory = $Directory
            Environment      = @{ YURUNA_RUNTIME_DIR = $runtimeDir }
            # The Windows launcher is a short-lived hop. Its acknowledgment
            # identifies the worker before reservation liveness can be checked.
            WaitForHandshakeMilliseconds = if ($IsWindows) { 5000 } else { 0 }
            Deadline         = (New-YurunaDeadline -TotalMs 5000)
        }
        $launchRecord = @(Start-YurunaDetachedProcess @launchArguments -Confirm:$false |
                Where-Object { $_ -and $_.PSObject.Properties['Launched'] }) | Select-Object -Last 1
        if (-not $launchRecord) { return [pscustomobject]@{ Launched = $false; Reason = 'launcher_failed' } }
        return $launchRecord
    } catch {
        Write-ServerErr "worker $ScriptPath did not launch: $($_.Exception.Message)"
        return [pscustomobject]@{ Launched = $false; Reason = 'launcher_failed' }
    }
}

# See https://yuruna.link/42e5cdfd-0045
function Add-PendingRequestBody {
    param([Parameter(Mandatory)]$RequestContext, [bool]$Loopback, [string]$ProofWire, $Upload, $Completion,
        [ValidateSet('host-repair', 'host-update')][string]$Route = 'host-repair', [bool]$UpdateLoopback)
    # Anonymous callers share half of the slots, so a burst of them cannot keep
    # a repair or an upload from being read.
    $anonymousPending = @($pendingBodies | Where-Object { $_.Tag.Completion -and $_.Tag.Completion.Anonymous }).Count
    if ($pendingBodies.Count -ge 4 -or ($Completion -and $Completion.Anonymous -and $anonymousPending -ge 2)) {
        Send-JsonReply -Response $RequestContext.Response -Request $RequestContext.Request -StatusCode 503 -Close -RetryAfter '2' `
            -Body ([ordered]@{ ok = $false; reason = 'listener_busy' }) -MessageKey 'status.api_listener_busy'
        return
    }
    if (-not (Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.HostControlRoute.psm1' -RequiredCommand `
            'New-StatusBoundedBodyRead', 'Update-StatusBoundedBodyRead', 'Get-StatusBodyReadWaitMs', 'Close-StatusBoundedBodyRead')) {
        Send-JsonReply -Response $RequestContext.Response -Request $RequestContext.Request -StatusCode 503 -Close `
            -Body ([ordered]@{ ok = $false; reason = 'listener_dependency_missing' }) -MessageKey 'status.api_listener_dependency_missing'
        return
    }
    $maxBytes = if ($Upload) { [int]$Upload.MaximumBytes } elseif ($Completion) { [int]$Completion.MaximumBytes } else { 4096 }
    $timeoutMs = if ($Upload) { $script:UploadBodyTimeoutMilliseconds } elseif ($Completion) { 10000 } else { 2000 }
    $bodyRead = New-StatusBoundedBodyRead -Stream $RequestContext.Request.InputStream -MaxBytes $maxBytes -TimeoutMs $timeoutMs `
        -Tag ([pscustomobject]@{ RequestContext = $RequestContext; Loopback = $Loopback; ProofWire = $ProofWire; Upload = $Upload; Completion = $Completion
            Route = $Route; UpdateLoopback = $UpdateLoopback })
    $pendingBodies.Add($bodyRead)
    Step-PendingRequestBody
}

$script:UploadBodyTimeoutMilliseconds = 30000
function Complete-StatusArtifactUpload {
    param([Parameter(Mandatory)]$RequestContext, [byte[]]$Bytes, [Parameter(Mandatory)]$Upload)
    $temporary = "$($Upload.Target).$PID-$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        $parent = [IO.Path]::GetDirectoryName([string]$Upload.Target)
        if ($Upload.Kind -eq 'log-upload') { $null = [IO.Directory]::CreateDirectory($parent) }
        [IO.File]::WriteAllBytes($temporary, $Bytes)
        [IO.File]::Move($temporary, [string]$Upload.Target, $true)
        if ($Upload.Kind -eq 'log-upload') {
            # Only installer-upload extensions participate in this retention.
            try {
                $sameDir = @(Get-ChildItem -LiteralPath $parent -File -ErrorAction SilentlyContinue |
                    Where-Object { $_.Extension -in '.log','.txt','.json','.err','.crash','.tar' } |
                    Sort-Object -Property LastWriteTimeUtc -Descending)
                foreach ($old in ($sameDir | Select-Object -Skip 300)) { Remove-Item -LiteralPath $old.FullName -Force -ErrorAction SilentlyContinue }
            } catch { Write-Debug $_ }
            Send-JsonReply -Response $RequestContext.Response -Request $RequestContext.Request -StatusCode 201 `
                -Body ([ordered]@{ ok = $true; path = [string]$Upload.RelativePath })
        } else {
            Send-JsonReply -Response $RequestContext.Response -Request $RequestContext.Request -StatusCode 200 `
                -Body ([ordered]@{ ok = $true; bytes = $Bytes.Length; path = 'log/' + [string]$Upload.RelativePath })
        }
    } catch {
        Write-ServerErr "$($Upload.Kind) write failed ($($Upload.RelativePath)): $($_.Exception.Message)"
        Send-JsonError -Response $RequestContext.Response -Request $RequestContext.Request -StatusCode 500 `
            -Key 'status.api_write_failed_detail_c07681e1' -Arguments @{ detail = $_.Exception.Message }
    } finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue }
    }
}

function Merge-StatusConfigDocument {
    param([System.Collections.IDictionary]$Current, [System.Collections.IDictionary]$Proposed)

    # The worker view omits Syzygy-only bindings. Preserve them when the
    # status editor returns that view, and keep the advertised mode read-only.
    $privateSettings = @(
        'networkStorage.imageStorageNetworkPath', 'networkStorage.imageStorageSmbAccount',
        'networkStorage.imageStorageMountPoint', 'networkStorage.downloadHeadStartSeconds',
        'downloadAgentService.imageStorageMode'
    )
    foreach ($key in $privateSettings) {
        $segments = $key -split '\.'
        foreach ($leaf in @(Get-ConfigMappingLeaf -Mapping $Proposed -Segments $segments)) {
            $leaf.Parent.Remove($leaf.Name)
        }
        $stored = Get-ConfigValueAtPath -Config $Current -Path $key
        if ($stored.Found) { Set-ConfigMappingLeaf -Mapping $Proposed -Segments $segments -Value $stored.Value }
    }

    foreach ($leaf in @(Get-ConfigMappingLeaf -Mapping $Proposed -Segments @('secrets'))) {
        $posted = $leaf.Parent[$leaf.Name]
        $diskJson = ConvertTo-Json -InputObject $Current['secrets'] -Depth 100 -Compress
        $postedJson = ConvertTo-Json -InputObject $posted -Depth 100 -Compress
        $isMarker = ($posted -is [System.Collections.IDictionary] -and $posted.Count -eq 1 -and
            $posted['secret'] -cin @('set', 'unset', 'dangling'))
        if (-not $isMarker -and $postedJson -cnotin @('null', '""', '{}', $diskJson)) {
            throw 'config-key-readonly: secrets'
        }
        $leaf.Parent.Remove($leaf.Name)
    }
    if ($Current.Contains('secrets')) { $Proposed['secrets'] = $Current['secrets'] }

    foreach ($descriptor in Get-YurunaConfigSecretDescriptor -ID test-config -RepoRoot $repoRoot | Where-Object Key -NE 'secrets') {
        $stored = (Get-ConfigValueAtPath -Config $Current -Path $descriptor.Key).Value
        foreach ($retiredPath in Get-ConfigRetiredKeyPath -Key $descriptor.Key) {
            $segments = $retiredPath -split '\.'
            $retired = Get-ConfigValueAtPath -Config $Current -Path $retiredPath
            foreach ($leaf in @(Get-ConfigMappingLeaf -Mapping $Proposed -Segments $segments)) {
                $posted = $leaf.Parent[$leaf.Name]
                if ($null -ne $posted -and $posted -cne '' -and $posted -cne $retired.Value) {
                    throw "config-key-readonly: $($descriptor.Key)"
                }
                $leaf.Parent.Remove($leaf.Name)
            }
            # Keep a legacy credential under its current key when the editor saves.
            if ($retired.Found -and $null -ne $retired.Value -and $retired.Value -cne '') {
                if ($null -ne $stored -and $stored -cne '' -and $stored -cne $retired.Value) {
                    throw "config-key-readonly: $($descriptor.Key)"
                }
                $stored = $retired.Value
            }
        }
        $kept = $stored
        foreach ($leaf in @(Get-ConfigMappingLeaf -Mapping $Proposed -Segments $descriptor.Segments)) {
            $value = $leaf.Parent[$leaf.Name]
            $isMarker = ($value -is [System.Collections.IDictionary] -and $value.Count -eq 1 -and
                $value['secret'] -cin @('set', 'unset', 'dangling'))
            if ($null -ne $value -and $value -cne '' -and -not $isMarker) {
                if ($value -isnot [string] -or
                    ($value -cne $stored -and ($stored -or $value -cnotmatch '^vault:[A-Za-z0-9._-]+\z'))) {
                    throw "config-key-readonly: $($descriptor.Key)"
                }
                if ($kept -and $kept -cne $value) { throw "config-key-readonly: $($descriptor.Key)" }
                $kept = $value
            }
            $leaf.Parent.Remove($leaf.Name)
        }
        if ($null -ne $kept) {
            Set-ConfigMappingLeaf -Mapping $Proposed -Segments $descriptor.Segments -Value $kept
        }
    }

    return (Merge-ConfigMirrorSetting -Current $Current -Proposed $Proposed)
}

function Write-StatusConfigDocument {
    param([System.Collections.IDictionary]$Document, [string]$ExpectedRevision)

    $posted = $Document
    Use-YurunaConfigLock -ID test-config -RepoRoot $repoRoot -Path $testConfigFile -RequireLock:([bool]$ExpectedRevision) -Action {
        $snapshot = Get-YurunaConfigDocument -ID test-config -RepoRoot $repoRoot -Path $testConfigFile -NoCache
        if ($ExpectedRevision -and $ExpectedRevision -cne $snapshot.Revision) {
            throw 'config-revision-conflict: test-config changed since it was read.'
        }
        $current = if ($snapshot.Exists) { $snapshot.Content } else { [ordered]@{} }
        $proposed = Merge-StatusConfigDocument -Current $current -Proposed $posted
        $templatePath = Get-YurunaConfigPath -ID test-config -RepoRoot $repoRoot -Template
        $render = if (Test-Path -LiteralPath $templatePath) { @{ Content = $proposed } }
            else { @{ Text = ($proposed | ConvertTo-Yaml) } }
        # On Unix the detached server discards its standard output. Forward
        # change warnings to the retained log as the writer emits each one.
        $preconditions = if ($ExpectedRevision) { @{ ExpectedRevision = $ExpectedRevision } } else { @{} }
        Set-YurunaConfigDocument -ID test-config -RepoRoot $repoRoot -Path $testConfigFile @render @preconditions -Writer 'status-editor' -Confirm:$false -WarningAction Continue 3>&1 |
            ForEach-Object {
                if ($_ -is [System.Management.Automation.WarningRecord]) { Write-ServerErr $_.Message }
            }
    }
}

function Get-StatusConfigProxyAddressError {
    param([Collections.IDictionary]$ParsedDoc)
    # See https://yuruna.link/42e5cdfd-0045
    $cacheIPErr = $null
    if ($parsedDoc -is [System.Collections.IDictionary] -and $parsedDoc.Contains('vmStart')) {
        $vsNode = $parsedDoc['vmStart']
        if ($vsNode -is [System.Collections.IDictionary] -and $vsNode.Contains('cachingProxyIPAddress')) {
            $cacheIP = "$($vsNode['cachingProxyIPAddress'])".Trim()
            $vsNode['cachingProxyIPAddress'] = $cacheIP
            if ($cacheIP) {
                if (-not (Get-Command Test-IPAddress -ErrorAction SilentlyContinue)) {
                    $cacheIPErr = "Test-IPAddress not available in this runspace -- cannot validate vmStart.cachingProxyIPAddress"
                } elseif (-not (Test-IPAddress $cacheIP)) {
                    $cacheIPErr = "vmStart.cachingProxyIPAddress='$cacheIP' is not a valid IPv4 or IPv6 address"
                } else {
                    $cachePort = Get-CachingProxyServicePort -Scheme http
                    $probeTcp = New-Object System.Net.Sockets.TcpClient
                    $probeOk  = $false
                    try {
                        $probeAsync = $probeTcp.BeginConnect($cacheIP, $cachePort, $null, $null)
                        $probeOk    = ($probeAsync.AsyncWaitHandle.WaitOne(1500) -and $probeTcp.Connected)
                    } catch {
                        Write-ServerErr "save-time cachingProxyIPAddress probe ${cacheIP}:${cachePort} threw: $($_.Exception.Message)"
                    } finally {
                        $probeTcp.Close()
                    }
                    if (-not $probeOk) {
                        $cacheIPErr = "vmStart.cachingProxyIPAddress='$cacheIP' is not reachable on TCP :$cachePort"
                    }
                }
            }
        }
    }
    return $cacheIPErr
}

# The write half of POST /control/test-config, once the whole body is in.
function Invoke-TestConfigWrite {
    param([Parameter(Mandatory)]$RequestContext, [byte[]]$BodyBytes)
    $req = $RequestContext.Request
    $res = $RequestContext.Response
    $encoding = if ($req.ContentEncoding) { $req.ContentEncoding } else { [System.Text.Encoding]::UTF8 }
    $payload = $encoding.GetString($(if ($BodyBytes) { $BodyBytes } else { [byte[]]@() }))
    $parsedDoc = $null
    try {
        $parsedDoc = $payload | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    } catch {
        Write-ServerErr 'test-config write refused: the body is not JSON: invalid JSON'
        Send-JsonError -Response $res -StatusCode 400 -Request $req -Key 'status.api_invalid_json_detail_c907dfc3' -Arguments @{ detail = 'invalid JSON' }
        return
    }
    if ($parsedDoc -isnot [System.Collections.IDictionary]) {
        Send-JsonError -Response $res -StatusCode 400 -Request $req -Key 'status.api_body_must_be_a_json_object_831ab327'
        return
    }
    $expected = if ($null -ne $req.Headers) { [string]$req.Headers['If-Match'] }
    if ($expected -and $expected -cmatch '^"([^"]+)"\z') { $expected = $Matches[1] }
    $cacheIPErr = Get-StatusConfigProxyAddressError -ParsedDoc $parsedDoc
    if ($cacheIPErr) {
        # The reply reason stays on this host's log too: a caller that keeps
        # only the status of a refusal, as a proxy builder enrolling the pool
        # does, points the operator here.
        Write-ServerErr "test-config write refused: $cacheIPErr"
        $errMsg = (ConvertTo-JsonEscapedString $cacheIPErr)
        Send-JsonError -Response $res -StatusCode 400 -Json ('{"ok":false,"error":"' + $errMsg + '"}')
        return
    }
    try {
        Write-StatusConfigDocument -Document $parsedDoc -ExpectedRevision $expected
    } catch {
        $message = $_.Exception.Message
        $refusal = switch -CaseSensitive -Wildcard ($message) {
            'config-revision-conflict:*' { @{ Status = 409; Reason = 'config_revision_conflict'; Key = 'status.api_config_revision_conflict' } }
            'config-key-readonly:*'      { @{ Status = 400; Reason = 'config_leaf_readonly'; Key = 'status.api_config_leaf_readonly' } }
            'config-lock-busy:*'         { @{ Status = 503 } }
            default                     { @{ Status = 500 } }
        }
        # Parser and I/O errors may quote the original document.
        if ($refusal.Status -eq 500 -and $message -cnotlike 'mirror-*') { $message = 'unable to write the configuration' }
        Write-ServerErr "test-config write failed: $message"
        Send-JsonError -Response $res -StatusCode $refusal.Status -Request $req -Key $(if ($refusal['Key']) { $refusal.Key } else { 'status.api_write_failed_detail_c07681e1' }) `
            -Arguments $(if ($refusal['Key']) { @{} } else { @{ detail = $message } }) -Reason $refusal['Reason']
        return
    }
    $body = [System.Text.Encoding]::UTF8.GetBytes('{"ok":true}')
    $res.ContentLength64 = $body.Length
    $res.OutputStream.Write($body, 0, $body.Length)
    $res.OutputStream.Close()
}

function Find-StatusConfigLeaf {
    param($Document, [string[]]$Segments)
    foreach ($key in $Segments) {
        if ($Document -isnot [Collections.IDictionary] -or -not $Document.Contains($key)) {
            return @{ Present = $false; Value = $null }
        }
        $Document = $Document[$key]
    }
    return @{ Present = $true; Value = $Document }
}

function Get-StatusConfigView {
    <# .SYNOPSIS
        Project the current operator settings and metadata that may be returned over HTTP.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$ID, [string]$RepoRoot, [string]$Path)

    $info = Get-YurunaConfigDocumentInfo -ID $ID -RepoRoot $RepoRoot
    if ($info.Store -ne 'config') { throw 'config-id-invalid: a configuration id is required.' }
    $record = Get-YurunaConfigDocument -ID $ID -RepoRoot $RepoRoot -Path $Path
    if (-not $record.Exists -and $info.Seed -eq 'writer') { throw 'config-id-invalid: the document has not been created.' }

    $document = if ($record.Content) { $record.Content } else { [ordered]@{} }
    $framework = [ordered]@{}
    if ($info.Merge -eq 'operator-keys') {
        $framework = $document
        $document = [ordered]@{ active = $framework['active'] }
        $null = $framework.Remove('active')
    }

    $hints = [ordered]@{}
    foreach ($descriptor in @(Get-YurunaConfigSecretDescriptor -ID $ID -RepoRoot $RepoRoot)) {
        $stored = Find-StatusConfigLeaf -Document $document -Segments $descriptor.Segments
        if ($ID -eq 'test-config') {
            foreach ($retiredPath in Get-ConfigRetiredKeyPath -Key $descriptor.Key) {
                foreach ($leaf in @(Get-ConfigMappingLeaf -Mapping $document -Segments ($retiredPath -split '\.'))) {
                    if ([string]::IsNullOrEmpty([string]$stored.Value)) {
                        $stored.Value = $leaf.Parent[$leaf.Name]
                        $stored.Present = $true
                    }
                    $leaf.Parent.Remove($leaf.Name)
                }
            }
        }
        if ($descriptor.VaultKey) {
            $state = Get-YurunaConfigSecretState -ID $ID -Key $descriptor.Segments -RepoRoot $RepoRoot -Path $Path -StoredValue $stored.Value
            $marker = switch ($state.State) {
                'unset' { 'unset' }
                { $_ -in 'dangling', 'invalid' } { 'dangling' }
                default { 'set' }
            }
            $hints[$descriptor.Key] = @{
                segments = $descriptor.Segments
                entry = if ($state.State -eq 'dangling') { $state.Entry }
                defaultEntry = $descriptor.VaultKey
                literal = $state.State -eq 'literal'
                canSetReference = [string]::IsNullOrEmpty([string]$stored.Value)
            }
        } else {
            $marker = if ($stored.Present -and $null -ne $stored.Value) { 'set' } else { 'unset' }
        }
        foreach ($leaf in @(Get-ConfigMappingLeaf -Mapping $document -Segments $descriptor.Segments)) {
            $leaf.Parent.Remove($leaf.Name)
        }
        Set-ConfigMappingLeaf -Mapping $document -Segments $descriptor.Segments -Value @{ secret = $marker }
    }

    return [pscustomobject]@{
        id = $ID
        revision = $record.Revision
        document = $document
        overrides = Get-YurunaConfigOverride -ID $ID -RepoRoot $RepoRoot -Path $Path
        readOnly = @{
            framework = $framework
            hostOnlyPaths = $info.HostOnlyPaths
            secrets = $hints
        }
    }
}

function Test-StatusConfigUserEdit {
    param($Stored, $Proposed)
    if ($null -ne $Proposed -and $Proposed -isnot [Collections.IDictionary]) { return $false }
    foreach ($name in $Stored.Keys) {
        if ($null -eq $Proposed -or -not $Proposed.Contains($name)) { return $false }
    }
    foreach ($name in $Proposed.Keys) {
        if ($Proposed[$name] -isnot [Collections.IDictionary]) { return $false }
        foreach ($field in 'vaultKey', 'localOSPasswordRef') {
            $before = if ($Stored -and $Stored.Contains($name)) { [string]$Stored[$name][$field] } else { '' }
            if ($before -cne [string]$Proposed[$name][$field]) { return $false }
        }
    }
    return $true
}

function Merge-StatusConfigPost {
    <# .SYNOPSIS
        Preserve host-owned data when the browser sends back an editable view.
    #>
    [CmdletBinding()]
    [OutputType([Collections.IDictionary])]
    param(
        [string]$ID,
        [string]$RepoRoot,
        [AllowNull()][Collections.IDictionary]$Current,
        [Collections.IDictionary]$Proposed
    )

    if ($ID -eq 'test-config') { return (Merge-StatusConfigDocument -Current $Current -Proposed $Proposed) }
    if ($ID -eq 'users' -and -not (Test-StatusConfigUserEdit -Stored $Current.users -Proposed $Proposed.users)) {
        throw 'config-key-readonly: the user vault mappings and existing user roster are managed on the host.'
    }
    foreach ($descriptor in Get-YurunaConfigSecretDescriptor -ID $ID -RepoRoot $RepoRoot) {
        $before = Find-StatusConfigLeaf -Document $Current -Segments $descriptor.Segments
        $kept = $before.Value
        foreach ($leaf in @(Get-ConfigMappingLeaf -Mapping $Proposed -Segments $descriptor.Segments)) {
            $value = $leaf.Parent[$leaf.Name]
            $marker = $value -is [Collections.IDictionary] -and $value.Count -eq 1 -and
                $value['secret'] -cin 'set', 'unset', 'dangling'
            if ($null -ne $value -and $value -cne '' -and -not $marker) {
                if ($value -isnot [string] -or ($value -cne $before.Value -and
                    ($before.Value -or -not $descriptor.VaultKey -or $value -cnotmatch '^vault:[A-Za-z0-9._-]+\z'))) {
                    throw "config-key-readonly: $($descriptor.Key) is managed on the host."
                }
                if ($kept -and $kept -cne $value) { throw "config-key-readonly: $($descriptor.Key) is managed on the host." }
                $kept = $value
            } elseif ($marker -and $null -eq $kept) {
                # Some schemas require the secret key when its parent exists.
                $kept = ''
            }
            $leaf.Parent.Remove($leaf.Name)
        }
        if ($before.Present -or $null -ne $kept) {
            Set-ConfigMappingLeaf -Mapping $Proposed -Segments $descriptor.Segments -Value $kept
        }
    }
    return $Proposed
}

function Invoke-StatusConfigPost {
    param($RequestContext, [byte[]]$BodyBytes, $Completion)
    $request = $RequestContext.Request
    $response = $RequestContext.Response
    $encoding = if ($request.ContentEncoding) { $request.ContentEncoding } else { [Text.Encoding]::UTF8 }
    $document = $null
    try {
        $document = $encoding.GetString($BodyBytes) | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    } catch { Write-Debug 'The configuration request body could not be parsed.' }
    if ($document -isnot [Collections.IDictionary]) {
        Send-JsonError -Response $response -Request $request -StatusCode 400 -Key 'status.api_body_must_be_a_json_object_831ab327'
        return
    }

    foreach ($key in @($document.Keys)) {
        if ($key -in @('overrides', 'readOnly')) { $document.Remove($key) }
    }
    $id = $Completion.Id
    if ($id -eq 'test-config') {
        $proxyError = Get-StatusConfigProxyAddressError -ParsedDoc $document
        if ($proxyError) {
            Write-ServerErr "test-config write refused: $proxyError"
            Send-JsonError -Response $response -Request $request -StatusCode 400 -Key 'status.api_detail_caf3c2c2' -Arguments @{ detail = $proxyError }
            return
        }
    }
    $schema = $Completion.Schema
    if ($schema -and -not (Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.PoolAdmin.psm1' -RequiredCommand 'Test-YurunaPoolDocValid')) {
        Send-JsonError -Response $response -Request $request -StatusCode 503 -Key 'status.api_write_failed_detail_c07681e1' -Arguments @{ detail = 'the configuration schema validator is unavailable' }
        return
    }
    try {
        $written = Set-YurunaConfigDocument -ID $id -RepoRoot $repoRoot -Path $Completion.Path -Content $document -Writer 'status-editor' `
            -ExpectedRevision $Completion.ExpectedRevision -Confirm:$false -WarningAction Continue -Merge {
                param($current, $posted)
                if ($null -eq $current) { $current = [ordered]@{} }
                $merged = Merge-StatusConfigPost -ID $id -RepoRoot $repoRoot -Current $current -Proposed $posted
                # Framework fields are refused by the document policy even
                # when they would also fail the JSON schema.
                $hasFrameworkFields = $Completion.Merge -eq 'operator-keys' -and @($merged.Keys).Where({ $_ -cne 'active' }).Count -gt 0
                if ($schema -and -not $hasFrameworkFields -and -not (Test-YurunaPoolDocValid -Doc $merged -SchemaName $schema).Ok) {
                    throw 'config-schema-invalid: the document does not satisfy its configuration schema.'
                }
                return $merged
            } 3>&1 | ForEach-Object {
                if ($_ -is [Management.Automation.WarningRecord]) { Write-ServerErr $_.Message }
                else { $_ }
            }
    } catch {
        $failure = $_.Exception.Message
        switch -CaseSensitive -Wildcard ($failure) {
            'config-revision-conflict:*' {
                Send-JsonError -Response $response -Request $request -StatusCode 409 -Key 'status.api_config_revision_conflict' -Reason 'config_revision_conflict'
            }
            'config-key-readonly:*' {
                Send-JsonError -Response $response -Request $request -StatusCode 400 -Key 'status.api_config_leaf_readonly' -Reason 'config_leaf_readonly'
            }
            { $_ -clike 'config-schema-invalid:*' -or $_ -clike 'mirror-*' } {
                Send-JsonError -Response $response -Request $request -StatusCode 400 -Key 'status.api_write_failed_detail_c07681e1' -Arguments @{ detail = $_ }
            }
            default {
                $status = if ($failure -clike 'config-lock-busy:*') { 503 } else { 500 }
                Write-ServerErr "configuration write failed for $id (HTTP $status)"
                Send-JsonError -Response $response -Request $request -StatusCode $status -Key 'status.api_write_failed_detail_c07681e1' -Arguments @{ detail = 'unable to write the configuration' }
            }
        }
        return
    }
    if ($written.Revision -ne 'absent') { $response.Headers.Set('ETag', '"' + $written.Revision + '"') }
    Send-JsonError -Response $response -Request $request -StatusCode 200 -Json (@{ ok = $true; revision = $written.Revision } | ConvertTo-Json -Compress)
}

function Invoke-StatusConfigRoute {
    param($RequestContext, [string]$RoutePath)
    $request = $RequestContext.Request
    $response = $RequestContext.Response
    $method = $request.HttpMethod
    $response.ContentType = 'application/json; charset=utf-8'
    $response.Headers.Set('Cache-Control', 'no-store')

    if ($RoutePath -ieq 'control/config') {
        if ($method -notin @('GET', 'HEAD')) {
            $response.Headers.Set('Allow', 'GET, HEAD')
            Send-JsonError -Response $response -Request $request -StatusCode 405 -Key 'status.api_method_not_allowed_be4fb6a2'
            return
        }
        $rows = @(Get-YurunaConfigDocumentList -Store config -RepoRoot $repoRoot -TestConfigPath $testConfigFile | ForEach-Object {
            @{ id = $_.Id; fileName = $_.FileName; exists = $_.Exists }
        })
        Send-JsonError -Response $response -Request $request -StatusCode 200 -Json (ConvertTo-Json -InputObject $rows -Compress)
        return
    }

    $id = $RoutePath.Substring('control/config/'.Length)
    $info = try { Get-YurunaConfigDocumentInfo -ID $id -RepoRoot $repoRoot } catch { Write-Debug 'The requested configuration id is not registered.' }
    if (-not $info -or $info.Store -ne 'config') {
        Send-JsonError -Response $response -Request $request -StatusCode 404 -Key 'status.error_not_found'
        return
    }
    $selectedPath = if ($id -ceq 'test-config') { $testConfigFile }
    if ($method -in @('GET', 'HEAD')) {
        try {
            $view = Get-StatusConfigView -ID $id -RepoRoot $repoRoot -Path $selectedPath
        } catch {
            $status = if ($_.Exception.Message -clike 'config-id-invalid:*') { 404 } else { 500 }
            $key = if ($status -eq 404) { 'status.error_not_found' } else { 'status.api_yaml_parse_failed_detail_363d5cf4' }
            Send-JsonError -Response $response -Request $request -StatusCode $status -Key $key -Arguments @{ detail = 'unable to read the configuration' }
            return
        }
        if ($view.revision -ne 'absent') { $response.Headers.Set('ETag', '"' + $view.revision + '"') }
        Send-JsonError -Response $response -Request $request -StatusCode 200 -Json (ConvertTo-Json -InputObject $view -Depth 100 -Compress)
        return
    }
    if ($method -ne 'POST') {
        $response.Headers.Set('Allow', 'GET, HEAD, POST')
        Send-JsonError -Response $response -Request $request -StatusCode 405 -Key 'status.api_method_not_allowed_be4fb6a2'
        return
    }
    $record = Get-YurunaConfigDocument -ID $id -RepoRoot $repoRoot -Path $selectedPath -SkipParse
    if (-not $record.Exists -and $info.Seed -eq 'writer') {
        Send-JsonError -Response $response -Request $request -StatusCode 404 -Key 'status.error_not_found'
        return
    }
    $match = [string]$request.Headers['If-Match']
    $none = [string]$request.Headers['If-None-Match']
    if (-not $match -and -not $none) {
        Send-JsonError -Response $response -Request $request -StatusCode 428 -Key 'status.api_config_revision_required' -Reason 'config_revision_required'
        return
    }
    if (-not $record.Exists -and $none -ceq '*' -and -not $match) {
        if ($info.Seed -ne 'never' -and $info.Merge -ne 'operator-keys') {
            Send-JsonError -Response $response -Request $request -StatusCode 400 -Key 'status.api_config_leaf_readonly' -Reason 'config_leaf_readonly'
            return
        }
        $expected = 'absent'
    } elseif ($record.Exists -and -not $none -and $match -ceq ('"' + $record.Revision + '"')) {
        $expected = $record.Revision
    } else {
        Send-JsonError -Response $response -Request $request -StatusCode 409 -Key 'status.api_config_revision_conflict' -Reason 'config_revision_conflict'
        return
    }
    if ($request.ContentLength64 -gt 1MB) {
        Send-JsonError -Response $response -Request $request -StatusCode 413 -Key 'status.api_payload_too_large_1_mb_350b49df'
        return
    }
    Add-PendingRequestBody -RequestContext $RequestContext -Completion ([pscustomobject]@{
        Kind = 'config-document'; Id = $id; Schema = $info.Schema; Merge = $info.Merge; Path = $selectedPath; ExpectedRevision = $expected
        MaximumBytes = 1MB; SizeMessage = 'status.api_payload_too_large_1_mb_350b49df'; Anonymous = $false })
}

# The write half of POST /control/perf-checkpoints, once the whole body is in.
function Invoke-PerfCheckpointWrite {
    param([Parameter(Mandatory)]$RequestContext, [byte[]]$BodyBytes)
    $req = $RequestContext.Request
    $res = $RequestContext.Response
    $encoding = if ($req.ContentEncoding) { $req.ContentEncoding } else { [System.Text.Encoding]::UTF8 }
    $rawBody = $encoding.GetString($(if ($BodyBytes) { $BodyBytes } else { [byte[]]@() }))
    $parsed = $null
    try { $parsed = $rawBody | ConvertFrom-Json -AsHashtable -ErrorAction Stop } catch { $parsed = $null }
    if ($null -eq $parsed -or -not ($parsed -is [System.Collections.IDictionary])) {
        Send-JsonError -Response $res -StatusCode 400 -Request $req -Key 'status.api_body_must_be_a_json_object_831ab327'
        return
    }
    # Bounded, validated copy of the checkpoint list (max 500;
    # name <= 200 chars; offsetMs a nonnegative int). Off-shape
    # entries are dropped, not rejected, so a partial run still
    # records the checkpoints it did capture.
    $cleanCkpts = New-Object System.Collections.ArrayList
    if ($parsed.Contains('checkpoints') -and ($parsed.checkpoints -is [System.Collections.IEnumerable])) {
        foreach ($ck in $parsed.checkpoints) {
            if ($cleanCkpts.Count -ge 500) { break }
            if (-not ($ck -is [System.Collections.IDictionary])) { continue }
            $nm = ''
            if ($ck.Contains('name') -and $null -ne $ck.name) { $nm = [string]$ck.name }
            if ($nm.Length -gt 200) { $nm = $nm.Substring(0, 200) }
            if ([string]::IsNullOrWhiteSpace($nm)) { continue }
            $off = 0
            try { $off = [int]$ck.offsetMs } catch { $off = 0 }
            if ($off -lt 0) { $off = 0 }
            $null = $cleanCkpts.Add([ordered]@{ name = $nm; offsetMs = $off })
        }
    }
    $scriptPathIn = ''
    if ($parsed.Contains('scriptPath') -and $null -ne $parsed.scriptPath) { $scriptPathIn = [string]$parsed.scriptPath }
    if ($scriptPathIn.Length -gt 400) { $scriptPathIn = $scriptPathIn.Substring(0, 400) }
    $srcTag = ''
    if ($parsed.Contains('source') -and $null -ne $parsed.source) { $srcTag = [string]$parsed.source }
    $guestHost = ''
    if ($parsed.Contains('hostname') -and $null -ne $parsed.hostname) { $guestHost = [string]$parsed.hostname }
    $ckptExit = 0
    try { if ($parsed.Contains('exitCode')) { $ckptExit = [int]$parsed.exitCode } } catch { $ckptExit = 0 }
    $remoteIP = ''
    try { $remoteIP = $req.RemoteEndPoint.Address.ToString() } catch { $remoteIP = '' }

    $receivedUtc = [DateTime]::UtcNow.ToString('o')
    $sidecar = [ordered]@{
        schema        = 1
        receivedAtUtc = $receivedUtc
        remoteIp      = $remoteIP
        scriptPath    = $scriptPathIn
        source        = $srcTag
        hostname      = $guestHost
        exitCode      = $ckptExit
        checkpoints   = @($cleanCkpts)
    }
    foreach ($identityField in 'stepInvocationId', 'sequenceInvocationId') {
        if ($parsed.Contains($identityField) -and [string]$parsed[$identityField] -match '^[0-9a-fA-F]{32}$') {
            $sidecar[$identityField] = [string]$parsed[$identityField]
        }
    }

    $ckptDir = Join-Path $repoRoot 'data/perf/checkpoints'
    $writeOk = $false
    try {
        if (-not (Test-Path -LiteralPath $ckptDir)) {
            $null = New-Item -ItemType Directory -Path $ckptDir -Force -ErrorAction SilentlyContinue
        }
        # ':' is illegal in Windows filenames, so the ISO arrival
        # stamp gets colons -> hyphens (same transform Test.Performance uses
        # for cycle JSONL names); the receivedAtUtc field inside keeps
        # the untouched ISO for the window comparison.
        $safeStamp   = $receivedUtc -replace ':', '-'
        $tail        = ([Guid]::NewGuid().ToString('N')).Substring(0, 4)
        $ckptFile    = Join-Path $ckptDir "${safeStamp}__${tail}.json"
        # The checkpoint filename already carries a per-write stamp+guid, so
        # its .tmp sibling is unique per writer without a further suffix.
        $tmpFile     = "$ckptFile.tmp"
        $sidecarJson = $sidecar | ConvertTo-Json -Depth 6 -Compress
        [System.IO.File]::WriteAllText($tmpFile, $sidecarJson)
        [System.IO.File]::Move($tmpFile, $ckptFile, $true)
        $writeOk = $true
        # Light retention: keep the newest ~500 sidecars so the
        # directory can't grow without bound across many cycles.
        $allCkpts = @(Get-ChildItem -LiteralPath $ckptDir -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
        if ($allCkpts.Count -gt 500) {
            foreach ($old in ($allCkpts | Select-Object -Skip 500)) {
                Remove-Item -LiteralPath $old.FullName -Force -ErrorAction SilentlyContinue
            }
        }
    } catch {
        Write-ServerErr "perf-checkpoints: write failed: $($_.Exception.Message)"
    }
    if (-not $writeOk) {
        Send-JsonError -Response $res -StatusCode 500 -Request $req -Key 'status.api_sidecar_write_failed_0ce361a9'
        return
    }
    # Fresh checkpoint data invalidates the memoized aggregates so the
    # next GET re-runs the join (mirrors the POST-recalc invalidation).
    $script:perfAggregatesCache = $null
    $script:perfAggregatesBytes = $null
    $payloadOut = '{"ok":true,"checkpoints":' + $cleanCkpts.Count + '}'
    $body = [System.Text.Encoding]::UTF8.GetBytes($payloadOut)
    $res.ContentLength64 = $body.Length
    $res.OutputStream.Write($body, 0, $body.Length)
    $res.OutputStream.Close()
}

function Step-PendingRequestBody {
    for ($bodyIndex = $pendingBodies.Count - 1; $bodyIndex -ge 0; $bodyIndex--) {
        $bodyRead = $pendingBodies[$bodyIndex]
        $bodyStatus = 'error'
        try { $bodyStatus = Update-StatusBoundedBodyRead -BodyRead $bodyRead } catch {
            Write-ServerErr "request body read failed: $($_.Exception.Message)"
            $bodyStatus = 'error'
        }
        if ($bodyStatus -eq 'reading') { continue }
        $pendingBodies.RemoveAt($bodyIndex)
        $pendingContext = $bodyRead.Tag.RequestContext
        # A configuration save refused here is logged as well (see the
        # /control/test-config region).
        $configSave = $bodyRead.Tag.Completion -and [string]$bodyRead.Tag.Completion.Kind -ceq 'test-config'
        try {
            switch ($bodyStatus) {
                'complete' {
                    if ($bodyRead.Tag.Upload) {
                        Complete-StatusArtifactUpload -RequestContext $pendingContext -Bytes $bodyRead.Bytes -Upload $bodyRead.Tag.Upload
                    } elseif ($bodyRead.Tag.Completion) {
                        switch ([string]$bodyRead.Tag.Completion.Kind) {
                            'config-document' { Invoke-StatusConfigPost -RequestContext $pendingContext -BodyBytes $bodyRead.Bytes -Completion $bodyRead.Tag.Completion }
                            'test-config'      { Invoke-TestConfigWrite -RequestContext $pendingContext -BodyBytes $bodyRead.Bytes }
                            'perf-checkpoints' { Invoke-PerfCheckpointWrite -RequestContext $pendingContext -BodyBytes $bodyRead.Bytes }
                        }
                    } elseif ([string]$bodyRead.Tag.Route -ceq 'host-update') {
                        Invoke-HostUpdateRequest -RequestContext $pendingContext -BodyBytes $bodyRead.Bytes -Loopback ([bool]$bodyRead.Tag.UpdateLoopback) -ProofWire ([string]$bodyRead.Tag.ProofWire)
                    } else {
                        Invoke-HostOperationRequest -RequestContext $pendingContext -BodyBytes $bodyRead.Bytes -Loopback ([bool]$bodyRead.Tag.Loopback) -ProofWire ([string]$bodyRead.Tag.ProofWire)
                    }
                }
                'too_large' {
                    if ($configSave) { Write-ServerErr "test-config write refused: the body exceeds $([long]$bodyRead.Tag.Completion.MaximumBytes) bytes" }
                    $sizeMessage = if ($bodyRead.Tag.Upload) { [string]$bodyRead.Tag.Upload.SizeMessage } elseif ($bodyRead.Tag.Completion) { [string]$bodyRead.Tag.Completion.SizeMessage } else { 'status.api_payload_too_large_4_kb' }
                    Send-JsonReply -Response $pendingContext.Response -Request $pendingContext.Request -StatusCode 413 -Close `
                        -Body ([ordered]@{ ok = $false; reason = 'payload_too_large' }) -MessageKey $sizeMessage
                }
                'timeout' {
                    if ($configSave) { Write-ServerErr 'test-config write refused: the body did not arrive in time' }
                    Send-JsonReply -Response $pendingContext.Response -Request $pendingContext.Request -StatusCode 408 -Close `
                        -Body ([ordered]@{ ok = $false; reason = 'body_timeout' }) -MessageKey 'status.api_request_body_timeout'
                }
                default {
                    if ($bodyRead.Tag.Completion) {
                        if ($configSave) { Write-ServerErr 'test-config write refused: the body could not be read' }
                        # The configuration save and the checkpoint push always answered
                        # a body they could not read; the reply may still reach a client
                        # that is there.
                        Send-JsonError -Response $pendingContext.Response -StatusCode 400 -Request $pendingContext.Request -Key 'status.api_could_not_read_body_aa31dc00'
                    } else {
                        Write-ServerErr 'request body ended with a read error; the connection is dropped.'
                        try { $pendingContext.Response.Abort() } catch { Write-Debug $_ }
                    }
                }
            }
        } catch {
            Write-ServerErr "request body reply failed: $($_.Exception.GetType().FullName): $($_.Exception.Message)"
            try { $pendingContext.Response.Abort() } catch { Write-Debug $_ }
        } finally {
            Close-StatusBoundedBodyRead -BodyRead $bodyRead
        }
    }
}

# The second half of POST /control/host-repair, once the whole body is in:
# validate it against the closed schema, apply loopback defaults, authorize a
# non-loopback caller's repair proof, take the short admission lock, and on
# a spawn decision launch the detached worker and publish the queued state.
# Every outcome is a documented reply; nothing here waits for the repair.
function Invoke-HostOperationRequest {
    param([Parameter(Mandatory)]$RequestContext, [byte[]]$BodyBytes, [bool]$Loopback, [string]$ProofWire)
    $repairRequest = $RequestContext.Request
    $repairResponse = $RequestContext.Response
    try {
        $allowedRung = @(Get-VirtualizationRepairRung -HostPlatform $serverHostPlatform |
                Where-Object { [int]$_.Order -le 4 } | ForEach-Object { [string]$_.Name })
        $repairBody = ConvertFrom-HostRepairRequestBody -Bytes $(if ($BodyBytes) { $BodyBytes } else { [byte[]]@() }) -AllowedRungName $allowedRung -Remote:(-not $Loopback)
        if (-not $repairBody.Valid) {
            $invalidReply = [ordered]@{ ok = $false; reason = [string]$repairBody.Reason }
            if ($repairBody.Field) { $invalidReply['field'] = [string]$repairBody.Field }
            Send-JsonReply -Response $repairResponse -Request $repairRequest -StatusCode 400 -Body $invalidReply `
                -MessageKey 'status.api_request_body_invalid' -MessageArguments @{ reason = [string]$repairBody.Reason; field = $(if ($repairBody.Field) { [string]$repairBody.Field } else { '-' }) }
            return
        }
        $repairSummary = Get-HostRepairSummaryCached
        $repairCeiling = if ($repairBody.MaxRung) { [string]$repairBody.MaxRung } else { [string]$repairSummary.ceiling }
        if ($repairSummary.availability -ne 'available' -or -not $repairCeiling) {
            Send-JsonReply -Response $repairResponse -Request $repairRequest -StatusCode 503 -Body ([ordered]@{ ok = $false; reason = 'repair_unavailable' }) `
                -MessageKey 'status.api_host_repair_unavailable' -MessageArguments @{ reason = $(if ($repairSummary.reason) { [string]$repairSummary.reason } else { 'no_qualified_rung' }) }
            return
        }
        $repairRequestID = if ($repairBody.RequestIdSupplied) { [string]$repairBody.RequestID } else { New-StatusOperationID }
        $repairChannel = 'listener'
        if (-not $Loopback) {
            # The repair proof is its own layer: the generic guard above has
            # already checked the transport header and the legacy control
            # proof, and neither authorizes a repair. The proof is read from
            # its own header, never from X-Yuruna-Control.
            if (-not (Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.HostOperationAuthorization.psm1' -RequiredCommand 'Test-YurunaHostRepairAuthorization')) {
                Send-JsonReply -Response $repairResponse -Request $repairRequest -StatusCode 403 -Body ([ordered]@{ ok = $false; reason = 'repair_verifier_unavailable' }) `
                    -MessageKey 'status.api_host_repair_authorization_refused' -MessageArguments @{ reason = 'repair_verifier_unavailable' }
                return
            }
            $repairAuthorization = Test-YurunaHostRepairAuthorization -ProofWire $ProofWire -HostID (Get-ArchiveHostID) -RequestID $repairRequestID -Tier 'restart' -MaxRung $repairCeiling
            if (-not $repairAuthorization.Authorized) {
                $refusalStatus = [int]$repairAuthorization.HttpStatus
                if ($refusalStatus -lt 400) { $refusalStatus = 403 }
                Send-JsonReply -Response $repairResponse -Request $repairRequest -StatusCode $refusalStatus -Body ([ordered]@{ ok = $false; reason = [string]$repairAuthorization.Reason }) `
                    -MessageKey 'status.api_host_repair_authorization_refused' -MessageArguments @{ reason = [string]$repairAuthorization.Reason }
                return
            }
            $repairChannel = 'remote'
        }
        $repairAdmission = Request-HostRepairAdmission -RequestID $repairRequestID -Channel $repairChannel -Tier 'restart' -MaxRung $repairCeiling `
            -RuntimeDir $runtimeDir -HostPlatform $serverHostPlatform -AdmissionLockTimeoutMs 1000 -Confirm:$false
        $repairLaunch = $null
        if ([string]$repairAdmission.Decision -ceq 'spawn') {
            # See https://yuruna.link/42e5cdfd-0045
            $repairLaunch = [pscustomobject]@{ Launched = $false; Reason = 'launcher_failed' }
            $repairPrivateUnavailable = $false
            try {
                $workDirectory = Get-HostRepairPrivateWorkDir
                if ($workDirectory -and $workDirectory -isnot [string] -and $workDirectory.PSObject.Properties['Path']) {
                    $workDirectory = if ($workDirectory.PSObject.Properties['Resolved'] -and -not $workDirectory.Resolved) { $null } else { [string]$workDirectory.Path }
                }
                if ([string]::IsNullOrWhiteSpace([string]$workDirectory)) {
                    $repairPrivateUnavailable = $true
                    $repairLaunch = [pscustomobject]@{ Launched = $false; Reason = 'private_state_unavailable' }
                } else {
                    $repairStdIn = Join-Path ([string]$workDirectory) 'stdin.empty'
                    if (-not [System.IO.File]::Exists($repairStdIn)) { [System.IO.File]::WriteAllBytes($repairStdIn, [byte[]]@()) }
                    $repairVector = @(New-HostRepairWorkerArgumentList -RepoRoot $workerRoot -RequestID $repairRequestID -Budget (New-HostRepairBudget))
                    $repairAttempt = 0
                    $null = [int]::TryParse([string]$repairAdmission.Attempt, [ref]$repairAttempt)
                    if ($repairAttempt -lt 1) { $repairAttempt = 1 }
                    # A relaunch reuses the attempt number, and the earlier
                    # launch's transcripts are the evidence of why it failed.
                    $repairStem = Get-StatusWorkerTranscriptStem -Directory ([string]$workDirectory) -Stem ('{0}.{1}' -f $repairRequestID, $repairAttempt)
                    $repairLaunch = Start-StatusWorker -Directory ([string]$workDirectory) -StdInPath $repairStdIn -ScriptPath $hostRepairEntry `
                        -ArgumentList $repairVector -TranscriptStem $repairStem
                }
            } finally {
                $launchOutcome = if ($repairLaunch -and $repairLaunch.Launched) { 'started' } else { 'launch-failed' }
                $launchRecord = Save-StatusLaunchOutcome -Argument @{ RequestID = $repairRequestID; Outcome = $launchOutcome; Launch = $repairLaunch } -Record {
                    param([hashtable]$A, [int]$Attempt)
                    $null = $Attempt
                    Set-HostRepairLaunchOutcome -RequestID $A.RequestID -Outcome $A.Outcome -Launch $A.Launch -Confirm:$false
                }
                if (-not $launchRecord.Saved) {
                    Write-ServerErr "control/host-repair could not record launch outcome '$launchOutcome' for $repairRequestID after $($launchRecord.Attempts) attempt(s); admission reads it as pending until the queued expiry: $(@($launchRecord.Failure) -join '; ')"
                }
            }
            if ($repairPrivateUnavailable) {
                Send-JsonReply -Response $repairResponse -Request $repairRequest -StatusCode 503 -Body ([ordered]@{ ok = $false; reason = 'private_state_unavailable' }) `
                    -MessageKey 'status.api_private_state_unavailable' -MessageArguments @{ reason = 'work_directory_unavailable' }
                return
            }
            if ($repairLaunch -and $repairLaunch.Launched) {
                try { $null = Publish-HostRepairQueuedState -RuntimeDir $runtimeDir -RequestID $repairRequestID -Channel $repairChannel } catch {
                    Write-ServerErr "control/host-repair could not publish the queued state: $($_.Exception.Message)"
                }
            }
        }
        $admissionReply = Get-HostRepairAdmissionReply -Admission $repairAdmission -Launch $repairLaunch -Ceiling $repairCeiling `
            -StateUrl $hostRepairStateUrl -StartCycleStateUrl $startCycleStateUrl
        Send-JsonReply -Response $repairResponse -Request $repairRequest -StatusCode $admissionReply.StatusCode -Body $admissionReply.Body `
            -MessageKey $admissionReply.MessageKey -MessageArguments $admissionReply.MessageArguments
    } catch {
        Write-ServerErr "control/host-repair failed: $($_.Exception.GetType().FullName): $($_.Exception.Message)"
        Send-JsonReply -Response $repairResponse -Request $repairRequest -StatusCode 500 -Body ([ordered]@{ ok = $false; reason = 'internal_error' }) `
            -MessageKey 'status.api_internal_error'
    }
}

# The second half of POST /control/host-update, once the whole body is in:
# validate it against the closed schema, require the yup1 proof from a caller
# that is not this host itself, refuse a host with no controller and a scope
# the controller does not run, then queue the request in one journal
# transaction. Nothing is launched: the host controller claims the queued row.
# The drain is always after-cycle, so no HTTP request can end a running cycle.
function Invoke-HostUpdateRequest {
    param([Parameter(Mandatory)]$RequestContext, [byte[]]$BodyBytes, [bool]$Loopback, [string]$ProofWire)
    $updateRequest = $RequestContext.Request
    $updateResponse = $RequestContext.Response
    try {
        $updateBody = ConvertFrom-HostUpdateRequestBody -Bytes $(if ($BodyBytes) { $BodyBytes } else { [byte[]]@() })
        if (-not $updateBody.Valid) {
            $invalidReply = [ordered]@{ ok = $false; reason = [string]$updateBody.Reason }
            if ($updateBody.Field) { $invalidReply['field'] = [string]$updateBody.Field }
            Send-JsonReply -Response $updateResponse -Request $updateRequest -StatusCode 400 -Body $invalidReply `
                -MessageKey 'status.api_request_body_invalid' -MessageArguments @{ reason = [string]$updateBody.Reason; field = $(if ($updateBody.Field) { [string]$updateBody.Field } else { '-' }) }
            return
        }
        $updateChannel = 'listener'
        if (-not $Loopback) {
            # The update proof is its own layer: the generic guard has already
            # checked the transport header and the legacy control proof, and
            # neither authorizes an update. The proof binds the request id,
            # so a remote caller must name one.
            if ([string]::IsNullOrEmpty($ProofWire)) {
                Send-JsonReply -Response $updateResponse -Request $updateRequest -StatusCode 403 -Body ([ordered]@{ ok = $false; reason = 'update_proof_missing' }) `
                    -MessageKey 'status.api_host_update_proof_missing'
                return
            }
            if (-not $updateBody.RequestIdSupplied) {
                Send-JsonReply -Response $updateResponse -Request $updateRequest -StatusCode 400 -Body ([ordered]@{ ok = $false; reason = 'invalid_value'; field = 'requestId' }) `
                    -MessageKey 'status.api_request_body_invalid' -MessageArguments @{ reason = 'invalid_value'; field = 'requestId' }
                return
            }
            if (-not (Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.HostOperationAuthorization.psm1' -RequiredCommand 'Test-YurunaHostUpdateAuthorization')) {
                Send-JsonReply -Response $updateResponse -Request $updateRequest -StatusCode 403 -Body ([ordered]@{ ok = $false; reason = 'update_verifier_failed' }) `
                    -MessageKey 'status.api_host_update_authorization_refused' -MessageArguments @{ reason = 'update_verifier_failed' }
                return
            }
            $authorizationArguments = @{
                ProofWire = $ProofWire; HostID = (Get-ArchiveHostID); RequestID = [string]$updateBody.RequestID; Scope = [string]$updateBody.Scope
                DrainSeconds = [int]$updateBody.DrainSeconds; ExpectCommit = $(if ($updateBody.ExpectCommit) { [string]$updateBody.ExpectCommit } else { '' })
            }
            $updateAuthorization = Test-YurunaHostUpdateAuthorization @authorizationArguments
            if (-not $updateAuthorization.Authorized) {
                Send-JsonReply -Response $updateResponse -Request $updateRequest -StatusCode 403 -Body ([ordered]@{ ok = $false; reason = [string]$updateAuthorization.Reason }) `
                    -MessageKey 'status.api_host_update_authorization_refused' -MessageArguments @{ reason = [string]$updateAuthorization.Reason }
                return
            }
            $updateChannel = 'remote'
        }
        # Read from the lock now, not from the cached summary: a request
        # nobody will run is never queued.
        if ([string](Get-HostUpdateControllerLockState) -cne 'held') {
            Send-JsonReply -Response $updateResponse -Request $updateRequest -StatusCode 503 -Body ([ordered]@{ ok = $false; reason = 'controller_absent' }) `
                -MessageKey 'status.api_host_update_controller_absent'
            return
        }
        $updateSummary = Get-HostUpdateSummaryCached
        $updateScopes = if ([string]$updateSummary.scopes) { @(([string]$updateSummary.scopes).Split(',')) } else { @('restart') }
        if ($updateScopes -cnotcontains [string]$updateBody.Scope) {
            Send-JsonReply -Response $updateResponse -Request $updateRequest -StatusCode 409 -Body ([ordered]@{ ok = $false; reason = 'scope_unavailable'; scope = [string]$updateBody.Scope }) `
                -MessageKey 'status.api_host_update_scope_unavailable' -MessageArguments @{ scope = [string]$updateBody.Scope }
            return
        }
        $updateRequestID = if ($updateBody.RequestIdSupplied) { [string]$updateBody.RequestID } else { New-StatusOperationID }
        $admissionArguments = @{
            RequestID = $updateRequestID; Channel = $updateChannel; Scope = [string]$updateBody.Scope; Drain = 'after-cycle'; DrainSeconds = [int]$updateBody.DrainSeconds
            RuntimeDir = $runtimeDir; HostPlatform = $serverHostPlatform; AdmissionLockTimeoutMs = 1000
        }
        if ($updateBody.ExpectCommit) { $admissionArguments.ExpectCommit = [string]$updateBody.ExpectCommit }
        $updateAdmission = Request-HostUpdateAdmission @admissionArguments -Confirm:$false
        $admissionReply = Get-HostUpdateAdmissionReply -Admission $updateAdmission -RequestID $updateRequestID -Scope ([string]$updateBody.Scope) `
            -StateUrl $hostUpdateStateUrl -RepairStateUrl $hostRepairStateUrl -StartCycleStateUrl $startCycleStateUrl
        Send-JsonReply -Response $updateResponse -Request $updateRequest -StatusCode $admissionReply.StatusCode -Body $admissionReply.Body `
            -MessageKey $admissionReply.MessageKey -MessageArguments $admissionReply.MessageArguments
    } catch {
        Write-ServerErr "control/host-update failed: $($_.Exception.GetType().FullName): $($_.Exception.Message)"
        Send-JsonReply -Response $updateResponse -Request $updateRequest -StatusCode 500 -Body ([ordered]@{ ok = $false; reason = 'internal_error' }) `
            -MessageKey 'status.api_internal_error'
    }
}

# See https://yuruna.link/42185271-0012
function Submit-CycleRequest {
    param([Parameter(Mandatory)]$Request, [Parameter(Mandatory)]$Response)
    $startCycleDirectory = Get-StatusWorkerDirectory -Name 'start-cycle' -ServedRoot $servedRootSet -Confirm:$false
    if (-not $startCycleDirectory.Resolved) {
        $privateReason = ([string]$startCycleDirectory.Reason).Replace('-', '_')
        Send-JsonReply -Response $Response -Request $Request -StatusCode 503 -Body ([ordered]@{ ok = $false; reason = 'private_state_unavailable' }) `
            -MessageKey 'status.api_private_state_unavailable' -MessageArguments @{ reason = $privateReason }
        return
    }
    $startCycleOperation = New-StatusOperationID
    $startCycleReservation = Request-StartCycleReservation -OperationID $startCycleOperation -RuntimeDir $runtimeDir `
        -AdmissionLockTimeoutMs 1000 -Confirm:$false
    $startCycleLaunch = $null
    if ([string]$startCycleReservation.Decision -ceq 'reserved') {
        $startCycleGeneration = [string]$startCycleReservation.Generation
        $startCycleLaunch = [pscustomobject]@{ Launched = $false; Reason = 'launcher_failed' }
        try {
            $startCycleLaunch = Start-StatusWorker -Directory $startCycleDirectory.Path -StdInPath $startCycleDirectory.StdInPath `
                -ScriptPath $startCycleWorker -TranscriptStem $startCycleOperation `
                -ArgumentList @('-OperationID', $startCycleOperation, '-Generation', $startCycleGeneration, '-RuntimeDir', $runtimeDir,
                    '-CleanupScriptPath', $startCycleCleanupScript, '-RunnerScriptPath', $startCycleRunnerScript, '-WorkingDirectory', $repoRoot)
        } finally {
            $startCycleOutcome = if ($startCycleLaunch -and $startCycleLaunch.Launched) { 'started' } else { 'launch-failed' }
            $startCycleRecord = Save-StatusLaunchOutcome -Argument @{
                OperationId = $startCycleOperation; Generation = $startCycleGeneration; Outcome = $startCycleOutcome; Launch = $startCycleLaunch
            } -Record {
                param([hashtable]$A, [int]$Attempt)
                $null = $Attempt
                Set-StartCycleLaunch -OperationID $A.OperationId -Generation $A.Generation -Outcome $A.Outcome -Launch $A.Launch
            }
            if (-not $startCycleRecord.Saved) {
                Write-ServerErr "start-cycle could not record launch outcome '$startCycleOutcome' for $startCycleOperation after $($startCycleRecord.Attempts) attempt(s); the reservation stays until this listener exits: $(@($startCycleRecord.Failure) -join '; ')"
            }
        }
    }
    $startCycleReply = Get-StartCycleAdmissionReply -Reservation $startCycleReservation -Launch $startCycleLaunch `
        -OperationID $startCycleOperation -StateUrl $startCycleStateUrl -RepairStateUrl $hostRepairStateUrl
    Send-JsonReply -Response $Response -Request $Request -StatusCode $startCycleReply.StatusCode -Body $startCycleReply.Body `
        -MessageKey $startCycleReply.MessageKey -MessageArguments $startCycleReply.MessageArguments
}
# --- REGION: Send-ArchiveDigest
# A guest whose update script runs outside the fetch envelope (the Windows
# updater) has no seeded digest for the archive it fetches. It asks here: the
# commit this host serves and the SHA-256 of that commit's archive, under an
# HMAC of its nonce, the archive kind, the commit and the digest with this
# host's guest-channel key, so the answer is the host's own; it then fetches the
# archive by commit and extracts it only when the bytes match.
function Send-ArchiveDigest {
    param($Response, $Request)
    $kind = [string]$Request.QueryString['archive']
    $nonce = [string]$Request.QueryString['nonce']
    if ($kind -cnotin @('framework', 'project')) {
        Send-JsonReply -Response $Response -Request $Request -StatusCode 400 -Body ([ordered]@{ ok = $false; reason = 'bad_archive' }) `
            -MessageKey 'status.api_query_invalid' -MessageArguments @{ reason = 'must be framework or project'; field = 'archive' }
        return
    }
    if ($nonce -cnotmatch '^[0-9a-f]{16,128}$') {
        Send-JsonReply -Response $Response -Request $Request -StatusCode 400 -Body ([ordered]@{ ok = $false; reason = 'bad_nonce' }) `
            -MessageKey 'status.api_query_invalid' -MessageArguments @{ reason = 'must be 16 to 128 lowercase hex characters'; field = 'nonce' }
        return
    }
    $channelKey = ''
    try { $channelKey = Get-YurunaGuestChannelKey } catch { Write-ServerErr "guest-channel key read failed: $($_.Exception.Message)" }
    if (-not $channelKey) {
        Send-JsonReply -Response $Response -Request $Request -StatusCode 404 -Body ([ordered]@{ ok = $false; reason = 'no_guest_channel_key' }) `
            -MessageKey 'status.api_guest_channel_key_absent'
        return
    }
    $repoDir = if ($kind -eq 'framework') { $repoRoot } else { Join-Path $repoRoot 'data/work/project' }
    if (-not (Test-Path -LiteralPath (Join-Path $repoDir '.git'))) {
        Send-JsonReply -Response $Response -Request $Request -StatusCode 404 -Body ([ordered]@{ ok = $false; reason = 'repository_absent' }) `
            -MessageKey 'status.api_project_repo_not_present_on_host_885e6338'
        return
    }
    if (-not (Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.HostGit.psm1' -RequiredCommand @('Get-YurunaGitArchiveDigest', 'Get-YurunaFrameworkArchiveExcludePath'))) {
        Send-JsonReply -Response $Response -Request $Request -StatusCode 503 -Body ([ordered]@{ ok = $false; reason = 'listener_dependency_missing' }) `
            -MessageKey 'status.api_listener_dependency_missing'
        return
    }
    $head = & git -C $repoDir rev-parse HEAD 2>$null
    $commit = if ($LASTEXITCODE -eq 0) { ([string]$head).Trim() } else { '' }
    $exclude = if ($kind -eq 'framework') { @(Get-YurunaFrameworkArchiveExcludePath) } else { @() }
    # Building the archive to hash it costs a git archive; the digest of a
    # commit never changes, so it is kept per repository and commit.
    if (-not (Get-Variable -Name ArchiveDigestCache -Scope Script -ErrorAction SilentlyContinue)) { $script:ArchiveDigestCache = @{} }
    $slot = "$kind|$commit|$($exclude -join ',')"
    $sha256 = ''
    if ($commit -cmatch '^[0-9a-f]{40}$') {
        if ($script:ArchiveDigestCache.ContainsKey($slot)) { $sha256 = $script:ArchiveDigestCache[$slot] }
        else {
            $sha256 = Get-YurunaGitArchiveDigest -RepoDir $repoDir -Commit $commit -ExcludePath $exclude
            if ($sha256) {
                if ($script:ArchiveDigestCache.Count -ge 8) { $script:ArchiveDigestCache.Clear() }
                $script:ArchiveDigestCache[$slot] = $sha256
            }
        }
    }
    if ($sha256 -cnotmatch '^[0-9a-f]{64}$') {
        Write-ServerErr "archive-digest: no digest for $kind at '$commit'"
        Send-JsonReply -Response $Response -Request $Request -StatusCode 503 -Body ([ordered]@{ ok = $false; reason = 'digest_unavailable' }) `
            -MessageKey 'status.api_internal_error'
        return
    }
    $digestHostID = Get-ArchiveHostID
    $proof = Get-YurunaGuestChannelProof -Key $channelKey -HostID $digestHostID -Nonce $nonce -Scope 'archive-digest' -Value @($kind, $commit, $sha256)
    Send-JsonReply -Response $Response -Request $Request -StatusCode 200 -Body ([ordered]@{
            ok = $true; archive = $kind; commit = $commit; sha256 = $sha256; hostID = $digestHostID; proof = $proof })
}
# --- REGION: Get-TestConfigChannelProof
# The guest-channel answer to /control/test-config?nonce=: this host's id and an
# HMAC under its guest-channel key of the nonce and the two clone URLs the
# document serves, an absent or non-string URL counting as empty. $null for a
# malformed nonce or a host with no key, which then answer the document alone.
function Get-TestConfigChannelProof {
    param($Document, [string]$Nonce)
    if ($Nonce -cnotmatch '^[0-9a-f]{16,128}$') { return $null }
    $channelKey = ''
    try { $channelKey = Get-YurunaGuestChannelKey } catch { Write-ServerErr "guest-channel key read failed: $($_.Exception.Message)" }
    if (-not $channelKey) { return $null }
    $repositories = if ($Document -is [System.Collections.IDictionary]) { $Document['repositories'] } else { $null }
    $urls = foreach ($name in 'frameworkUrl', 'projectUrl') {
        $url = if ($repositories -is [System.Collections.IDictionary]) { $repositories[$name] } else { $null }
        if ($url -is [string]) { $url } else { '' }
    }
    $channelHostID = Get-ArchiveHostID
    return [ordered]@{
        hostID = $channelHostID
        proof  = Get-YurunaGuestChannelProof -Key $channelKey -HostID $channelHostID -Nonce $Nonce -Scope 'test-config' -Value $urls
    }
}
# --- REGION: Send-GitArchive
# See https://yuruna.link/42fffc2c-0013
function Send-GitArchive {
    <#
    .SYNOPSIS
        Stream committed framework or project content with origin and revision sidecars.
    .DESCRIPTION
        ?commit=<40 hex> selects a commit the checkout holds, so a service VM
        can ask for the exact commit its seed names and check the bytes against
        the digest seeded beside it. Without it the checkout's HEAD is served.
        Test.HostGit's Export-YurunaGitArchive builds the archive, the same
        construction the seed renderer hashes.
    #>
    param($Response, $Request, $Context, [string]$RepoDir, [string]$ErrorLabel, [string[]]$ExcludePath = @())
    $tmp = [System.IO.Path]::GetTempFileName()
    try {
        $requested = [string]$Request.QueryString['commit']
        if ($requested -and $requested -cnotmatch '^[0-9a-f]{40}$') {
            $Response.StatusCode = 400
            $body = [System.Text.Encoding]::UTF8.GetBytes('commit must be 40 lowercase hex characters')
            $Response.OutputStream.Write($body, 0, $body.Length)
            $Response.OutputStream.Close()
            return
        }
        if (-not (Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.HostGit.psm1' -RequiredCommand 'Export-YurunaGitArchive')) {
            $Response.StatusCode = 503
            $body = [System.Text.Encoding]::UTF8.GetBytes('git archive unavailable')
            $Response.OutputStream.Write($body, 0, $body.Length)
            $Response.OutputStream.Close()
            return
        }
        $commit = $requested
        if (-not $commit) {
            $head = & git -C $RepoDir rev-parse HEAD 2>$null
            $commit = if ($LASTEXITCODE -eq 0) { ([string]$head).Trim() } else { '' }
        }
        $originUrl = & git -C $RepoDir config --get remote.origin.url 2>$null
        $archiveKey = $commit + '|' + [string]$originUrl + '|' + ($ExcludePath -join ',')
        if (-not (Get-Variable -Name GitArchiveCache -Scope Script -ErrorAction SilentlyContinue)) { $script:GitArchiveCache = @{} }
        $cacheSlot = $RepoDir + '|' + $commit
        if ($commit -match '^[0-9a-f]{40}$' -and $script:GitArchiveCache.ContainsKey($cacheSlot) -and $script:GitArchiveCache[$cacheSlot].Key -ceq $archiveKey) {
            $bytes = $script:GitArchiveCache[$cacheSlot].Bytes
            $Response.ContentType = 'application/gzip'
            $Response.Headers.Add('Cache-Control', 'no-store')
            $Response.ContentLength64 = $bytes.Length
            if ($Request.HttpMethod -ne 'HEAD') { $Response.OutputStream.Write($bytes, 0, $bytes.Length) }
            $Response.OutputStream.Close()
            return
        }
        $made = Export-YurunaGitArchive -RepoDir $RepoDir -Commit $commit -ExcludePath $ExcludePath -OutFile $tmp -Confirm:$false
        if (-not $made.Ok) {
            $Response.StatusCode = if ($requested) { 404 } else { 500 }
            $body = [System.Text.Encoding]::UTF8.GetBytes('git archive failed')
            $Response.OutputStream.Write($body, 0, $body.Length)
            $Response.OutputStream.Close()
            return
        }
        $bytes = [System.IO.File]::ReadAllBytes($tmp)
        # A few commits per repository: HEAD plus the commits the service VMs
        # built from it ask for.
        if ($script:GitArchiveCache.Count -ge 6 -and -not $script:GitArchiveCache.ContainsKey($cacheSlot)) { $script:GitArchiveCache.Clear() }
        $script:GitArchiveCache[$cacheSlot] = @{ Key = $archiveKey; Bytes = $bytes }
        $Response.ContentType = 'application/gzip'
        $Response.Headers.Add('Cache-Control', 'no-store')
        $Response.ContentLength64 = $bytes.Length
        if ($Request.HttpMethod -ne 'HEAD') { $Response.OutputStream.Write($bytes, 0, $bytes.Length) }
        $Response.OutputStream.Close()
    } catch {
        Write-ServerErr "${ErrorLabel}: $($_.Exception.Message)"
        try { $Context.Response.Abort() } catch { Write-Debug $_ }
    } finally {
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
}
# --- REGION: Archived cycle results (poolStorage move mode)
# See https://yuruna.link/42e5cdfd-0045
function Get-ArchiveHostID {
    # The listener may start before host.uuid exists, and host repair can
    # replace it. Read the small local identity file rather than retaining an
    # empty or old audience that rejects correctly bound control proofs.
    try {
        return [IO.File]::ReadAllText((Join-Path $runtimeDir 'host.uuid')).Trim()
    } catch { return '' }
}

function Get-SyzygyNasSummary {
    # This identity is public. Only the NAS setup answers belong here, never
    # the configuration mapping, local SMB accounts or host mount points.
    param($Config)
    $storage = if ($Config -is [Collections.IDictionary]) { $Config['networkStorage'] }
    if ($storage -isnot [Collections.IDictionary] -or $storage['labStorageRoot']) { return }

    $folder = $storage['labFolder']
    $nas = [ordered]@{}
    foreach ($tier in 'pool', 'stash', 'images') {
        $prefix = if ($tier -eq 'images') { 'imageStorage' } else { "${tier}Storage" }
        $path = $storage["${prefix}NetworkPath"]
        $account = $storage["${prefix}SmbAccount"]
        if ($path -isnot [string] -or $account -isnot [string]) { continue }
        # Accept an SMB account (including DOMAIN\user), never a credential
        # string, vault reference or user information embedded in a UNC host.
        $account = $account.Trim()
        if ($account -notmatch '\A(?:[\p{L}\p{N}._-]+\\)?[\p{L}\p{M}\p{N} ._@$-]+\z') { continue }
        $path = $path.Trim().Replace('\', '/').TrimEnd('/')
        if ($path -notmatch '\A//[\p{L}\p{N}_-][\p{L}\p{N}._-]*(?:/[^/:*?"<>|\p{Cc}]+)+\z' -or
            $path -match '/\.{1,2}/') { continue }

        # Only pool and stash carry the LabFolder. Shared images are directly
        # under the share root. Do not guess a parent for an unrelated path.
        if ($tier -eq 'images') {
            $suffix = '/yuruna.images'
            if ($path -notmatch '\A//[^/]+/[^/]+/yuruna\.images\z') { continue }
        } else {
            if ($folder -isnot [string] -or [string]::IsNullOrWhiteSpace($folder)) { continue }
            $suffix = "/$($folder.Replace('\', '/'))/yuruna.$tier"
            if (-not $path.EndsWith($suffix, [StringComparison]::OrdinalIgnoreCase)) { continue }
        }
        $parent = $path.Substring(0, $path.Length - $suffix.Length)
        if ($parent -notmatch '\A//[^/]+/') { continue }
        $nas["${tier}ParentDirectory"] = $parent
        $nas["${tier}Account"] = $account
    }
    if ($nas.Count) { return $nas }
}

# The runner holds the pool share only during a cycle, so between cycles this
# server mounts it to answer a request for an archived cycle, under a lease of
# its own, and releases it once no such request has come for
# ArchiveMountIdleSeconds. A mount that failed is not tried again for
# ArchiveMountRetrySeconds, so an unreachable server stalls one request, not
# every one.
# See https://yuruna.link/428405a0-0015
$script:ArchiveMountIdleSeconds = 120
$script:ArchiveMountRetrySeconds = 300
$script:ArchiveMount = $null
$script:ArchiveMountUsedMs = 0L
$script:ArchiveMountFailedMs = 0L

function Request-ArchiveMount {
    # $true when the share is mounted for this server's lease. On Linux the mount
    # runs through the passwordless sudoers rule the runner's own mount uses.
    param([Parameter(Mandatory)]$Config)
    $now = [Environment]::TickCount64
    if ($script:ArchiveMountFailedMs -gt 0 -and ($now - $script:ArchiveMountFailedMs) -lt ($script:ArchiveMountRetrySeconds * 1000)) { return $false }
    if (-not (Get-Command Enter-PoolStorageMount -ErrorAction SilentlyContinue)) { return $false }
    # The mount reads the share's password from the vault.
    if (-not (Get-Command Get-Password -ErrorAction SilentlyContinue) -and (Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.Extension.psm1' -RequiredCommand 'Import-Extension')) {
        try { $null = Import-Extension -Area 'authentication' -RequireSingle } catch { Write-ServerErr "archive mount: authentication extension unavailable: $($_.Exception.Message)" }
    }
    if (Enter-PoolStorageMount -Config $Config -Holder 'host-service' -RuntimeDir $runtimeDir -SkipWriteProbe -Confirm:$false -WarningAction SilentlyContinue -InformationAction SilentlyContinue) {
        $script:ArchiveMount = $Config
        $script:ArchiveMountFailedMs = 0L
        return $true
    }
    $script:ArchiveMountFailedMs = $now
    Write-ServerErr "archive mount: $($Config.NetworkPath) did not mount at $($Config.LocalPath): $(Get-PoolStorageLastMountError)"
    return $false
}

function Step-ArchiveMountRelease {
    # Called on every loop pass, which wakes at least every 15 s. -Force releases
    # at once, for the server's exit.
    param([switch]$Force)
    if (-not $script:ArchiveMount) { return }
    if (-not $Force -and ([Environment]::TickCount64 - $script:ArchiveMountUsedMs) -lt ($script:ArchiveMountIdleSeconds * 1000)) { return }
    $release = Exit-PoolStorageMount -Config $script:ArchiveMount -Holder 'host-service' -RuntimeDir $runtimeDir -Confirm:$false
    $script:ArchiveMount = $null
    if (-not $release.Released -and -not $release.Kept -and $release.Detail) {
        Write-ServerErr "archive mount: $($release.Detail)"
    }
}

function Get-ArchiveCycleRoot {
    # Resolved per call through the configuration module, so an operator
    # edit to test.config.yml is observed on the next request exactly like every
    # other handler here. Returns '' when pool storage is unconfigured or the
    # share cannot be mounted.
    try {
        if (-not (Get-Command Get-YurunaPoolStorageConfig -ErrorAction SilentlyContinue)) { return '' }
        $hid = Get-ArchiveHostID
        if ([string]::IsNullOrWhiteSpace($hid)) { return '' }
        if (-not (Test-Path -LiteralPath $testConfigFile)) { return '' }
        $psCfg = Get-YurunaPoolStorageConfig -Config (Get-YurunaConfigContent -ID test-config -RepoRoot $repoRoot -Path $testConfigFile) -WarningAction SilentlyContinue
        if (-not $psCfg) { return '' }
        # A lease even when a cycle has the share mounted, so the cycle's release
        # at its end leaves the share to this server until it is idle.
        if (-not ($script:ArchiveMount -and $script:ArchiveMount.LocalPath -ceq $psCfg.LocalPath)) {
            if ($script:ArchiveMount) { Step-ArchiveMountRelease -Force }
            if (-not (Request-ArchiveMount -Config $psCfg)) { return '' }
        }
        $script:ArchiveMountUsedMs = [Environment]::TickCount64
        $root = Get-PoolStorageCycleRootPath -Config $psCfg -HostID $hid
        if (-not (Test-Path -LiteralPath $root)) { return '' }
        return $root
    } catch { return '' }
}

function ConvertTo-ArchiveRelativePath {
    # See https://yuruna.link/42e5cdfd-0045
    param([string]$Rel)
    $norm = ($Rel -replace '\\', '/').TrimStart('/')
    if ([string]::IsNullOrWhiteSpace($norm)) { return '' }
    $parts = @($norm -split '/' | Where-Object { $_ -ne '' })
    if ($parts.Count -eq 0) { return '' }
    if ($parts[0] -like 'history.*') {
        if ($parts.Count -lt 2) { return '' }
        $parts = @($parts[1..($parts.Count - 1)])
    }
    $parts[0] = $parts[0] -replace '\.incomplete$', '' -replace '\.aborted\.[^/]+$', ''
    if ($parts[0] -notmatch '^\d{6}\..+\..+\..+') { return '' }
    return ($parts -join '/')
}

function Resolve-ArchivedLogPath {
    # The full local-path -> share-path fallback: '' when there is no archive, no
    # mapping, or nothing at the mapped location.
    param([string]$Rel)
    # The name first: only a path inside a cycle folder may mount the share.
    $mapped = ConvertTo-ArchiveRelativePath -Rel $Rel
    if ([string]::IsNullOrWhiteSpace($mapped)) { return '' }
    $root = Get-ArchiveCycleRoot
    if ([string]::IsNullOrWhiteSpace($root)) { return '' }
    $candidate = Join-Path $root ($mapped -replace '/', [System.IO.Path]::DirectorySeparatorChar)
    if (Test-Path -LiteralPath $candidate) { return $candidate }
    return ''
}

# Folders the completion sentinel was seen in, by name, with the folder's
# last-write time at that moment. A finished copy is never written again, so a
# later listing skips the existence check for every folder whose last-write time
# still matches, and pays it only for new folders and ones changed since.
$script:ArchiveCompleteMark = @{}

function Get-ArchivedCycleEntry {
    # See https://yuruna.link/42e5cdfd-0045
    $root = Get-ArchiveCycleRoot
    if ([string]::IsNullOrWhiteSpace($root)) { return @() }
    try {
        $known = $script:ArchiveCompleteMark
        if ($known -isnot [hashtable]) { $known = @{} }
        $marks = @{}
        $found = [System.Collections.Generic.List[object]]::new()
        foreach ($dir in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
            if ($dir.Name -notmatch '^\d{6}\..+\..+\..+') { continue }
            $stamp = $dir.LastWriteTimeUtc.Ticks
            $complete = ($known[$dir.Name] -eq $stamp) -or
                [System.IO.File]::Exists([System.IO.Path]::Combine($dir.FullName, '.yuruna-complete'))
            if (-not $complete) { continue }
            $marks[$dir.Name] = $stamp
            $found.Add($dir)
        }
        $script:ArchiveCompleteMark = $marks
        return $found.ToArray()
    } catch { return @() }
}

function Get-ArchivedCycleName {
    # The archived leaf names, for the cycle-number short link.
    return @(Get-ArchivedCycleEntry | ForEach-Object { $_.Name })
}

# Runner liveness for /control/runner-status.
# See https://yuruna.link/42185271-000b
function Test-RunnerAlive {
    param([switch]$QuietErrors)
    $runnerPidFile   = Join-Path $runtimeDir 'runner.pid'
    $runnerStartFile = Join-Path $runtimeDir 'runner.start'
    # See https://yuruna.link/42e5cdfd-0045
    $verboseLines = [System.Collections.Generic.List[string]]::new()
    $state = Get-RunnerInstanceState -RunnerPidFile $runnerPidFile -RunnerStartFile $runnerStartFile -Verbose 4>&1 |
        ForEach-Object {
            if ($_ -is [System.Management.Automation.VerboseRecord]) { $verboseLines.Add([string]$_.Message); return }
            $_
        } |
        Select-Object -Last 1
    foreach ($line in $verboseLines) {
        if ($line -notmatch 'cross-check failed') { continue }
        if ($QuietErrors) { Write-Debug $line } else { Write-ServerErr $line }
    }
    # 'OtherRunner' is a live runner owning the pidfile (identified by
    # StartTime sidecar or cmdline regex); 'None'/'Self'/'Stale' are not.
    $running = ($state -and $state.status -eq 'OtherRunner')
    # Preserve the prior null-when-absent contract: the file PID is reported
    # only when a pidfile actually named one (0 means missing/unparseable).
    $pidVal = if ($state -and $state.pid -gt 0) { [int]$state.pid } else { $null }
    [pscustomobject]@{ Running = $running; RunnerPid = $pidVal }
}
# A host that restarts restarts this service, so the boot time is read once.
$script:RunnerExitBootUtc = $null
if (Get-Command Get-YurunaHostBootTimeUtc -ErrorAction SilentlyContinue) {
    try { $script:RunnerExitBootUtc = Get-YurunaHostBootTimeUtc } catch { Write-ServerErr "host boot time unreadable: $($_.Exception.Message)" }
}
try {
    $listener.Start()
    Write-ServerErr "listener started on http://*:$Port/ (pid $PID)"
    # The liveness lease (Update-HostServiceLease): renewed while idle and
    # stamped with each request, so a probe that times out can tell a listener
    # busy with one long request from a wedged one.
    $script:ServerLease = New-HostServiceLease -Path (Join-Path $StateDir 'server.lease.json')
    $script:ServerLeaseFailureLogged = $false
    $null = Update-HostServiceLease -Lease $script:ServerLease -State idle -Confirm:$false
    Write-ServerErr "server hostPlatform='$serverHostPlatform'"
    # Compile the critical-record I/O helper now, once, so the first repair
    # or start-cycle admission does not pay for it inside a request.
    if (Get-Command -Name 'Initialize-YurunaCriticalRecordIO' -ErrorAction SilentlyContinue) {
        try { $null = Initialize-YurunaCriticalRecordIO } catch { Write-ServerErr "critical-record I/O pre-warm failed: $($_.Exception.Message)" }
    }
    # Prepare private worker directories and their existing action message
    # before processing requests; every route still validates its private path.
    try {
        if (Import-RouteModule -ModuleRelativePath 'framework/automation/Yuruna.Common.psm1' -RequiredCommand 'Get-YurunaPrivateStatePath') {
            foreach ($directory in 'work', 'start-cycle', 'host-diagnostic') {
                $prepared = Get-YurunaPrivateStatePath -Name 'stdin.empty' -Subdirectory $directory -ServedRoot $servedRootSet
                if (-not $prepared.Resolved) { Write-ServerErr "private worker directory $directory preparation failed: $($prepared.Reason)" }
            }
            & (Get-Module Test.HostControlRoute) { $null = Format-YurunaOperatorMessage -Key 'runner.status_worker_directory_prepare_action' }
        }
    } catch { Write-ServerErr "private worker preparation failed: $($_.Exception.Message)" }
    # Bodies being read for control/host-repair, the pending accept, and the
    # last host-diagnostic launch (which throttles a caller that polls faster
    # than a worker starts).
    $pendingBodies = [System.Collections.Generic.List[object]]::new()
    $contextTask = $null
    $script:HostDiagSpawnUtc = $null
    $script:HostDiagSpawnRunID = ''
    # Cross-request memoized per-sequence aggregates served at
    # /control/perf-aggregates. Cleared on POST to that endpoint.
    # $perfAggregatesBytes holds the serialized response so a GET on an
    # already-built cache skips ConvertTo-Json + GetBytes entirely.
    $perfAggregatesCache = $null
    $perfAggregatesBytes = $null
    # See https://yuruna.link/42e5cdfd-0045
    $repoAccessCache = @{}
    $repoAccessCacheTtl = [TimeSpan]::FromMinutes(10)
    while ($listener.IsListening) {
      # Outer try/catch: any throw below MUST NOT kill the server.
      # $listener.EndGetContext(...) MUST stay inside this try, since
      # transient HttpListenerException (client reset, malformed request,
      # http.sys hiccup) would otherwise unwind to the outer try/finally
      # and exit with no log. Wrap the whole iteration; log + continue.
      try {
        # Wait for the next request without ever parking on a request body.
        # The loop wakes at least every 15 s to renew the idle lease, and with
        # a body being read it also wakes when that read completes or reaches
        # its deadline, so a withheld or trickled body never stalls the other
        # routes.
        $null = Update-HostServiceLease -Lease $script:ServerLease -State idle -Confirm:$false
        if ($script:ServerLease.WriteFailed -and -not $script:ServerLeaseFailureLogged) {
            Write-ServerErr "liveness lease not written to $($script:ServerLease.Path); a timed-out probe cannot tell busy from wedged"
            $script:ServerLeaseFailureLogged = $true
        }
        if ($pendingBodies.Count -gt 0) { Step-PendingRequestBody }
        Step-ArchiveMountRelease
        if ($null -eq $contextTask) { $contextTask = $listener.GetContextAsync() }
        $waitTasks = [System.Collections.Generic.List[System.Threading.Tasks.Task]]::new()
        $waitTasks.Add($contextTask)
        foreach ($pendingBody in $pendingBodies) { if ($pendingBody.Task) { $waitTasks.Add($pendingBody.Task) } }
        $waitMs = 15000
        if ($pendingBodies.Count -gt 0) {
            $bodyWaitMs = Get-StatusBodyReadWaitMs -BodyRead $pendingBodies.ToArray()
            if ($bodyWaitMs -ge 0 -and $bodyWaitMs -lt $waitMs) { $waitMs = $bodyWaitMs }
        }
        $null = [System.Threading.Tasks.Task]::WaitAny($waitTasks.ToArray(), [int]$waitMs)
        if (-not $contextTask.IsCompleted) { continue }
        $acceptedTask = $contextTask
        $contextTask = $null
        $ctx = $acceptedTask.GetAwaiter().GetResult()
        try {
            $req  = $ctx.Request
            $res  = $ctx.Response
            # --- REGION: HTTP response headers
            # See https://yuruna.link/42185271-0002
            # Set every response's policy here; omit cross-origin grants.
            $res.Headers.Add('X-Content-Type-Options', 'nosniff')
            $res.Headers.Add('Content-Security-Policy', "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self'; media-src 'self'; object-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
            $path = $req.Url.LocalPath.TrimStart('/')
            if ($path -eq '' -or $path -eq 'status/' -or $path -eq 'status') { $path = 'index.html' }
            $path = $path -replace '^status[/\\]', ''
            $null = Update-HostServiceLease -Lease $script:ServerLease -State busy -Route $path -Confirm:$false

            # --- REGION: Syzygy route allow-list
            if ($syzygyRole) {
                $syzygyPath = $path.TrimEnd('/')
                if ($syzygyPath -notin $syzygyReadRoute -and $syzygyPath -notlike 'yuruna-repo/*') {
                    $syzygyMissing = Set-StatusErrorRepresentation -Request $req -Response $res -StatusCode 404 -Key 'status.error_not_found' `
                        -Locale (Resolve-PageLocale -AcceptLanguage $req.Headers['Accept-Language'])
                    if ($req.HttpMethod -ne 'HEAD') { $res.OutputStream.Write($syzygyMissing.Bytes, 0, $syzygyMissing.Bytes.Length) }
                    $res.OutputStream.Close()
                    continue
                }
                if ($req.HttpMethod -notin @('GET', 'HEAD')) {
                    $res.StatusCode = 405
                    $res.Headers.Set('Allow', 'GET, HEAD')
                    $res.ContentLength64 = 0
                    $res.OutputStream.Close()
                    continue
                }
                if ($syzygyPath -eq 'syzygy.json') {
                    # The identity the pool aggregator and joining hosts read:
                    # the builder's stable host ID, which the caching proxy it
                    # built also reports, and what this checkout is.
                    $syzygyVersion = ''
                    try { $syzygyVersion = [IO.File]::ReadAllText((Join-Path $repoRoot 'VERSION')).Trim() } catch { Write-ServerErr "VERSION read failed: $($_.Exception.Message)" }
                    $syzygyIdentity = [ordered]@{
                        schemaVersion = 1
                        service       = $syzygyServiceName
                        hostID        = Get-ArchiveHostID
                        hostPlatform      = [string]$serverHostPlatform
                        hostname      = [Environment]::MachineName
                        version       = $syzygyVersion
                    }
                    if (Get-Command Get-ImageStorageMode -ErrorAction SilentlyContinue) {
                        $syzygyConfig = Get-YurunaConfigContent -ID test-config -RepoRoot $repoRoot -Path $testConfigFile
                        $imagesMode = Get-ImageStorageMode -Config $syzygyConfig
                        if ($imagesMode) { $syzygyIdentity['imageStorageMode'] = $imagesMode }
                        $nas = Get-SyzygyNasSummary -Config $syzygyConfig
                        if ($nas) { $syzygyIdentity['nas'] = $nas }
                    }
                    $res.ContentType = 'application/json; charset=utf-8'
                    $res.Headers.Add('Cache-Control', 'no-store')
                    $syzygyBody = [Text.Encoding]::UTF8.GetBytes(($syzygyIdentity | ConvertTo-Json -Compress))
                    $res.ContentLength64 = $syzygyBody.Length
                    if ($req.HttpMethod -ne 'HEAD') { $res.OutputStream.Write($syzygyBody, 0, $syzygyBody.Length) }
                    $res.OutputStream.Close()
                    continue
                }
            }

            if ($path -eq 'metrics') {
                if ($req.HttpMethod -notin @('GET', 'HEAD')) {
                    $res.StatusCode = 405
                    $res.Headers.Set('Allow', 'GET, HEAD')
                    $res.ContentLength64 = 0
                    $res.OutputStream.Close()
                    continue
                }
                $memorySuccess = $false
                $memoryBody = "# TYPE yuruna_host_memory_collection_success gauge`nyuruna_host_memory_collection_success 0`n"
                try {
                    $memoryReply = Get-YurunaHostMemoryMetricPayload
                    $memorySuccess = $memoryReply.Success
                    $memoryBody = $memoryReply.Body
                } catch { Write-ServerErr "memory metrics: $($_.Exception.Message)" }
                $memoryBytes = [Text.Encoding]::UTF8.GetBytes($memoryBody)
                $res.StatusCode = if ($memorySuccess) { 200 } else { 503 }
                $res.ContentType = 'text/plain; version=0.0.4; charset=utf-8'
                $res.Headers.Set('Cache-Control', 'no-store')
                $res.ContentLength64 = $memoryBytes.Length
                if ($req.HttpMethod -ne 'HEAD') { $res.OutputStream.Write($memoryBytes, 0, $memoryBytes.Length) }
                $res.OutputStream.Close()
                continue
            }

            # --- REGION: Control request authorization
            # See https://yuruna.link/42185271-0002
            # The guard of each state-changing route is one row of the table in
            # Test.HostControlRoute (Get-StatusControlRouteGuard).
            $routeGuard = Get-StatusControlRouteGuard -Path $path -Method $req.HttpMethod
            if ($routeGuard) {
                if ($req.HttpMethod -eq 'OPTIONS') {
                    # Preflight for a cross-origin custom-header request: answer
                    # every guarded route the same way -- with no Access-Control-
                    # Allow-* header -- so the browser denies the actual request.
                    # Same-origin callers never preflight.
                    $res.StatusCode = 204
                    $res.OutputStream.Close()
                    continue
                }
                $needsHeader = $routeGuard.RequiresHeader
                if ($needsHeader -and $req.Headers['X-Yuruna'] -ne '1') {
                    $res.ContentType = 'application/json; charset=utf-8'
                    $res.Headers.Add('Cache-Control', 'no-store')
                    Send-JsonError -Response $res -StatusCode 403 -Request $req -Key 'status.api_forbidden_missing_x_yuruna_request_header_cross_site_r_c47c4ea5'
                    continue
                }
                # See https://yuruna.link/42185271-0003
                # A missing internal key leaves control loopback-only.
                if ($needsHeader) {
                    $ctlLoopback = $false
                    # See https://yuruna.link/42e5cdfd-0045
                    try { $ctlLoopback = [System.Net.IPAddress]::IsLoopback($req.RemoteEndPoint.Address) } catch { $ctlLoopback = $false }
                    if (-not $ctlLoopback) {
                        $ctlToken = ''
                        try {
                            if (Get-Command Import-Extension -ErrorAction SilentlyContinue) {
                                try { $null = Import-Extension -Area 'authentication' -RequireSingle } catch { $null = $_ }
                            }
                            # See https://yuruna.link/42e5cdfd-0045
                            foreach ($ctlName in @('internal-auth-key', 'lab-auth-token', 'pool-auth-token')) {
                                if ($ctlToken) { break }
                                $ctlTm = if (Get-Command Get-EffectiveUser -ErrorAction SilentlyContinue) { Get-EffectiveUser -LogicalUser $ctlName } else { $null }
                                if ($ctlTm -and $ctlTm.vaultKey -and (Get-Command Test-VaultEntry -ErrorAction SilentlyContinue) -and (Test-VaultEntry -VaultKey $ctlTm.vaultKey)) {
                                    # Trimmed as Get-InternalAuthenticationKey trims it for the published
                                    # tag and for the proofs minted here and by the aggregator, so a
                                    # stored copy with surrounding whitespace verifies those proofs.
                                    $ctlToken = ([string](Get-Password -Username $ctlName)).Trim()
                                }
                            }
                        } catch { $ctlToken = '' }
                        # See https://yuruna.link/42e5cdfd-0045
                        $ctlWire   = [string]$req.Headers['X-Yuruna-Control']
                        $ctlReason = ''
                        $ctlScope = $routeGuard.ProofScope
                        if (-not (Get-Command Test-YurunaControlProof -ErrorAction SilentlyContinue)) {
                            $ctlReason = 'verifier-unavailable'
                        } elseif ([string]::IsNullOrWhiteSpace($ctlToken)) {
                            $ctlReason = 'host-token-missing'
                        } elseif ([string]::IsNullOrWhiteSpace($ctlWire)) {
                            $ctlReason = 'proof-missing'
                        } elseif (-not (Test-YurunaControlProof -Token $ctlToken -Wire $ctlWire -Audience (Get-ArchiveHostID) -AllowedScope $ctlScope)) {
                            # Expired vs forged is decidable from the wire's own expiry
                            # segment without trusting it: a well-formed but past expiry is
                            # the routine case (the operator sat on the page too long).
                            $ctlReason = 'proof-invalid'
                            $ctlDot = $ctlWire.IndexOf('.')
                            if ($ctlDot -gt 0) {
                                [long]$ctlExp = 0
                                if ([long]::TryParse($ctlWire.Substring(0, $ctlDot), [ref]$ctlExp) -and
                                    $ctlExp -lt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) {
                                    $ctlReason = 'proof-expired'
                                }
                            }
                        }
                        if ($ctlReason) {
                            $res.ContentType = 'application/json; charset=utf-8'
                            $res.Headers.Add('Cache-Control', 'no-store')
                            Send-JsonError -Response $res -StatusCode 403 -Request $req -Key 'status.api_follow_guidance_at_https_yuruna_link_42185271_0007_ed03dcd1' -Reason $ctlReason
                            continue
                        }
                    }
                }
            }

            if ($path -ieq 'control/config' -or $path.StartsWith('control/config/', [StringComparison]::OrdinalIgnoreCase)) {
                Invoke-StatusConfigRoute -RequestContext $ctx -RoutePath $path
                continue
            }

            # --- REGION: /control/test-config: read/write test.config.yml from UI
            # See https://yuruna.link/42e5cdfd-0045
            # Every refusal of this route is logged as well as answered: a proxy
            # builder enrolling the pool keeps only the HTTP status of a refused
            # read or save, and its warning sends the operator to this log.
            if ($path -eq 'control/test-config') {
                $res.ContentType = 'application/json; charset=utf-8'
                $res.Headers.Add('Cache-Control', 'no-store')
                if ($req.HttpMethod -eq 'GET' -or $req.HttpMethod -eq 'HEAD') {
                    if (-not (Test-Path -LiteralPath $testConfigFile)) {
                        Write-ServerErr "test-config read refused: $testConfigFile does not exist"
                        Send-JsonError -Response $res -StatusCode 404 -Request $req -Key 'status.api_test_config_yml_not_found_3b38d785'
                        continue
                    }
                    # A guest seeded with this host's guest-channel key asks with
                    # a nonce and takes the clone URLs only from an answer that
                    # proves the key over them. A request without a nonce gets
                    # the redacted document. guestChannel is a field of this
                    # answer, never a configuration section.
                    $configNonce = [string]$req.QueryString['nonce']
                    try {
                        $snapshot = Get-YurunaConfigDocument -ID test-config -RepoRoot $repoRoot -Path $testConfigFile
                        if (-not $snapshot.Exists) {
                            Write-ServerErr "test-config read refused: $testConfigFile does not exist"
                            Send-JsonError -Response $res -StatusCode 404 -Request $req -Key 'status.api_test_config_yml_not_found_3b38d785'
                            continue
                        }
                        $view = $snapshot.Content
                        if ($view['networkStorage'] -is [System.Collections.IDictionary]) {
                            if ($view.networkStorage['imageStorageNetworkPath']) {
                                $imagesMode = Get-ImageStorageMode -Config $view
                                if ($imagesMode) {
                                    Set-ConfigMappingLeaf -Mapping $view -Segments @('downloadAgentService', 'imageStorageMode') -Value $imagesMode
                                }
                            }
                            foreach ($key in 'imageStorageNetworkPath', 'imageStorageSmbAccount', 'imageStorageMountPoint', 'downloadHeadStartSeconds') {
                                $view.networkStorage.Remove($key)
                            }
                        }
                        foreach ($descriptor in Get-YurunaConfigSecretDescriptor -ID test-config -RepoRoot $repoRoot | Where-Object Key -NE 'secrets') {
                            $protectedPaths = @($descriptor.Key) + @(Get-ConfigRetiredKeyPath -Key $descriptor.Key)
                            foreach ($key in $protectedPaths) {
                                foreach ($leaf in @(Get-ConfigMappingLeaf -Mapping $view -Segments ($key -split '\.'))) {
                                    $leaf.Parent.Remove($leaf.Name)
                                }
                            }
                        }
                        foreach ($leaf in @(Get-ConfigMappingLeaf -Mapping $view -Segments @('secrets'))) {
                            $leaf.Parent[$leaf.Name] = [ordered]@{}
                        }
                        $res.Headers.Add('ETag', '"' + $snapshot.Revision + '"')
                        if ($configNonce) {
                            $channel = Get-TestConfigChannelProof -Document $view -Nonce $configNonce
                            if ($null -ne $channel) { $view['guestChannel'] = $channel }
                        }
                        $json = $view | ConvertTo-Json -Depth 20
                        $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
                    } catch {
                        Write-ServerErr 'test-config read failed: unable to read the configuration'
                        $res.StatusCode = 500
                        $bytes = (Get-StatusMessageBytes -Request $req -Response $res -Key 'status.api_yaml_parse_failed_detail_363d5cf4' -Arguments @{ detail = 'unable to read the configuration' } -Json)
                    }
                    $res.ContentLength64 = $bytes.Length
                    if ($req.HttpMethod -ne 'HEAD') {
                        $res.OutputStream.Write($bytes, 0, $bytes.Length)
                    }
                    $res.OutputStream.Close()
                    continue
                }
                if ($req.HttpMethod -eq 'POST' -or $req.HttpMethod -eq 'PUT') {
                    # ContentLength64 == -1 means chunked/unknown; allow those through.
                    if ($req.ContentLength64 -gt 1MB) {
                        Write-ServerErr "test-config write refused: a body of $($req.ContentLength64) bytes exceeds 1 MB"
                        Send-JsonError -Response $res -StatusCode 413 -Request $req -Key 'status.api_payload_too_large_1_mb_350b49df'
                        continue
                    }
                    # The body arrives through the pending reads, bounded in size and
                    # time, so a client that sends it slowly cannot hold the listener.
                    Add-PendingRequestBody -RequestContext $ctx -Completion ([pscustomobject]@{
                        Kind = 'test-config'; MaximumBytes = 1MB; SizeMessage = 'status.api_payload_too_large_1_mb_350b49df'; Anonymous = $true })
                    continue
                }
                $res.Headers.Add('Allow', 'GET, POST, PUT')
                Send-JsonError -Response $res -StatusCode 405 -Request $req -Key 'status.api_method_not_allowed_be4fb6a2'
                continue
            }

            # --- REGION: /control/runtime-env: surface specific env vars to the UI
            # See https://yuruna.link/42e5cdfd-0045
            if ($path -eq 'control/runtime-env') {
                if ($req.HttpMethod -ne 'GET' -and $req.HttpMethod -ne 'HEAD') {
                    $res.Headers.Add('Allow', 'GET')
                    Send-JsonError -Response $res -StatusCode 405 -Request $req -Key 'status.api_method_not_allowed_be4fb6a2'
                    continue
                }
                $res.ContentType = 'application/json; charset=utf-8'
                $res.Headers.Add('Cache-Control', 'no-store')
                $envValue = if ($env:YURUNA_CACHING_PROXY_SERVICE_IP) { $env:YURUNA_CACHING_PROXY_SERVICE_IP } else { '' }
                # See https://yuruna.link/42e5cdfd-0045
                $serverUser = try { [Environment]::UserName } catch { '' }
                $payload = @{
                    YURUNA_CACHING_PROXY_SERVICE_IP = $envValue
                    serverUserAccount = $serverUser
                } | ConvertTo-Json -Compress
                $body = [System.Text.Encoding]::UTF8.GetBytes($payload)
                $res.ContentLength64 = $body.Length
                if ($req.HttpMethod -ne 'HEAD') {
                    $res.OutputStream.Write($body, 0, $body.Length)
                }
                $res.OutputStream.Close()
                continue
            }

            # --- REGION: /control/host-facts: machine facts for pool UIs
            # See https://yuruna.link/42e5cdfd-0045
            if ($path -eq 'control/host-facts') {
                if ($req.HttpMethod -ne 'GET' -and $req.HttpMethod -ne 'HEAD') {
                    $res.Headers.Add('Allow', 'GET')
                    Send-JsonError -Response $res -StatusCode 405 -Request $req -Key 'status.api_method_not_allowed_be4fb6a2'
                    continue
                }
                $res.ContentType = 'application/json; charset=utf-8'
                $res.Headers.Add('Cache-Control', 'no-store')
                $hfMemory = [long]0
                $hfCores  = [long]0
                try {
                    if ($IsWindows) {
                        $hfMemory = [long](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).TotalPhysicalMemory
                        $hfCores  = [long]((Get-CimInstance Win32_Processor -ErrorAction Stop | Measure-Object -Property NumberOfCores -Sum).Sum)
                    } elseif ($IsMacOS) {
                        $hfMemory = [long](& sysctl -n hw.memsize 2>$null)
                        $hfCores  = [long](& sysctl -n hw.physicalcpu 2>$null)
                    } else {
                        $hfMemLine = Get-Content -LiteralPath '/proc/meminfo' -TotalCount 1 -ErrorAction Stop
                        if ($hfMemLine -match 'MemTotal:\s*(\d+)\s*kB') { $hfMemory = [long]$Matches[1] * 1024 }
                        # See https://yuruna.link/42e5cdfd-0045
                        $hfPairs = & lscpu -b '-p=Core,Socket' 2>$null | Where-Object { $_ -and $_ -notmatch '^#' } | Sort-Object -Unique
                        $hfCores = [long]($hfPairs | Measure-Object).Count
                    }
                } catch { $null = $_ }
                if ($hfCores -le 0) { $hfCores = [long][Environment]::ProcessorCount }
                $hfStorTotal = [long]0
                $hfStorFree  = [long]0
                try {
                    $hfStorage   = Get-HostStorageFact
                    $hfStorTotal = [long]$hfStorage.TotalBytes
                    $hfStorFree  = [long]$hfStorage.FreeBytes
                } catch { $null = $_ }
                # See https://yuruna.link/42e5cdfd-0045
                $hfAccess = @{ framework = ''; project = '' }
                $hfState  = @{ framework = ''; project = '' }
                $hfLink   = @{ framework = ''; project = '' }
                $hfProbeQueue = @()
                if (Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.HostGit.psm1' -RequiredCommand 'Get-HostRepositoryAccess') {
                    $hfUrl = @{ framework = ''; project = '' }
                    if (Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.Config.psm1' -RequiredCommand 'Get-TestConfigValue') {
                        try {
                            $hfCfg = Get-YurunaConfigContent -ID test-config -RepoRoot $repoRoot -Path $testConfigFile
                            $hfUrl.framework = "$(Get-TestConfigValue -Config $hfCfg -Path 'repositories.frameworkUrl')".Trim()
                            $hfUrl.project   = "$(Get-TestConfigValue -Config $hfCfg -Path 'repositories.projectUrl')".Trim()
                        } catch { $null = $_ }
                    }
                    foreach ($hfRepo in @(
                        @{ Key = 'framework'; Dir = $repoRoot },
                        @{ Key = 'project';   Dir = (Join-Path $repoRoot 'data/work/project') })) {
                        $hfRead = Get-HostRepositoryAccess -RepoDir $hfRepo.Dir -ConfiguredUrl $hfUrl[$hfRepo.Key]
                        if ($hfRead.Source -ne 'unprobed') {
                            $hfAccess[$hfRepo.Key] = $hfRead.Access
                            $hfState[$hfRepo.Key]  = $hfRead.AccessState
                            $hfLink[$hfRepo.Key]   = $hfRead.Url
                            $repoAccessCache.Remove($hfRepo.Key)
                            continue
                        }
                        $hfHit = $repoAccessCache[$hfRepo.Key]
                        if ($hfHit -and ((Get-Date) - $hfHit.At) -lt $repoAccessCacheTtl -and $hfHit.Url -eq $hfUrl[$hfRepo.Key]) {
                            $hfAccess[$hfRepo.Key] = $hfHit.Access
                            $hfState[$hfRepo.Key]  = $hfHit.State
                            $hfLink[$hfRepo.Key]   = $hfHit.Link
                        } else {
                            $hfProbeQueue += @{ Key = $hfRepo.Key; Dir = $hfRepo.Dir; Url = $hfUrl[$hfRepo.Key] }
                        }
                    }
                }
                # The commit the outer runner loaded and when it started, as
                # the runner reported them in status.json; empty until a runner
                # started with that report.
                $hfRunner = $null
                if (Get-Command Get-StatusRunnerResident -ErrorAction SilentlyContinue) {
                    $hfRunner = Get-StatusRunnerResident -Document (Read-StatusDocFromDisk -StatusPath $statusJsonFile)
                }
                $payload = @{
                    ok                = $true
                    memoryBytes       = $hfMemory
                    cores             = $hfCores
                    storageTotalBytes = $hfStorTotal
                    storageFreeBytes  = $hfStorFree
                    frameworkAccess   = $hfAccess.framework
                    projectAccess     = $hfAccess.project
                    frameworkAccessState = $hfState.framework
                    projectAccessState   = $hfState.project
                    frameworkUrl      = $hfLink.framework
                    projectUrl        = $hfLink.project
                    runnerCommitSha   = if ($hfRunner) { [string]$hfRunner.commitSha } else { '' }
                    runnerStartedAtUtc = if ($hfRunner) { [string]$hfRunner.startedAtUtc } else { '' }
                } | ConvertTo-Json -Compress
                $body = [System.Text.Encoding]::UTF8.GetBytes($payload)
                $res.ContentLength64 = $body.Length
                if ($req.HttpMethod -ne 'HEAD') {
                    $res.OutputStream.Write($body, 0, $body.Length)
                }
                $res.OutputStream.Close()
                # Deliberately after the response: this is the network probe,
                # and the caller's budget covers the whole lab (see
                # $repoAccessCache). A host with no clone of a configured
                # repository is the only case that reaches here.
                foreach ($hfQ in $hfProbeQueue) {
                    try {
                        $hfProbe = Get-HostRepositoryAccess -RepoDir $hfQ.Dir -ConfiguredUrl $hfQ.Url -Probe -TimeoutSeconds 20
                        # Url is the configured value this entry answers FOR (the
                        # key the next request re-checks it against); Link is the
                        # linkable form of it that the answer carries.
                        $repoAccessCache[$hfQ.Key] = @{ Access = $hfProbe.Access; State = $hfProbe.AccessState; Link = $hfProbe.Url; Url = $hfQ.Url; At = (Get-Date) }
                    } catch {
                        Write-ServerErr "host-facts $($hfQ.Key) access probe failed: $($_.Exception.Message)"
                    }
                }
                continue
            }

            # --- REGION: /control/perf-aggregates: per-sequence cycle durations for performance.html
            # GET  -> cached aggregates (computes on first call).
            # POST -> clear the cache then return fresh aggregates.
            if ($path -eq 'control/perf-aggregates') {
                if ($req.HttpMethod -ne 'GET' -and $req.HttpMethod -ne 'POST' -and $req.HttpMethod -ne 'HEAD') {
                    $res.Headers.Add('Allow', 'GET, POST')
                    Send-JsonError -Response $res -StatusCode 405 -Request $req -Key 'status.api_method_not_allowed_be4fb6a2'
                    continue
                }
                if ($req.HttpMethod -eq 'POST') {
                    $perfAggregatesCache = $null
                    $perfAggregatesBytes = $null
                }
                if ($null -eq $perfAggregatesCache) {
                    # Same cap that bounds status.json's history[] (the
                    # "Recent cycles" list on the dashboard). Read from
                    # test.config.yml so the constant lives in exactly
                    # one place; Invoke-InnerRunner uses the same
                    # path for its Complete-Run -MaxHistoryRuns.
                    $recentLimit = 30
                    try {
                        $doc = Get-YurunaConfigContent -ID test-config -RepoRoot $repoRoot -Path $testConfigFile
                        if ($doc -and ($doc.cycle -is [System.Collections.IDictionary]) -and $doc.cycle.Contains('recentDisplayCount')) {
                            $v = [int]$doc.cycle.recentDisplayCount
                            if ($v -gt 0) { $recentLimit = $v }
                        }
                    } catch {
                        Write-ServerErr "perf-aggregates: could not read recentDisplayCount: $($_.Exception.Message)"
                    }
                    $cyclesDir = Join-Path $repoRoot 'data/perf/cycles'
                    $perfRows = [Collections.Generic.List[object]]::new()
                    if (Test-Path -LiteralPath $cyclesDir) {
                        $jsonlFiles = @(Get-ChildItem -LiteralPath $cyclesDir -Filter '*.jsonl' -File -ErrorAction SilentlyContinue |
                                          Sort-Object Name -Descending |
                                          Select-Object -First $recentLimit)
                        foreach ($f in $jsonlFiles) {
                            try {
                                $reader = [System.IO.StreamReader]::new($f.FullName)
                                try {
                                    while (-not $reader.EndOfStream) {
                                        $line = $reader.ReadLine()
                                        if ([string]::IsNullOrWhiteSpace($line)) { continue }
                                        try { $row = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
                                        if ($row.sequenceName -and $row.cycleStartTimeUtc) { $perfRows.Add($row) }
                                    }
                                } finally { $reader.Close() }
                            } catch {
                                Write-ServerErr "perf-aggregates: failed to read $($f.FullName): $($_.Exception.Message)"
                            }
                        }
                    }
                    $sequences = ConvertTo-PerfSequenceAggregate -Row @($perfRows)
                    # Execution IDs join console and SSH checkpoints. Older
                    # sidecars use host reception time within the step window.
                    # Newest-first prefers the latest capture; Consumed prevents
                    # two step rows from claiming the same execution evidence.
                    $ckptDir2 = Join-Path $repoRoot 'data/perf/checkpoints'
                    $ckptSidecars = New-Object System.Collections.ArrayList
                    if (Test-Path -LiteralPath $ckptDir2) {
                        $scFiles = @(Get-ChildItem -LiteralPath $ckptDir2 -Filter '*.json' -File -ErrorAction SilentlyContinue |
                                       Sort-Object Name -Descending | Select-Object -First 1000)
                        foreach ($sc in $scFiles) {
                            try {
                                $scDoc = Get-Content -LiteralPath $sc.FullName -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
                            } catch { continue }
                            if (-not $scDoc.receivedAtUtc) { continue }
                            $rcvd = [DateTime]::MinValue
                            try {
                                # Same [DateTime]-not-text rule as the step window above: the
                                # sidecar field arrives already materialized, and re-parsing its
                                # culture-formatted text drops the fractional second the window
                                # comparison below needs.
                                $rcvd = [DateTime]::SpecifyKind(([DateTime]$scDoc.receivedAtUtc).ToUniversalTime(), [DateTimeKind]::Utc)
                            } catch { continue }
                            $null = $ckptSidecars.Add([pscustomobject]@{
                                ReceivedAt  = $rcvd
                                Checkpoints = $scDoc.checkpoints
                                StepInvocationId = [string]$scDoc.stepInvocationId
                                SequenceInvocationId = [string]$scDoc.sequenceInvocationId
                                Consumed    = $false
                            })
                        }
                    }
                    $sidecarArray = $ckptSidecars.ToArray()
                    $out = [ordered]@{}
                    foreach ($seq in ($sequences.Keys | Sort-Object)) {
                        $cyclesArr = @($sequences[$seq])
                        # See https://yuruna.link/42e5cdfd-0045
                        foreach ($cyc2 in $cyclesArr) {
                            $sortedSteps = @($cyc2.steps | Sort-Object -Stable @{Expression={ if ($null -ne $_.startedMs) { [long]$_.startedMs } else { [long]0 } }})
                            foreach ($st2 in $sortedSteps) {
                                if ("$($st2.kind)" -notin @('fetchAndExecute', 'sshFetchAndExecute')) { continue }
                                $candidate = Find-PerfCheckpoint -Step $st2 -Sidecar $sidecarArray
                                if ($candidate) {
                                    $candidate.Consumed = $true
                                    $st2.checkpoints = @($candidate.Checkpoints)
                                }
                            }
                            $cyc2.steps = $sortedSteps
                        }
                        $out[$seq] = $cyclesArr
                    }
                    $perfAggregatesCache = [ordered]@{
                        generatedAtUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                        recentLimit    = $recentLimit
                        sequences      = $out
                    }
                    # See https://yuruna.link/42e5cdfd-0045
                    $json = $perfAggregatesCache | ConvertTo-Json -Depth 8 -Compress
                    $perfAggregatesBytes = [System.Text.Encoding]::UTF8.GetBytes($json)
                }
                $res.ContentType = 'application/json; charset=utf-8'
                $res.Headers.Add('Cache-Control', 'no-store')
                $res.ContentLength64 = $perfAggregatesBytes.Length
                if ($req.HttpMethod -ne 'HEAD') {
                    $res.OutputStream.Write($perfAggregatesBytes, 0, $perfAggregatesBytes.Length)
                }
                $res.OutputStream.Close()
                continue
            }

            # --- REGION: /control/perf-checkpoints: guest-pushed fetch-and-execute phase timings
            # See https://yuruna.link/42e5cdfd-0045
            if ($path -eq 'control/perf-checkpoints') {
                $res.ContentType = 'application/json; charset=utf-8'
                $res.Headers.Add('Cache-Control', 'no-store')
                if ($req.HttpMethod -ne 'POST' -and $req.HttpMethod -ne 'PUT') {
                    $res.Headers.Add('Allow', 'POST, PUT')
                    Send-JsonError -Response $res -StatusCode 405 -Request $req -Key 'status.api_method_not_allowed_post_the_checkpoint_body_85c8aecf'
                    continue
                }
                if ($req.ContentLength64 -gt 256KB) {
                    Send-JsonError -Response $res -StatusCode 413 -Request $req -Key 'status.api_payload_too_large_256_kb_ad49d5cd'
                    continue
                }
                # The body arrives through the pending reads, bounded in size and
                # time, so a guest that sends it slowly cannot hold the listener.
                Add-PendingRequestBody -RequestContext $ctx -Completion ([pscustomobject]@{
                    Kind = 'perf-checkpoints'; MaximumBytes = 256KB; SizeMessage = 'status.api_payload_too_large_256_kb_ad49d5cd'; Anonymous = $true })
                continue
            }

            # --- REGION: /control/test-caching-proxy-service (POST ?ip=<ip>): probe a caching proxy from the host
            # See https://yuruna.link/42e5cdfd-0045
            if ($path -eq 'control/test-caching-proxy-service') {
                # POST-only: this drives a live host-side outbound probe to an
                # operator-supplied target, so it must not be reachable via a
                # simple GET (e.g. a foreign page's <img src>). The ?ip= query
                # is still honored on the POST.
                if ($req.HttpMethod -ne 'POST' -and $req.HttpMethod -ne 'PUT') {
                    $res.Headers.Add('Allow', 'POST, PUT')
                    Send-JsonError -Response $res -StatusCode 405 -Request $req -Key 'status.api_method_not_allowed_be4fb6a2'
                    continue
                }
                $res.ContentType = 'application/json; charset=utf-8'
                $res.Headers.Add('Cache-Control', 'no-store')
                $ipQ = $req.QueryString['ip']
                if ($null -eq $ipQ) { $ipQ = '' }
                $ipQ = "$ipQ".Trim()
                $ipValid = $false
                if ($ipQ) {
                    try { $ipValid = [bool](Test-IPAddress $ipQ) } catch { $ipValid = $false }
                }
                # SSRF containment: the probe makes host-side TCP connects and
                # an HTTP fetch against the requested target, so only targets
                # that can plausibly be this lab's cache VM are accepted --
                # loopback/RFC1918/link-local space or the operator-configured
                # external cache IP. Public addresses are refused.
                if ($ipValid) {
                    $ipAllowed = $false
                    $parsedIP = $null
                    if ([System.Net.IPAddress]::TryParse($ipQ, [ref]$parsedIP)) {
                        if ([System.Net.IPAddress]::IsLoopback($parsedIP)) { $ipAllowed = $true }
                        elseif ($parsedIP.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
                            $b = $parsedIP.GetAddressBytes()
                            $ipAllowed = (($b[0] -eq 10) -or
                                          ($b[0] -eq 172 -and $b[1] -ge 16 -and $b[1] -le 31) -or
                                          ($b[0] -eq 192 -and $b[1] -eq 168) -or
                                          ($b[0] -eq 169 -and $b[1] -eq 254))
                        }
                        elseif ($parsedIP.IsIPv6LinkLocal -or $parsedIP.IsIPv6UniqueLocal) { $ipAllowed = $true }
                    }
                    if (-not $ipAllowed -and $env:YURUNA_CACHING_PROXY_SERVICE_IP -and ($ipQ -eq "$env:YURUNA_CACHING_PROXY_SERVICE_IP".Trim())) { $ipAllowed = $true }
                    if (-not $ipAllowed) {
                        Send-JsonError -Response $res -StatusCode 403 -Request $req -Key 'status.api_forbidden_probe_target_must_be_a_private_loopback_rfc1_2c763dac'
                        continue
                    }
                }
                if (-not $ipValid) {
                    $payload = [pscustomobject]@{
                        ok                 = $true
                        ip                 = $ipQ
                        valid              = $false
                        success            = $false
                        httpProxyReachable = $false
                        passCount          = 0
                        warnCount          = 0
                        failCount          = 0
                        lines              = @()
                    } | ConvertTo-Json -Compress -Depth 4
                } else {
                    try {
                        $probe = Invoke-CachingProxyServiceProbe -CacheIP $ipQ -CacheSource 'host-service /control/test-caching-proxy-service'
                        $payload = [pscustomobject]@{
                            ok                 = $true
                            ip                 = $ipQ
                            valid              = $true
                            success            = [bool]$probe.Success
                            httpProxyReachable = [bool]$probe.HttpProxyReachable
                            passCount          = [int]$probe.PassCount
                            warnCount          = [int]$probe.WarnCount
                            failCount          = [int]$probe.FailCount
                            lines              = @($probe.Lines)
                        } | ConvertTo-Json -Compress -Depth 4
                    } catch {
                        $errMsg = (ConvertTo-JsonEscapedString $_.Exception.Message)
                        $payload = '{"ok":false,"ip":"' + ($ipQ -replace '\\','\\' -replace '"','\"') + '","valid":true,"error":"' + $errMsg + '"}'
                        Write-ServerErr "test-caching-proxy-service probe failed for ${ipQ}: $errMsg"
                    }
                }
                $body = [System.Text.Encoding]::UTF8.GetBytes($payload)
                $res.ContentLength64 = $body.Length
                $res.OutputStream.Write($body, 0, $body.Length)
                $res.OutputStream.Close()
                continue
            }

            # --- REGION: /control/guest-folders: list guest.* dirs under current host
            # See https://yuruna.link/42e5cdfd-0045
            if ($path -eq 'control/guest-folders') {
                $res.ContentType = 'application/json; charset=utf-8'
                $res.Headers.Add('Cache-Control', 'no-store')
                $guests = @()
                if ($serverHostPlatform) {
                    $hostFolderName = $serverHostPlatform -replace '^host\.', ''
                    $hostPath = Join-Path $repoRoot ('framework/host/' + $hostFolderName)
                    if (Test-Path -LiteralPath $hostPath) {
                        $guests = @(Get-ChildItem -LiteralPath $hostPath -Directory -Filter 'guest.*' -ErrorAction SilentlyContinue |
                            Select-Object -ExpandProperty Name | Sort-Object)
                    }
                }
                # See https://yuruna.link/42e5cdfd-0045
                $items = @($guests | ForEach-Object { '"' + ($_ -replace '\\','\\\\' -replace '"','\"') + '"' })
                $payload = '[' + ($items -join ',') + ']'
                $body = [System.Text.Encoding]::UTF8.GetBytes($payload)
                $res.ContentLength64 = $body.Length
                $res.OutputStream.Write($body, 0, $body.Length)
                $res.OutputStream.Close()
                continue
            }

            # --- REGION: /control/runner-status: is Start-TestRunner actually alive?
            # Verifies <runtime>/runner.pid really is the outer runner
            # (runner.start StartTime sidecar preferred; cmdline-regex
            # fallback) and returns { running: bool, pid: int|null }.
            # See docs/control-routes.md (GET /control/runner-status).
            if ($path -eq 'control/runner-status') {
                $rs      = Test-RunnerAlive
                $running = $rs.Running
                $pidVal  = $rs.RunnerPid
                $res.ContentType = 'application/json; charset=utf-8'
                $res.Headers.Add('Cache-Control', 'no-store')
                # --- REGION: Liveness
                # See https://yuruna.link/42e5cdfd-0045
                $hbAge = $null; $phaseVal = $null; $liveness = 'unknown'; $lapsed = $null
                # This handler body runs in a long-lived loop runspace, so every
                # value the payload reports has to be cleared per request: a probe
                # that throws before the bound is resolved would otherwise print
                # the PREVIOUS poll's number next to a fresh verdict.
                $bound = $null; $runState = $null; $recoveryDisabled = ''
                try {
                    $hbPath = Join-Path $runtimeDir 'runner.stepHeartbeat'
                    if (Test-Path -LiteralPath $hbPath) {
                        # UTC: local time moves an hour at a daylight-saving change.
                        $hbAge = [int]([datetime]::UtcNow - (Get-Item -LiteralPath $hbPath).LastWriteTimeUtc).TotalSeconds
                    }
                    $phasePath = Join-Path $runtimeDir 'runner.phase'
                    if (Test-Path -LiteralPath $phasePath) {
                        $phaseVal = "$(Get-Content -LiteralPath $phasePath -Raw)".Trim()
                    }
                    $lapsePath = Join-Path $runtimeDir 'runner.watchdog.lapsed'
                    if (Test-Path -LiteralPath $lapsePath) {
                        $lapsed = "$(Get-Content -LiteralPath $lapsePath -Raw)".Trim()
                    }
                    # Written by the recovery ledger while it cannot be read or
                    # written; no automatic repair runs until it is cleared.
                    $healthPath = Join-Path $runtimeDir 'recovery.health.json'
                    if (Test-Path -LiteralPath $healthPath) {
                        try { $recoveryDisabled = "$((Get-Content -LiteralPath $healthPath -Raw | ConvertFrom-Json).state)".Trim() } catch { $recoveryDisabled = 'unknown' }
                    }
                    # See https://yuruna.link/42e5cdfd-0045
                    $statePath = Join-Path $runtimeDir 'runner.state.json'
                    if (Test-Path -LiteralPath $statePath) {
                        try {
                            $stateRaw = Get-Content -LiteralPath $statePath -Raw
                            if ($stateRaw -and $stateRaw.Trim()) {
                                $runState = "$(($stateRaw | ConvertFrom-Json).current)".Trim()
                            }
                        } catch { Write-Debug "runner-status: runner.state.json read failed: $($_.Exception.Message)" }
                    }
                    # See https://yuruna.link/42e5cdfd-0045
                    $stepBound = 2700; $preBound = 600
                    try {
                        $cfgLive = Get-YurunaConfigContent -ID test-config -RepoRoot $repoRoot -Path $testConfigFile
                        $sv = Get-TestConfigValue -Config $cfgLive -Path 'cycle.stepTimeoutSeconds'
                        $pv = Get-TestConfigValue -Config $cfgLive -Path 'cycle.preambleTimeoutSeconds'
                        $tmp = 0
                        if ($null -ne $sv -and [int]::TryParse("$sv".Trim(), [ref]$tmp) -and $tmp -gt 0) { $stepBound = $tmp }
                        $tmp = 0
                        if ($null -ne $pv -and [int]::TryParse("$pv".Trim(), [ref]$tmp) -and $tmp -ge 0) { $preBound = $tmp }
                    } catch { Write-Debug "runner-status: config read failed: $($_.Exception.Message)" }
                    $bound = if ($phaseVal -and $preBound -gt 0 -and $preBound -lt $stepBound) { $preBound } else { $stepBound }
                    # See https://yuruna.link/42e5cdfd-0045
                    $liveness = if (-not $running)          { 'idle' }
                                elseif ($runState -eq 'paused') { 'paused' }
                                elseif ($null -eq $hbAge)   { 'unknown' }
                                elseif ($hbAge -gt $bound)  { 'stalled' }
                                elseif ($hbAge -gt ($bound / 2)) { 'slow' }
                                else                          { 'ok' }
                } catch {
                    Write-ServerErr "runner-status liveness probe failed: $($_.Exception.Message)"
                }
                # Why a runner is gone: how it was started, the signal that
                # ended it when one was caught, and whether the host booted since.
                $lastExit = $null
                if (-not $running -and (Get-Command Get-YurunaRunnerExitReport -ErrorAction SilentlyContinue)) {
                    try {
                        $lastExit = Get-YurunaRunnerExitReport -RuntimeDir $runtimeDir -HostBootUtc $script:RunnerExitBootUtc
                        if ($lastExit -and $null -ne $pidVal -and [int]$lastExit.pid -ne [int]$pidVal) { $lastExit = $null }
                    } catch { Write-ServerErr "runner-status exit report failed: $($_.Exception.Message)" }
                }
                $cyclePauseReached = $running -and (Get-Command Test-YurunaCyclePauseReached -ErrorAction SilentlyContinue) -and
                    (Test-YurunaCyclePauseReached -RuntimeDir $runtimeDir)
                $payload = @{
                    running                 = $running
                    cyclePauseReached       = $cyclePauseReached
                    pid                     = $pidVal
                    liveness                = $liveness
                    phase                   = $phaseVal
                    stepHeartbeatAgeSeconds = $hbAge
                    boundSeconds            = $bound
                    watchdogLapsed          = $lapsed
                    recoveryDisabled        = $recoveryDisabled
                    runnerState             = $runState
                    lastExit                = $lastExit
                } | ConvertTo-Json -Compress -Depth 4
                $body = [System.Text.Encoding]::UTF8.GetBytes($payload)
                $res.ContentLength64 = $body.Length
                $res.OutputStream.Write($body, 0, $body.Length)
                $res.OutputStream.Close()
                continue
            }

            # --- REGION: /control/control-status: can this host be driven remotely?
            # See https://yuruna.link/42185271-000c
            if ($path -eq 'control/control-status') {
                $res.ContentType = 'application/json; charset=utf-8'
                $res.Headers.Add('Cache-Control', 'no-store')
                $controlIdentity = Get-ControlIdentityCached
                $csToken = $controlIdentity.Token
                $csTag = $controlIdentity.Tag
                # The caller's vantage rides along so the page can tell whether
                # its Start button can work at all from here: a non-loopback
                # press needs the repair proof header, which the dashboard
                # never carries, so a remote page offers watching instead of a
                # press that can only be refused. Copied before the field is
                # added; the summary parts are cached and shared.
                $repairStatusSummary = [ordered]@{}
                foreach ($repairPair in (Get-HostRepairSummaryCached).GetEnumerator()) { $repairStatusSummary[$repairPair.Key] = $repairPair.Value }
                $repairCallerLoopback = $false
                try { $repairCallerLoopback = [System.Net.IPAddress]::IsLoopback($req.RemoteEndPoint.Address) } catch { $repairCallerLoopback = $false }
                $repairStatusSummary['caller'] = if ($repairCallerLoopback) { 'loopback' } else { 'remote' }
                # The update's caller follows the route's own rule, address and
                # Host header, so the page offers a direct press only where the
                # route accepts one.
                $updateStatusSummary = [ordered]@{}
                foreach ($updatePair in (Get-HostUpdateSummaryCached).GetEnumerator()) { $updateStatusSummary[$updatePair.Key] = $updatePair.Value }
                $updateCallerLoopback = $false
                try { $updateCallerLoopback = Test-HostUpdateLoopbackCaller -RemoteAddress $req.RemoteEndPoint.Address -HostHeader ([string]$req.Headers['Host']) -Port $Port } catch { $updateCallerLoopback = $false }
                $updateStatusSummary['caller'] = if ($updateCallerLoopback) { 'loopback' } else { 'remote' }
                # See https://yuruna.link/42e5cdfd-0045
                $payload = @{
                    ok              = $true
                    hostID          = Get-ArchiveHostID
                    tokenConfigured = (-not [string]::IsNullOrWhiteSpace($csToken))
                    tokenTag        = $csTag
                    utcNow          = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
                    repair         = $repairStatusSummary
                    update          = $updateStatusSummary
                } | ConvertTo-Json -Compress
                $body = [System.Text.Encoding]::UTF8.GetBytes($payload)
                $res.ContentLength64 = $body.Length
                $res.OutputStream.Write($body, 0, $body.Length)
                $res.OutputStream.Close()
                continue
            }

            # --- REGION: /control/host-diagnostic: detached, single-flight host diagnostic
            # See https://yuruna.link/42e5cdfd-0045
            if ($path -eq 'control/host-diagnostic') {
                $diagnosticLocale = Resolve-PageLocale -AcceptLanguage $req.Headers['Accept-Language']
                try {
                    if (-not (Test-StatusRouteReady -Route 'host-diagnostic').Ready) {
                        Send-JsonReply -Response $res -Request $req -StatusCode 503 -Body ([ordered]@{ ok = $false; reason = 'listener_dependency_missing' }) `
                            -MessageKey 'status.api_listener_dependency_missing'
                        continue
                    }
                    $diagnosticDirectory = Get-StatusWorkerDirectory -Name 'host-diagnostic' -ServedRoot $servedRootSet -Confirm:$false
                    if (-not $diagnosticDirectory.Resolved) {
                        $privateReason = ([string]$diagnosticDirectory.Reason).Replace('-', '_')
                        Send-JsonReply -Response $res -Request $req -StatusCode 503 -Body ([ordered]@{ ok = $false; reason = 'private_state_unavailable' }) `
                            -MessageKey 'status.api_private_state_unavailable' -MessageArguments @{ reason = $privateReason }
                        continue
                    }
                    $diagnosticText = $null
                    $diagnosticCode = ''
                    if (-not [System.IO.File]::Exists($diagScriptPath)) {
                        $diagnosticCode = 'status.api_diagnostic_script_missing'
                        $diagnosticText = Format-CatalogMessage -Key $diagnosticCode -Locale $diagnosticLocale.Tag -Arguments @{ path = $diagScriptPath }
                    } else {
                        $diagnosticState = Get-HostDiagnosticRouteState -WorkDirectory $diagnosticDirectory.Path -NowUtc ([DateTime]::UtcNow) `
                            -LastSpawnUtc $script:HostDiagSpawnUtc -LastSpawnRunID ([string]$script:HostDiagSpawnRunID)
                        if ($diagnosticState.Action -eq 'serve') {
                            $diagnosticText = [System.IO.File]::ReadAllText($diagnosticState.ResultPath)
                        } elseif ($diagnosticState.Action -eq 'serve_failure') {
                            $diagnosticCode = 'status.api_diagnostic_failed'
                            $diagnosticText = Format-CatalogMessage -Key $diagnosticCode -Locale $diagnosticLocale.Tag -Arguments @{ detail = [string]$diagnosticState.FailureReason }
                        } else {
                            $diagnosticRunID = [string]$diagnosticState.RunId
                            if ($diagnosticState.Action -eq 'spawn') {
                                $diagnosticRunID = New-StatusOperationID
                                $diagnosticLaunch = Start-StatusWorker -Directory $diagnosticDirectory.Path -StdInPath $diagnosticDirectory.StdInPath `
                                    -ScriptPath $hostDiagnosticWorker -TranscriptStem $diagnosticRunID `
                                    -ArgumentList @('-RunID', $diagnosticRunID, '-DiagnosticScriptPath', $diagScriptPath, '-WorkDirectory', $diagnosticDirectory.Path, '-WorkingDirectory', $repoRoot)
                                if (-not $diagnosticLaunch.Launched) {
                                    $launchReason = ([string]$diagnosticLaunch.Reason).Replace('-', '_')
                                    Send-JsonReply -Response $res -Request $req -StatusCode 503 -Body ([ordered]@{ ok = $false; reason = 'launcher_failed' }) `
                                        -MessageKey 'status.api_worker_launcher_failed' -MessageArguments @{ reason = $launchReason }
                                    continue
                                }
                                $script:HostDiagSpawnUtc = [DateTime]::UtcNow
                                $script:HostDiagSpawnRunID = $diagnosticRunID
                            }
                            Send-JsonReply -Response $res -Request $req -StatusCode 202 -RetryAfter '3' `
                                -Body ([ordered]@{ ok = $true; action = 'pending'; runID = $diagnosticRunID; retryAfterSeconds = 3 })
                            continue
                        }
                    }
                    $res.StatusCode = 200
                    $res.ContentType = 'text/plain; charset=utf-8'
                    $res.Headers.Set('Cache-Control', 'no-store')
                    if ($diagnosticCode) {
                        Set-ResponseLocaleHeaders -Response $res -Locale $diagnosticLocale
                        $res.Headers.Set('X-Yuruna-Message-Code', $diagnosticCode)
                    }
                    $reportBytes = [System.Text.Encoding]::UTF8.GetBytes([string]$diagnosticText)
                    $res.ContentLength64 = $reportBytes.Length
                    if ($req.HttpMethod -ne 'HEAD') {
                        $res.OutputStream.Write($reportBytes, 0, $reportBytes.Length)
                    }
                    $res.OutputStream.Close()
                } catch {
                    Write-ServerErr "host-diagnostic failed: $($_.Exception.GetType().FullName): $($_.Exception.Message)"
                    try {
                        Send-JsonReply -Response $res -Request $req -StatusCode 500 -Body ([ordered]@{ ok = $false; reason = 'internal_error' }) -MessageKey 'status.api_internal_error'
                    } catch {
                        Write-ServerErr "host-diagnostic reply failed: $($_.Exception.Message)"
                        try { $res.Abort() } catch { Write-Debug $_ }
                    }
                }
                continue
            }

            # --- REGION: /control/host-aliases: networkStorage server names -> IPs as THIS host resolves them
            # See https://yuruna.link/42e5cdfd-0045
            if ($path -eq 'control/host-aliases') {
                $res.ContentType = 'application/json; charset=utf-8'
                $res.Headers.Add('Cache-Control', 'no-store')
                if ($req.HttpMethod -ne 'GET' -and $req.HttpMethod -ne 'HEAD') {
                    $res.StatusCode = 405
                    $res.Headers.Add('Allow', 'GET')
                    $bytes = (Get-StatusMessageBytes -Request $req -Response $res -Key 'status.api_method_not_allowed_be4fb6a2' -Json)
                } elseif (-not (Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.PoolStorage.psm1' -RequiredCommand 'Get-PoolStorageServerName')) {
                    $res.StatusCode = 500
                    $bytes = (Get-StatusMessageBytes -Request $req -Response $res -Key 'status.api_test_poolstorage_test_config_could_not_be_loaded_in_th_108a1c6c' -Json)
                } else {
                    try {
                        $doc = Get-YurunaConfigContent -ID test-config -RepoRoot $repoRoot -Path $testConfigFile -ThrowOnError
                        $ns  = if ($doc -is [System.Collections.IDictionary]) { $doc['networkStorage'] } else { $null }
                        $aliases    = [ordered]@{}
                        $unresolved = [System.Collections.Generic.List[string]]::new()
                        if ($ns -is [System.Collections.IDictionary]) {
                            foreach ($npKey in @('poolStorageNetworkPath', 'stashStorageNetworkPath')) {
                                $np = if ($ns.Contains($npKey)) { "$($ns[$npKey])".Trim() } else { '' }
                                if (-not $np) { continue }
                                $server = Get-PoolStorageServerName -NetworkPath $np
                                if (-not $server -or $aliases.Contains($server) -or $unresolved.Contains($server)) { continue }
                                try {
                                    $addrs = [System.Net.Dns]::GetHostAddresses($server)
                                    $pick = $addrs | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1
                                    if (-not $pick) { $pick = $addrs | Select-Object -First 1 }
                                    if ($pick) { $aliases[$server] = $pick.ToString() } else { [void]$unresolved.Add($server) }
                                } catch {
                                    [void]$unresolved.Add($server)
                                }
                            }
                        }
                        $payload = @{ ok = $true; aliases = $aliases; unresolved = @($unresolved) } | ConvertTo-Json -Compress -Depth 5
                        $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
                    } catch {
                        $res.StatusCode = 500
                        $errMsg = (ConvertTo-JsonEscapedString $_.Exception.Message)
                        $bytes = [System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"' + $errMsg + '"}')
                    }
                }
                $res.ContentLength64 = $bytes.Length
                if ($req.HttpMethod -ne 'HEAD') {
                    $res.OutputStream.Write($bytes, 0, $bytes.Length)
                }
                $res.OutputStream.Close()
                continue
            }

            # --- REGION: /control/vault-credential: token-gated credential exchange between hosts
            # See https://yuruna.link/42e5cdfd-0045
            if ($path -eq 'control/vault-credential') {
                $res.ContentType = 'application/json; charset=utf-8'
                $res.Headers.Add('Cache-Control', 'no-store')
                $vcStatus = 200
                $vcError  = $null
                $vcCode = 'status.api_detail_caf3c2c2'
                $vcLocale = Resolve-PageLocale -AcceptLanguage $req.Headers['Accept-Language']
                Set-ResponseLocaleHeaders -Response $res -Locale $vcLocale
                $qUser   = $req.QueryString['user']
                $qSecret = $req.QueryString['secret']
                $qNonce  = $req.QueryString['nonce']
                $qProof  = $req.QueryString['proof']
                $descriptor = $null
                if ($req.HttpMethod -ne 'GET') {
                    $vcStatus = 405; $vcCode = 'status.api_method_not_allowed_be4fb6a2'; $vcError = Format-CatalogMessage -Key $vcCode -Locale $vcLocale.Tag
                    $res.Headers.Add('Allow', 'GET')
                } elseif (([bool]$qUser -eq [bool]$qSecret) -or -not $qNonce -or -not $qProof) {
                    $vcStatus = 400; $vcCode = 'status.api_user_nonce_and_proof_query_parameters_are_required_1a7f21f9'; $vcError = Format-CatalogMessage -Key $vcCode -Locale $vcLocale.Tag
                } elseif ($qSecret) {
                    # Validate the registry selection before loading the vault or
                    # consulting the internal key. Its existence is public metadata.
                    if ($qSecret -cmatch '^(.+):([^:]+)\z') {
                        try {
                            $descriptor = Get-YurunaConfigSecretDescriptor -ID $Matches[1] -Key $Matches[2] -RepoRoot $repoRoot -Shareable |
                                Where-Object { "$($_.Id):$($_.Key)" -ceq $qSecret }
                        } catch { Write-Debug 'The requested configuration id is not registered.' }
                    }
                    if (-not $descriptor) {
                        $vcStatus = 404
                        $vcError = Format-CatalogMessage -Key $vcCode -Locale $vcLocale.Tag -Arguments @{ detail = 'The requested shareable configuration leaf does not exist.' }
                    }
                }
                if (-not $vcError -and -not (Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.HostConfigSync.psm1' -RequiredCommand 'Test-ConfigSyncProof', 'Protect-ConfigSyncCredential', 'Get-InternalAuthenticationKey')) {
                    $vcStatus = 500; $vcCode = 'status.api_test_configservicesync_test_config_could_not_be_loaded_084ff97c'; $vcError = Format-CatalogMessage -Key $vcCode -Locale $vcLocale.Tag
                }
                if (-not $vcError) {
                    # Lazy authentication-extension load: open the vault only
                    # when a peer asks for a supported credential.
                    if (Import-RouteModule -ModuleRelativePath 'framework/runner/modules/Test.Extension.psm1' -RequiredCommand 'Import-Extension') {
                        try { $null = Import-Extension -Area 'authentication' -RequireSingle } catch { Write-Debug 'The authentication extension could not be loaded.' }
                    }
                    if ($qUser -and (-not (Get-Command Get-EffectiveUser -ErrorAction SilentlyContinue) -or
                        -not (Get-Command Test-VaultEntry -ErrorAction SilentlyContinue))) {
                        $vcStatus = 503; $vcCode = 'status.api_authentication_extension_unavailable_2ece9896'; $vcError = Format-CatalogMessage -Key $vcCode -Locale $vcLocale.Tag
                    }
                }
                if (-not $vcError) {
                    try {
                        if ($qUser) {
                            $doc = Get-YurunaConfigContent -ID test-config -RepoRoot $repoRoot -Path $testConfigFile -ThrowOnError
                            $ns = if ($doc -is [System.Collections.IDictionary]) { $doc['networkStorage'] }
                            $allowed = if ($ns -is [System.Collections.IDictionary]) {
                                foreach ($key in 'poolStorageSmbAccount', 'stashStorageSmbAccount') {
                                    ([string]$ns[$key]).Trim()
                                }
                            }
                            if ($qUser -cnotin $allowed) {
                                $vcStatus = 404; $vcCode = 'status.api_user_not_referenced_by_this_host_s_networkstorage_conf_08561dd3'; $vcError = Format-CatalogMessage -Key $vcCode -Locale $vcLocale.Tag
                            }
                        }
                        if (-not $vcError) {
                            $identity = if ($qSecret) { $qSecret } else { $qUser }
                            # The legacy key name remains valid for peers already using it.
                            $vcToken = Get-InternalAuthenticationKey
                            if (-not $vcToken) {
                                $vcStatus = 503; $vcCode = 'status.api_internal_authentication_key_not_configured_on_this_hos_db3031f0'; $vcError = Format-CatalogMessage -Key $vcCode -Locale $vcLocale.Tag
                            } elseif (-not (Test-ConfigSyncProof -Token $vcToken -User $identity -Nonce $qNonce -Proof $qProof)) {
                                $vcStatus = 403; $vcCode = 'status.api_proof_mismatch_wrong_or_stale_internal_authentication__9dcc8f9b'; $vcError = Format-CatalogMessage -Key $vcCode -Locale $vcLocale.Tag
                            } else {
                                $pw = $null
                                if ($descriptor) {
                                    $options = if ($descriptor.Id -eq 'test-config') { @{ Path = $testConfigFile } } else { @{} }
                                    $secret = Get-YurunaConfigValue -ID $descriptor.Id -Key $descriptor.Segments -RepoRoot $repoRoot -ResolveSecret @options
                                    if ($secret.Source -eq 'current' -and $secret.State -in @('set', 'literal')) { $pw = [string]$secret.Value }
                                    if (-not $pw) {
                                        $vcStatus = 404
                                        $vcError = Format-CatalogMessage -Key $vcCode -Locale $vcLocale.Tag -Arguments @{ detail = 'The requested shareable configuration leaf is unset.' }
                                    }
                                } else {
                                    $um = Get-EffectiveUser -LogicalUser $qUser
                                    $vcKey = if ($um.vaultKey) { $um.vaultKey } else { [string]$qUser }
                                    if (Test-VaultEntry -VaultKey $vcKey) {
                                        $pw = Get-Password -Username $qUser
                                    } else {
                                        $vcStatus = 404; $vcCode = 'status.api_no_stored_credential_for_that_user_on_this_host_3f8ab13b'; $vcError = Format-CatalogMessage -Key $vcCode -Locale $vcLocale.Tag
                                    }
                                }
                                if (-not $vcError) {
                                    $envelope = Protect-ConfigSyncCredential -Token $vcToken -User $identity -ClientNonce $qNonce -Password $pw
                                    $envelope['ok'] = $true
                                    $payload = $envelope | ConvertTo-Json -Compress -Depth 3
                                }
                            }
                        }
                    } catch {
                        $vcStatus = 500
                        $vcError = Format-CatalogMessage -Key $vcCode -Locale $vcLocale.Tag -Arguments @{ detail = 'Unable to read the requested credential.' }
                        Write-ServerErr 'vault-credential failed: unable to read the requested credential'
                    }
                }
                if ($vcError) {
                    $res.StatusCode = $vcStatus
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes((@{ ok = $false; code = $vcCode; error = $vcError } | ConvertTo-Json -Compress))
                } else {
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
                }
                $res.ContentLength64 = $bytes.Length
                if ($req.HttpMethod -ne 'HEAD') { $res.OutputStream.Write($bytes, 0, $bytes.Length) }
                $res.OutputStream.Close()
                continue
            }

            # --- REGION: Control endpoints: Pause/Continue back-channel from UI
            # See https://yuruna.link/42185271-0009
            if ($path -eq 'control/step-pause' -or $path -eq 'control/step-resume' -or
                $path -eq 'control/cycle-pause' -or $path -eq 'control/cycle-resume') {
                $isCycle = ($path -like 'control/cycle-*')
                $desiredPaused = ($path -like 'control/*-pause')
                $targetFile = if ($isCycle) { $cyclePauseFile } else { $stepPauseFile }
                $fieldName  = if ($isCycle) { 'cyclePaused' } else { 'stepPaused' }
                $sinceField = if ($isCycle) { 'cyclePausedSinceUtc' } else { 'stepPausedSinceUtc' }
                # status.json is stamped here as well as the flag file, and a flag that
                # was not written is a refused request, never an ok.
                $sinceValue = ''
                $flagError = $null
                try {
                    if ($desiredPaused) {
                        $sinceValue = (Get-Date -Format o)
                        Set-Content -Path $targetFile -Value $sinceValue -ErrorAction Stop
                    } else {
                        # File.Delete never prompts (Remove-Item asks before
                        # removing a directory, and a prompt would hold this
                        # one-request-at-a-time listener) and answers a missing
                        # file with nothing to do.
                        [System.IO.File]::Delete($targetFile)
                    }
                } catch { $flagError = $_.Exception.Message }
                if ($flagError) {
                    Write-ServerErr "$path flag write failed: $flagError"
                    Send-JsonError -Response $res -StatusCode 500 -Request $req -Key 'status.api_write_failed_detail_c07681e1' -Arguments @{ detail = $flagError }
                    continue
                }
                # The flag is the source of truth and the runner mirrors it on
                # its next write; this stamp only shows the change sooner. It is
                # a read-modify-write under the shared status-file lock, so a
                # runner write in between is never overwritten.
                try {
                    if (-not (Update-StatusDocumentField -StatusPath $statusJsonFile -Field @{ $fieldName = $desiredPaused; $sinceField = $sinceValue } -Confirm:$false)) {
                        Write-ServerErr "$path status.json stamp not written; the runner mirrors the flag on its next write"
                    }
                } catch { Write-ServerErr "$path status.json stamp failed: $($_.Exception.Message)" }
                $res.ContentType = 'application/json; charset=utf-8'
                $res.Headers.Add('Cache-Control', 'no-store')
                $pausedJson = if ($desiredPaused) { 'true' } else { 'false' }
                $payload = '{"ok":true,"' + $fieldName + '":' + $pausedJson + '}'
                $body = [System.Text.Encoding]::UTF8.GetBytes($payload)
                $res.ContentLength64 = $body.Length
                $res.OutputStream.Write($body, 0, $body.Length)
                $res.OutputStream.Close()
                continue
            }

            # --- REGION: /control/lab-hold-release: stop waiting on a lab service
            # See https://yuruna.link/42e5cdfd-0045
            if ($path -eq 'control/lab-hold-release') {
                if ($req.HttpMethod -ne 'POST') {
                    Send-JsonError -Response $res -StatusCode 405 -Request $req -Key 'status.api_post_required_663cc07c'
                    continue
                }
                if (-not (Test-Path $labHoldFile)) {
                    Send-JsonError -Response $res -StatusCode 409 -Request $req -Key 'status.api_no_lab_hold_is_active_49dd8185'
                    continue
                }
                try {
                    Set-Content -Path $labHoldReleaseFile -Value (Get-Date -Format o) -ErrorAction Stop
                } catch {
                    Write-ServerErr "lab-hold-release flag write failed: $($_.Exception.Message)"
                    Send-JsonError -Response $res -StatusCode 500 -Request $req -Key 'status.api_write_failed_detail_c07681e1' -Arguments @{ detail = $_.Exception.Message }
                    continue
                }
                $res.ContentType = 'application/json; charset=utf-8'
                $res.Headers.Add('Cache-Control', 'no-store')
                $payload = '{"ok":true,"labHoldRelease":true}'
                $body = [System.Text.Encoding]::UTF8.GetBytes($payload)
                $res.ContentLength64 = $body.Length
                $res.OutputStream.Write($body, 0, $body.Length)
                $res.OutputStream.Close()
                continue
            }

            # --- REGION: /control/break-continue: Continue-from-break button
            # See https://yuruna.link/42e5cdfd-0045
            if ($path -eq 'control/break-continue') {
                $res.ContentType = 'application/json; charset=utf-8'
                $res.Headers.Add('Cache-Control', 'no-store')
                if ($req.HttpMethod -ne 'POST' -and $req.HttpMethod -ne 'PUT') {
                    $res.Headers.Add('Allow', 'POST, PUT')
                    Send-JsonError -Response $res -StatusCode 405 -Request $req -Key 'status.api_post_required_663cc07c'
                    continue
                }
                $breakActiveFile   = Join-Path $runtimeDir 'break-active.json'
                $breakContinueFile = Join-Path $runtimeDir 'control.break-continue'
                if (-not (Test-Path -LiteralPath $breakActiveFile)) {
                    Send-JsonError -Response $res -StatusCode 409 -Request $req -Key 'status.api_no_break_active_bc29bdab'
                    continue
                }
                try {
                    Set-Content -Path $breakContinueFile -Value (Get-Date -Format o) -ErrorAction Stop
                } catch {
                    Send-JsonError -Response $res -StatusCode 500 -Request $req -Key 'status.api_write_failed_detail_c07681e1' -Arguments @{ detail = $_.Exception.Message }
                    continue
                }
                $body = [System.Text.Encoding]::UTF8.GetBytes('{"ok":true}')
                $res.ContentLength64 = $body.Length
                $res.OutputStream.Write($body, 0, $body.Length)
                $res.OutputStream.Close()
                continue
            }

            # --- REGION: /control/start-cycle: queue the save-and-restart worker
            # See https://yuruna.link/42e5cdfd-0045
            if ($path -eq 'control/start-cycle') {
                try {
                    if ($req.HttpMethod -ne 'POST' -and $req.HttpMethod -ne 'PUT') {
                        $res.ContentType = 'application/json; charset=utf-8'
                        $res.Headers.Add('Cache-Control', 'no-store')
                        Send-JsonError -Response $res -StatusCode 405 -Request $req -Key 'status.api_post_required_663cc07c'
                        continue
                    }
                    if (-not (Test-StatusRouteReady -Route 'start-cycle').Ready) {
                        Send-JsonReply -Response $res -Request $req -StatusCode 503 -Body ([ordered]@{ ok = $false; reason = 'listener_dependency_missing' }) `
                            -MessageKey 'status.api_listener_dependency_missing'
                        continue
                    }
                    Submit-CycleRequest -Request $req -Response $res
                } catch {
                    Write-ServerErr "start-cycle failed: $($_.Exception.GetType().FullName): $($_.Exception.Message)"
                    try {
                        Send-JsonReply -Response $res -Request $req -StatusCode 500 -Body ([ordered]@{ ok = $false; reason = 'internal_error' }) -MessageKey 'status.api_internal_error'
                    } catch {
                        Write-ServerErr "start-cycle reply failed: $($_.Exception.Message)"
                        try { $res.Abort() } catch { Write-Debug $_ }
                    }
                }
                continue
            }

            # --- REGION: /control/host-repair: bounded admission and detached repair worker
            # See https://yuruna.link/42e5cdfd-0045
            if ($path -eq 'control/host-repair') {
                try {
                    if ($req.HttpMethod -ne 'POST') {
                        $res.ContentType = 'application/json; charset=utf-8'
                        $res.Headers.Add('Cache-Control', 'no-store')
                        $res.Headers.Add('Allow', 'POST')
                        Send-JsonError -Response $res -StatusCode 405 -Request $req -Key 'status.api_post_required_663cc07c'
                        continue
                    }
                    if (-not (Test-StatusRouteReady -Route 'host-repair').Ready) {
                        Send-JsonReply -Response $res -Request $req -StatusCode 503 -Close -Body ([ordered]@{ ok = $false; reason = 'listener_dependency_missing' }) `
                            -MessageKey 'status.api_listener_dependency_missing'
                        continue
                    }
                    if (-not (Test-HostControlContentType -ContentType ([string]$req.ContentType))) {
                        Send-JsonReply -Response $res -Request $req -StatusCode 415 -Close -Body ([ordered]@{ ok = $false; reason = 'unsupported_media_type' }) `
                            -MessageKey 'status.api_unsupported_media_type'
                        continue
                    }
                    # A declared length past the cap is refused before a byte is
                    # read. It is only a shortcut: the reader counts the bytes it
                    # receives, so a chunked or understated body is cut off one
                    # byte past the cap all the same.
                    if ($req.ContentLength64 -gt 4096) {
                        Send-JsonReply -Response $res -Request $req -StatusCode 413 -Close -Body ([ordered]@{ ok = $false; reason = 'payload_too_large' }) `
                            -MessageKey 'status.api_payload_too_large_4_kb'
                        continue
                    }
                    $repairAvailability = Get-HostRepairSummaryCached
                    if ($repairAvailability.availability -ne 'available') {
                        Send-JsonReply -Response $res -Request $req -StatusCode 503 -Close -Body ([ordered]@{ ok = $false; reason = 'repair_unavailable' }) `
                            -MessageKey 'status.api_host_repair_unavailable' -MessageArguments @{ reason = [string]$repairAvailability.reason }
                        continue
                    }
                    if ($pendingBodies.Count -ge 4) {
                        Send-JsonReply -Response $res -Request $req -StatusCode 503 -Close -RetryAfter '2' -Body ([ordered]@{ ok = $false; reason = 'listener_busy' }) `
                            -MessageKey 'status.api_listener_busy'
                        continue
                    }
                    $repairLoopback = $false
                    try { $repairLoopback = [System.Net.IPAddress]::IsLoopback($req.RemoteEndPoint.Address) } catch { $repairLoopback = $false }
                    Add-PendingRequestBody -RequestContext $ctx -Loopback $repairLoopback -ProofWire ([string]$req.Headers['X-Yuruna-Repair-Proof'])
                } catch {
                    Write-ServerErr "control/host-repair failed before its body was read: $($_.Exception.GetType().FullName): $($_.Exception.Message)"
                    try {
                        Send-JsonReply -Response $res -Request $req -StatusCode 500 -Close -Body ([ordered]@{ ok = $false; reason = 'internal_error' }) -MessageKey 'status.api_internal_error'
                    } catch {
                        Write-ServerErr "control/host-repair reply failed: $($_.Exception.Message)"
                        try { $res.Abort() } catch { Write-Debug $_ }
                    }
                }
                continue
            }

            # --- REGION: /control/host-update: bounded admission, claimed by the host controller
            # See https://yuruna.link/42185271-0014
            if ($path -eq 'control/host-update') {
                try {
                    if ($req.HttpMethod -ne 'POST') {
                        $res.ContentType = 'application/json; charset=utf-8'
                        $res.Headers.Add('Cache-Control', 'no-store')
                        $res.Headers.Add('Allow', 'POST')
                        Send-JsonError -Response $res -StatusCode 405 -Request $req -Key 'status.api_post_required_663cc07c'
                        continue
                    }
                    if (-not (Test-StatusRouteReady -Route 'host-update').Ready) {
                        Send-JsonReply -Response $res -Request $req -StatusCode 503 -Close -Body ([ordered]@{ ok = $false; reason = 'listener_dependency_missing' }) `
                            -MessageKey 'status.api_listener_dependency_missing'
                        continue
                    }
                    if (-not (Test-HostControlContentType -ContentType ([string]$req.ContentType))) {
                        Send-JsonReply -Response $res -Request $req -StatusCode 415 -Close -Body ([ordered]@{ ok = $false; reason = 'unsupported_media_type' }) `
                            -MessageKey 'status.api_unsupported_media_type'
                        continue
                    }
                    if ($req.ContentLength64 -gt 4096) {
                        Send-JsonReply -Response $res -Request $req -StatusCode 413 -Close -Body ([ordered]@{ ok = $false; reason = 'payload_too_large' }) `
                            -MessageKey 'status.api_payload_too_large_4_kb'
                        continue
                    }
                    if ($pendingBodies.Count -ge 4) {
                        Send-JsonReply -Response $res -Request $req -StatusCode 503 -Close -RetryAfter '2' -Body ([ordered]@{ ok = $false; reason = 'listener_busy' }) `
                            -MessageKey 'status.api_listener_busy'
                        continue
                    }
                    # Decided now, from the address and the Host header the
                    # request arrived with; the body is dispatched later.
                    $updateLoopback = $false
                    try { $updateLoopback = Test-HostUpdateLoopbackCaller -RemoteAddress $req.RemoteEndPoint.Address -HostHeader ([string]$req.Headers['Host']) -Port $Port } catch { $updateLoopback = $false }
                    Add-PendingRequestBody -RequestContext $ctx -Route 'host-update' -UpdateLoopback $updateLoopback -ProofWire ([string]$req.Headers['X-Yuruna-Update-Proof'])
                } catch {
                    Write-ServerErr "control/host-update failed before its body was read: $($_.Exception.GetType().FullName): $($_.Exception.Message)"
                    try {
                        Send-JsonReply -Response $res -Request $req -StatusCode 500 -Close -Body ([ordered]@{ ok = $false; reason = 'internal_error' }) -MessageKey 'status.api_internal_error'
                    } catch {
                        Write-ServerErr "control/host-update reply failed: $($_.Exception.Message)"
                        try { $res.Abort() } catch { Write-Debug $_ }
                    }
                }
                continue
            }

            # --- REGION: /livecheck -- cheap reachability probe for guests
            # See https://yuruna.link/42e5cdfd-0045
            if ($path -eq 'livecheck' -or $path -eq 'livecheck/') {
                $res.ContentType = 'application/json; charset=utf-8'
                $res.Headers.Add('Cache-Control', 'no-store')
                $livecheck = [ordered]@{
                    ok      = $true
                    service = if ($syzygyRole) { $syzygyServiceName } else { 'yuruna-host-service' }
                    time    = (Get-Date).ToString('o')
                }
                # A guest seeded with this host's guest-channel key sends a nonce
                # and accepts only an answer that proves the key, so a directory
                # answer or a stale address cannot hand it to another responder.
                # A nonce-less probe (older guests, reachability checks) gets the
                # same answer as before.
                $nonce = [string]$req.QueryString['nonce']
                if ($nonce -cmatch '^[0-9a-f]{16,128}$') {
                    $channelKey = ''
                    try { $channelKey = Get-YurunaGuestChannelKey } catch { Write-ServerErr "guest-channel key read failed: $($_.Exception.Message)" }
                    if ($channelKey) {
                        $livecheckHostID = Get-ArchiveHostID
                        $livecheck.hostID = $livecheckHostID
                        $livecheck.proof = Get-YurunaGuestChannelProof -Key $channelKey -HostID $livecheckHostID -Nonce $nonce
                    }
                }
                $payload = $livecheck | ConvertTo-Json -Compress
                $body = [System.Text.Encoding]::UTF8.GetBytes($payload)
                $res.ContentLength64 = $body.Length
                # HEAD: advertise Content-Length but send no body.
                # If the server sends a response body for HEAD, HTTP.sys resets
                # the connection. The wget --spider test in
                # framework/automation/fetch-and-execute.sh then fails. The script
                # gets each file from GitHub.
                if ($req.HttpMethod -ne 'HEAD') {
                    $res.OutputStream.Write($body, 0, $body.Length)
                }
                $res.OutputStream.Close()
                continue
            }

            # --- REGION: /ca.crt -- caching-proxy-service CA for guest CA self-heal
            # See https://yuruna.link/42e5cdfd-0045
            if ($path -eq 'ca.crt' -or $path -eq 'ca.crt/') {
                $caRes = $null
                try { $caRes = Resolve-CachingProxyServiceCACertPem } catch { $caRes = $null }
                if ($caRes -and $caRes.Pem) {
                    $res.ContentType = 'application/x-x509-ca-cert'
                    $res.Headers.Add('Cache-Control', 'no-store')
                    $res.Headers.Add('X-Yuruna-CA-Source', [string]$caRes.Source)
                    $body = [System.Text.Encoding]::ASCII.GetBytes([string]$caRes.Pem)
                } else {
                    $res.StatusCode = 404
                    $res.ContentType = 'application/json; charset=utf-8'
                    $body = (Get-StatusMessageBytes -Request $req -Response $res -Key 'status.api_no_caching_proxy_service_ca_resolvable_f924b0aa' -Json)
                }
                $res.ContentLength64 = $body.Length
                # HEAD: advertise Content-Length but send no body -- HTTP.sys
                # RSTs the connection when user code writes a body for a HEAD,
                # which would make a guest's wget --spider silently fall back.
                if ($req.HttpMethod -ne 'HEAD') {
                    $res.OutputStream.Write($body, 0, $body.Length)
                }
                $res.OutputStream.Close()
                continue
            }

            # --- REGION: /diagnostics/<folder>/<filename> -- guest-pushed diagnostic dump
            # See https://yuruna.link/42e5cdfd-0045
            if ($path -like 'diagnostics/*') {
                $res.ContentType = 'application/json; charset=utf-8'
                $res.Headers.Add('Cache-Control', 'no-store')
                if ($req.HttpMethod -ne 'POST' -and $req.HttpMethod -ne 'PUT') {
                    $res.Headers.Add('Allow', 'POST, PUT')
                    Send-JsonError -Response $res -StatusCode 405 -Request $req -Key 'status.api_method_not_allowed_post_the_dump_body_fa73866b'
                    continue
                }
                # See https://yuruna.link/42e5cdfd-0045
                $rel  = $path.Substring(12)
                $segs = @($rel -split '/' | Where-Object { $_ })
                if ($segs.Count -lt 2 -or ($segs | Where-Object { -not $_ })) {
                    Send-JsonError -Response $res -StatusCode 400 -Request $req -Key 'status.api_expected_diagnostics_folder_filename_5f581c78'
                    continue
                }
                $diagFile   = $segs[-1]
                $folderSegs = $segs[0..($segs.Count - 2)]
                # Relative folder path reported in the success payload and error log below.
                $diagFolder = ($folderSegs -join '/')
                # See https://yuruna.link/42e5cdfd-0045
                $segReject = $false
                foreach ($seg in $folderSegs) {
                    if ($seg -match '[\\]' -or $seg -match '\.\.') { $segReject = $true; break }
                }
                if ($segReject) {
                    Send-JsonError -Response $res -StatusCode 400 -Request $req -Key 'status.api_folder_segment_contains_traversal_or_backslash_0ada7fa5'
                    continue
                }
                if ($diagFile -notlike '*.system.diagnostic.*.txt' -or $diagFile -match '[\\/]' -or $diagFile -match '\.\.') {
                    Send-JsonError -Response $res -StatusCode 400 -Request $req -Key 'status.api_filename_must_match_system_diagnostic_id_txt_ec048334'
                    continue
                }
                $folderPath = $logDir
                foreach ($seg in $folderSegs) { $folderPath = Join-Path $folderPath $seg }
                if (-not (Test-Path -LiteralPath $folderPath -PathType Container)) {
                    Send-JsonError -Response $res -StatusCode 404 -Request $req -Key 'status.api_failure_folder_not_found_runner_must_have_created_it_f_2d632e5e'
                    continue
                }
                # Pin the resolved file under logDir so a folder name that
                # somehow normalized to a parent (won't happen given the
                # checks above, but layered defense) still can't escape.
                $filePath = [System.IO.Path]::GetFullPath((Join-Path $folderPath $diagFile))
                # Separator-anchored prefix: a bare StartsWith would also
                # admit sibling directories sharing the prefix (log-root
                # 'log' vs 'log-evil').
                $logRootFull = [System.IO.Path]::GetFullPath($logDir).TrimEnd([System.IO.Path]::DirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
                if (-not $filePath.StartsWith($logRootFull, [System.StringComparison]::Ordinal)) {
                    Send-JsonError -Response $res -StatusCode 403 -Request $req -Key 'status.api_path_escapes_log_root_13754cf8'
                    continue
                }
                if ($req.ContentLength64 -gt 5MB) {
                    Send-JsonError -Response $res -StatusCode 413 -Request $req -Key 'status.api_payload_too_large_5_mb_ab90ca52'
                    continue
                }
                Add-PendingRequestBody -RequestContext $ctx -Upload ([pscustomobject]@{
                    Kind = 'diagnostics'; Target = $filePath; RelativePath = $diagFolder + '/' + $diagFile
                    MaximumBytes = 5MB; SizeMessage = 'status.api_payload_too_large_5_mb_ab90ca52'
                })
                continue
            }

            # --- REGION: /archive-digest -- the served archive's digest, under the guest-channel key
            if ($path -eq 'archive-digest') {
                Send-ArchiveDigest -Response $res -Request $req
                continue
            }

            # --- REGION: /yuruna-archive.tar.gz -- committed-content tarball
            # Replaces `git clone` for guests in the dev iteration loop:
            # `git archive --format=tar.gz HEAD` streams a tarball of
            # the latest committed tree, no .git/, no working-tree
            # uncommitted noise. Sidesteps the denylist (which forbids
            # .git/) since it does not expose the repo internals.
            if ($path -eq 'yuruna-archive.tar.gz') {
                # See https://yuruna.link/42e5cdfd-0045
                # The seed renderer hashes the same exclusions (Get-YurunaFrameworkArchiveExcludePath).
                Send-GitArchive -Response $res -Request $req -Context $ctx -RepoDir $repoRoot -ErrorLabel 'yuruna-archive' -ExcludePath @('dev-only', 'docs')
                continue
            }

            # --- REGION: /yuruna-project-archive.tar.gz -- project repo tarball
            # See https://yuruna.link/42e5cdfd-0045
            if ($path -eq 'yuruna-project-archive.tar.gz') {
                $projectRoot = Join-Path $repoRoot 'data/work/project'
                if (-not (Test-Path -LiteralPath (Join-Path $projectRoot '.git'))) {
                    $res.StatusCode = 404
                    Send-StatusMessage -Request $req -Response $res -Key 'status.api_project_repo_not_present_on_host_885e6338'
                    continue
                }
                Send-GitArchive -Response $res -Request $req -Context $ctx -RepoDir $projectRoot -ErrorLabel 'yuruna-project-archive'
                continue
            }

            # --- REGION: /log-upload/<rel> -- write a diagnostic file under $logDir
            # See https://yuruna.link/42e5cdfd-0045
            # See https://yuruna.link/42d69dfa-001a
            if ($path -like 'log-upload/*') {
                $res.ContentType = 'application/json; charset=utf-8'
                $res.Headers.Add('Cache-Control', 'no-store')
                if ($req.HttpMethod -ne 'PUT' -and $req.HttpMethod -ne 'POST') {
                    $res.Headers.Add('Allow', 'PUT, POST')
                    Send-JsonError -Response $res -StatusCode 405 -Request $req -Key 'status.api_put_or_post_required_1f919659'
                    continue
                }
                $uploadRel = $path.Substring(11) -replace '\\','/'
                $uploadDeny = $false
                if ([string]::IsNullOrWhiteSpace($uploadRel))             { $uploadDeny = $true }
                elseif ($uploadRel -match '(^|/)\.\.(/|$)')              { $uploadDeny = $true }
                elseif ($uploadRel -match '^/')                           { $uploadDeny = $true }
                elseif (-not ($uploadRel -match '\.(log|txt|json|err|crash|tar)$')) { $uploadDeny = $true }
                if ($uploadDeny) {
                    Send-JsonError -Response $res -StatusCode 400 -Request $req -Key 'status.api_invalid_upload_path_must_end_in_log_txt_json_err_crash_7020967c'
                    continue
                }
                if ($req.ContentLength64 -gt 4MB) {
                    Send-JsonError -Response $res -StatusCode 413 -Request $req -Key 'status.api_payload_too_large_4_mb_3455f869'
                    continue
                }
                $uploadTarget = Join-Path $logDir $uploadRel
                $uploadFull   = [System.IO.Path]::GetFullPath($uploadTarget)
                # Separator-anchored prefix: a bare StartsWith would also
                # admit sibling directories sharing the prefix.
                $logDirFull   = [System.IO.Path]::GetFullPath($logDir).TrimEnd([System.IO.Path]::DirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
                if (-not $uploadFull.StartsWith($logDirFull, [System.StringComparison]::Ordinal)) {
                    Send-JsonError -Response $res -StatusCode 403 -Request $req -Key 'status.api_path_escapes_log_dir_355b2034'
                    continue
                }
                Add-PendingRequestBody -RequestContext $ctx -Upload ([pscustomobject]@{
                    Kind = 'log-upload'; Target = $uploadFull; RelativePath = $uploadRel
                    MaximumBytes = 4MB; SizeMessage = 'status.api_payload_too_large_4_mb_3455f869'
                })
                continue
            }

            # See https://yuruna.link/42185271-000e
            if ($path -match '^cycle/(\d{1,6})/?$') {
                # Digits only, re-formatted through an int: the captured segment
                # cannot carry a traversal sequence into the filter below.
                $wantedCycle = '{0:D6}' -f [int]$matches[1]
                $cycleHit = @(Get-ChildItem -LiteralPath $logDir -Directory -Filter "$wantedCycle.*" -ErrorAction SilentlyContinue |
                    Sort-Object Name | Select-Object -Last 1)
                if ($cycleHit.Count -eq 0) {
                    # Rotation moves older cycles down into dated history.<date>/
                    # buckets, so the top level only holds the recent ones. Looking
                    # there second keeps the common case a single directory read.
                    $cycleHit = @(Get-ChildItem -LiteralPath $logDir -Directory -Filter 'history.*' -ErrorAction SilentlyContinue |
                        ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Directory -Filter "$wantedCycle.*" -ErrorAction SilentlyContinue } |
                        Sort-Object Name | Select-Object -Last 1)
                }
                if ($cycleHit.Count -eq 0) {
                    # Third tier: the pool share. On a move-mode host this is where
                    # every finished cycle lives, so it is the only tier that can
                    # answer -- the two above see just the running cycle.
                    $archivedName = @(Get-ArchivedCycleName | Where-Object { $_ -like "$wantedCycle.*" } | Sort-Object | Select-Object -Last 1)
                    if ($archivedName.Count -gt 0) {
                        $res.StatusCode = 302
                        $res.Headers.Add('Cache-Control', 'no-store, no-cache, must-revalidate')
                        $res.Headers.Add('Location', "/log/$($archivedName[0])/$($archivedName[0]).html")
                        $res.OutputStream.Close()
                        continue
                    }
                }
                if ($cycleHit.Count -gt 0) {
                    # The folder keeps whatever lifecycle suffix it has on disk
                    # (.incomplete mid-cycle, .aborted.<UTC> after a crash); the
                    # transcript inside is always named with the bare identity.
                    $cycleRoot = (Get-Item -LiteralPath $logDir).FullName.TrimEnd('/','\')
                    $cycleRel  = $cycleHit[0].FullName.Substring($cycleRoot.Length).TrimStart('/','\').Replace('\','/')
                    $cycleBase = $cycleHit[0].Name -replace '\.incomplete$', '' -replace '\.aborted\.[^/\\]+$', ''
                    # 302 + no-store, never 301: the target moves as the folder is
                    # renamed through its lifecycle, so a cached redirect would pin
                    # a reader to a path that no longer exists.
                    $res.StatusCode = 302
                    $res.Headers.Add('Cache-Control', 'no-store, no-cache, must-revalidate')
                    $res.Headers.Add('Location', "/log/$cycleRel/$cycleBase.html")
                    $res.OutputStream.Close()
                    continue
                }
                $res.StatusCode = 404
                $res.ContentType = 'text/plain; charset=utf-8'
                Send-StatusMessage -Request $req -Response $res -Key 'status.api_no_cycle_cycle_in_the_retained_log_history_99ad14e2' -Arguments @{ cycle = $wantedCycle }
                continue
            }

            # --- REGION: /archive/<cycle>.zip -- one cycle folder as a single zip
            # See https://yuruna.link/42185271-000f
            # Packs one cycle folder into a single .zip for share-cycle.html. The
            # leaf is matched against the cycle-folder grammar rather than
            # sanitized, so no path separator survives and the archive cannot be
            # aimed anywhere else on disk.
            if ($path -like 'archive/*') {
                $leaf = $path.Substring(8)
                if ($leaf -notmatch '^(\d{6}\.(\d{4}-\d{2}-\d{2})\.(\d{2}-\d{2}-\d{2})\.([0-9a-fA-F]{32})(?:\.incomplete)?)\.zip$') {
                    $res.StatusCode = 404
                    $res.ContentType = 'text/plain; charset=utf-8'
                    Send-StatusMessage -Request $req -Response $res -Key 'status.api_not_a_cycle_results_archive_name_395b9777'
                    continue
                }
                $cycleFolder = $Matches[1]
                # See https://yuruna.link/42e5cdfd-0045
                $archiveName = '{0}.{1}T{2}Z.zip' -f $Matches[4].Substring(0,8), $Matches[2], $Matches[3]
                $srcDir = Join-Path $logDir $cycleFolder
                if (-not (Test-Path -LiteralPath $srcDir -PathType Container)) {
                    # Archived: pack from the share instead. The zip is still built
                    # on this host from a file system it can see, so the share page
                    # keeps working for a cycle whose local folder has been deleted.
                    $archivedSrc = Resolve-ArchivedLogPath -Rel $cycleFolder
                    if ($archivedSrc -and (Test-Path -LiteralPath $archivedSrc -PathType Container)) { $srcDir = $archivedSrc }
                }
                if (-not (Test-Path -LiteralPath $srcDir -PathType Container)) {
                    $res.StatusCode = 404
                    $res.ContentType = 'text/plain; charset=utf-8'
                    Send-StatusMessage -Request $req -Response $res -Key 'status.api_no_cycle_results_folder_folder_on_this_host_51798923' -Arguments @{ folder = $cycleFolder }
                    continue
                }
                # See https://yuruna.link/42e5cdfd-0045
                if ($req.HttpMethod -eq 'HEAD') {
                    $res.StatusCode = 200
                    $res.ContentType = 'application/zip'
                    $res.Headers.Add('Content-Disposition', ('attachment; filename="' + $archiveName + '"'))
                    $res.Headers.Add('Cache-Control', 'no-store')
                    # See https://yuruna.link/42e5cdfd-0045
                    $res.OutputStream.Close()
                    continue
                }
                # See https://yuruna.link/42e5cdfd-0045
                $tmpArchive = Join-Path $runtimeDir ("share-cycle." + [guid]::NewGuid().ToString('N') + '.zip')
                try {
                    $srcRoot = (Resolve-Path -LiteralPath $srcDir).ProviderPath.TrimEnd('\', '/')
                    $zip = [System.IO.Compression.ZipFile]::Open($tmpArchive, [System.IO.Compression.ZipArchiveMode]::Create)
                    try {
                        foreach ($file in [System.IO.Directory]::EnumerateFiles($srcRoot, '*', [System.IO.SearchOption]::AllDirectories)) {
                            # See https://yuruna.link/42e5cdfd-0045
                            $blocked = $false
                            foreach ($shape in $secretNameShapes) {
                                if ([System.IO.Path]::GetFileName($file) -like $shape) { $blocked = $true; break }
                            }
                            if ($blocked) { continue }
                            # Every entry is rooted at the cycle folder, so an
                            # extract lands one named folder instead of scattering
                            # transcripts into whatever directory the colleague was
                            # in, and the host's own log path stays out of the zip.
                            $entryName = $cycleFolder + '/' + ($file.Substring($srcRoot.Length + 1) -replace '\\', '/')
                            try {
                                # ReadWrite sharing: a cycle that is still running
                                # is being written to while it is packed, and the
                                # read-share default would be refused on the file
                                # its writer still holds open.
                                $inStream = [System.IO.File]::Open($file, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                            } catch [System.IO.IOException] {
                                # Gone or locked outright between the walk and the
                                # read. One file of a live cycle is not worth
                                # failing the whole archive over.
                                continue
                            }
                            try {
                                $entry = $zip.CreateEntry($entryName, [System.IO.Compression.CompressionLevel]::Optimal)
                                $entry.LastWriteTime = [System.IO.File]::GetLastWriteTime($file)
                                $entryStream = $entry.Open()
                                try { $inStream.CopyTo($entryStream) } finally { $entryStream.Dispose() }
                            } finally { $inStream.Dispose() }
                        }
                        # A guest folder that produced no artifacts still says
                        # something by being there, and a zip carries a directory
                        # only when it is named as an entry of its own.
                        foreach ($dir in [System.IO.Directory]::EnumerateDirectories($srcRoot, '*', [System.IO.SearchOption]::AllDirectories)) {
                            if (@([System.IO.Directory]::GetFileSystemEntries($dir)).Count -gt 0) { continue }
                            $null = $zip.CreateEntry($cycleFolder + '/' + ($dir.Substring($srcRoot.Length + 1) -replace '\\', '/') + '/')
                        }
                    } finally { $zip.Dispose() }
                    if (-not (Test-Path -LiteralPath $tmpArchive)) { throw 'the packer produced no archive' }
                    $archiveBytes = [System.IO.File]::ReadAllBytes($tmpArchive)
                    $res.StatusCode = 200
                    $res.ContentType = 'application/zip'
                    $res.Headers.Add('Content-Disposition', ('attachment; filename="' + $archiveName + '"'))
                    $res.Headers.Add('Cache-Control', 'no-store')
                    $res.ContentLength64 = $archiveBytes.Length
                    $res.OutputStream.Write($archiveBytes, 0, $archiveBytes.Length)
                } catch {
                    # Naming the cycle and the failure is the difference between
                    # "that cycle is gone" and "the pack itself broke", which the
                    # share page shows the operator verbatim.
                    Write-ServerErr "archive $cycleFolder failed: $($_.Exception.Message)"
                    $res.StatusCode = 500
                    $res.ContentType = 'text/plain; charset=utf-8'
                    Send-StatusMessage -Request $req -Response $res -Key 'status.api_could_not_pack_folder_detail_268ee848' -Arguments @{ folder = $cycleFolder; detail = $_.Exception.Message } -NoClose
                } finally {
                    Remove-Item -LiteralPath $tmpArchive -Force -ErrorAction SilentlyContinue
                }
                $res.OutputStream.Close()
                continue
            }

            # Dispatch file serving by URL prefix (yuruna-repo/ ->
            # $repoRoot, runtime/ -> $runtimeDir, log/ -> $logDir,
            # else $statusDir); each branch pins the path under its
            # mount root, then the unified denylist ($denyLikeStatus)
            # blocks secrets on every route. See docs/control-routes.md.
            if ($path -like 'yuruna-repo/*') {
                $rel  = $path.Substring(12)
                $root = $repoRoot
            } elseif ($path -like 'runtime/*') {
                $rel  = $path.Substring(8)
                $root = $runtimeDir
            } elseif ($path -like 'log/*') {
                $rel  = $path.Substring(4)
                $root = $logDir
            } elseif ($path -match '^(perf|captures)(?:/|$)') {
                # Use a separate root for each public directory. Other data can contain credentials.
                $mount = $Matches[1]
                $rel = $path.Substring($mount.Length).TrimStart('/')
                $root = Join-Path $repoRoot "data/$mount"
            } else {
                $rel  = $path
                $root = $statusDir
            }
            # Pseudo catalogs are stored under a stable deployment filename but
            # exposed to pages only through a content-addressed URL. An exact
            # canonical match is required: a made-up hash remains a normal
            # nonexistent path and returns 404 instead of serving mismatched
            # bytes under an immutable cache key.
            $immutableLocaleCatalog = $null
            if ($root -ceq $statusDir -and
                $rel -cmatch '^([A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8})*)\.([0-9a-f]{64})\.status\.js$') {
                $candidateCatalog = Get-StatusLocaleCatalogAsset -Locale $Matches[1] -Root $statusDir
                if ($candidateCatalog -and $rel -ceq $candidateCatalog.RequestName) {
                    $immutableLocaleCatalog = $candidateCatalog
                    $rel = $candidateCatalog.SourceName
                }
            }
            $file = Join-Path $root $rel
            # Archived-cycle fallback: a move-mode host has deleted the local folder,
            # so serve the same URL from the mounted share instead. Re-rooting here
            # (rather than rewriting the recorded URLs) is what keeps status.json
            # history rows, per-guest tiles and flame-chart links working unchanged.
            # The containment check below is applied to whichever root won.
            if (($path -like 'log/*') -and -not (Test-Path -LiteralPath $file)) {
                $archived = Resolve-ArchivedLogPath -Rel $rel
                if ($archived) {
                    $file = $archived
                    $root = Get-ArchiveCycleRoot
                }
            }
            $file = [System.IO.Path]::GetFullPath($file)
            $rootFull = [System.IO.Path]::GetFullPath($root).TrimEnd([System.IO.Path]::DirectorySeparatorChar)
            # Equality is legitimate here (empty $rel serves the mount's
            # directory index); the descendant test is separator-anchored so
            # a sibling directory sharing the prefix (e.g. the repo root vs
            # a '<repo>-something' checkout next to it) cannot pass.
            if (-not (($file -ceq $rootFull) -or $file.StartsWith($rootFull + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::Ordinal))) {
                $res.StatusCode = 403
                Send-StatusMessage -Request $req -Response $res -Key 'status.api_forbidden_78342a09'
                continue
            }
            # Apply access rules to the same canonical relative path that
            # file opening uses, so repeated separators cannot bypass them.
            $relNorm = [System.IO.Path]::GetRelativePath($rootFull, $file) -replace '\\', '/'
            # See https://yuruna.link/42e5cdfd-0045
            if ($relNorm.Contains(':')) {
                $res.StatusCode = 403
                Send-StatusMessage -Request $req -Response $res -Key 'status.api_forbidden_78342a09'
                continue
            }
            # A link can point outside the public directory even if the URL is valid.
            if ($path -match '^(?:perf|captures)(?:/|$)' -or
                ($path -like 'yuruna-repo/*' -and $relNorm -like 'data/work/project/*')) {
                $component = $repoRoot
                $linked = $false
                foreach ($part in [IO.Path]::GetRelativePath($repoRoot, $file).Split([IO.Path]::DirectorySeparatorChar)) {
                    $component = [IO.Path]::Combine($component, $part)
                    if ([IO.FileInfo]::new($component).LinkTarget) {
                        $linked = $true
                        break
                    }
                }
                if ($linked) {
                    $res.StatusCode = 403
                    Send-StatusMessage -Request $req -Response $res -Key 'status.api_forbidden_78342a09'
                    continue
                }
            }
            # --- REGION: Runtime allow-list
            # See https://yuruna.link/42185271-000d
            # A file under the runtime directory, through any mount, is served only
            # when it names one of these leaves: a denylist fails open.
            $runtimeRoot = [System.IO.Path]::GetFullPath($runtimeDir).TrimEnd([System.IO.Path]::DirectorySeparatorChar)
            $runtimeComparison = if ($IsLinux) { [System.StringComparison]::Ordinal } else { [System.StringComparison]::OrdinalIgnoreCase }
            if ($file.StartsWith($runtimeRoot + [System.IO.Path]::DirectorySeparatorChar, $runtimeComparison)) {
                $runtimeLeaf = [System.IO.Path]::GetRelativePath($runtimeRoot, $file) -replace '\\', '/'
                $runtimeServedLeaves = @(
                    'status.json', 'current-action.json', 'break-active.json', 'ipaddresses.txt',
                    'caching-proxy-service.txt', 'host-network.txt', 'host-network.json',
                    'host.registration.json', 'start-cycle.state.json', 'host-repair.state.json',
                    'runner.watchdog-kill.json', 'host-update.state.json', 'host-controller.state.json'
                )
                $runtimeServed = ($runtimeServedLeaves -ccontains $runtimeLeaf) -or
                    ($runtimeLeaf -cmatch '^runner-attempts/(index\.json|[A-Za-z0-9_-]+/(config-gate\.(json|log)|runner-fault\.json))$')
                if (-not $runtimeServed) {
                    $res.StatusCode = 403
                    Send-StatusMessage -Request $req -Response $res -Key 'status.api_forbidden_deny_list_1c7d1cfa'
                    continue
                }
            }
            # --- REGION: Served source allow-list
            # See https://yuruna.link/42185271-000d
            # The repository mount supplies source files (Test-ServedSourceFile).
            # The status directory contains only static pages and their assets.
            # Separate routes supply performance data and screen captures.
            $sourceServed = $null
            if (-not (Test-Path -LiteralPath $file -PathType Container)) {
                if ($path -like 'yuruna-repo/*') {
                    if ($relNorm -like 'data/work/project/*') {
                        $sourceServed = Test-ServedSourceFile -Root (Join-Path $repoRoot 'data/work/project') -Relative $relNorm.Substring('data/work/project/'.Length)
                    } elseif ($servedArtifacts -ccontains $relNorm) {
                        $sourceServed = $true
                    } else {
                        $sourceServed = Test-ServedSourceFile -Root $repoRoot -Relative $relNorm
                    }
                } elseif ($root -ceq $statusDir -and -not $file.StartsWith($runtimeRoot + [System.IO.Path]::DirectorySeparatorChar, $runtimeComparison)) {
                    if ($relNorm.Contains('/')) {
                        $sourceServed = $false
                    } else {
                        $statusFull = [System.IO.Path]::GetFullPath($statusDir).TrimEnd([System.IO.Path]::DirectorySeparatorChar)
                        $repoStatus = [System.IO.Path]::GetFullPath((Join-Path $repoRoot 'framework/runner/status')).TrimEnd([System.IO.Path]::DirectorySeparatorChar)
                        if ([string]::Equals($statusFull, $repoStatus, $runtimeComparison)) {
                            $sourceServed = Test-ServedSourceFile -Root $repoRoot -Relative ('framework/runner/status/' + $relNorm)
                        }
                    }
                }
                if ($sourceServed -eq $false) {
                    $res.StatusCode = 403
                    Send-StatusMessage -Request $req -Response $res -Key 'status.api_forbidden_not_served'
                    continue
                }
            } elseif ($root -ceq $statusDir) {
                # No other folder of the status root is listed: its names alone
                # say which keys and hand-off files a host holds.
                $res.StatusCode = 403
                Send-StatusMessage -Request $req -Response $res -Key 'status.api_forbidden_not_served'
                continue
            }
            if ($path -like 'yuruna-repo/*') {
                # Denylist: secrets, vault state, the .git directory.
                # Pattern-based so future credential / event-log files
                # in the same families are auto-protected.
                # The yuruna-project sequence files live elsewhere; this
                # only governs what ships out of the framework's repo.
                $denyExact = @(
                    'operate/test.config.yml',
                    'data',
                    '.git'
                )
                $denyLike = @(
                    '*.pfx',
                    '.git/*',
                    'config/current/*',
                    'config/previous/*',
                    'vault/*',
                    'operate/test.config.yml.*',
                    '*/vault.yml',
                    '*/vault.lock',
                    '*/transports.yml',
                    '*/yuruna-caching-proxy-service.yml',
                    'data/runtime/yuruna-caching-proxy-service.yml',
                    '*.events.log',
                    '*-password.txt'
                ) + $secretNameShapes
                # Under data/, only project files that Git lists are available.
                $denied = ($denyExact -contains $relNorm) -or
                    ($relNorm -like 'data/*' -and ($relNorm -cnotlike 'data/work/project/*' -or $sourceServed -ne $true))
                if (-not $denied) {
                    foreach ($pat in $denyLike) {
                        if ($relNorm -like $pat) { $denied = $true; break }
                    }
                }
                if ($denied) {
                    $res.StatusCode = 403
                    Send-StatusMessage -Request $req -Response $res -Key 'status.api_forbidden_deny_list_1c7d1cfa'
                    continue
                }
            }
            # See https://yuruna.link/42e5cdfd-0045
            if ($path -notlike 'yuruna-repo/*') {
                $denyLikeStatus = @(
                    '*/vault.yml',     'vault.yml',
                    '*/vault.lock',    'vault.lock',
                    '*/transports.yml','transports.yml',
                    '*/events.log',    'events.log',
                    'extension/*',
                    'ssh/yuruna_ed25519',
                    'ssh/*_ed25519',
                    '*/yuruna-caching-proxy-service.yml',
                    'yuruna-caching-proxy-service.yml',
                    '*-password.txt'
                ) + $secretNameShapes
                $denied = $false
                foreach ($pat in $denyLikeStatus) {
                    if ($relNorm -like $pat) { $denied = $true; break }
                }
                if ($denied) {
                    $res.StatusCode = 403
                    Send-StatusMessage -Request $req -Response $res -Key 'status.api_forbidden_deny_list_1c7d1cfa'
                    continue
                }
            }
            # --- REGION: Directory listing
            # See https://yuruna.link/42e5cdfd-0045
            if (Test-Path -LiteralPath $file -PathType Container) {
                if ($path -like 'yuruna-repo/*' -or $path -eq 'yuruna-repo' -or $path -eq 'yuruna-repo/' -or
                    $root -ceq $runtimeDir -or $relNorm -eq 'runtime' -or $relNorm -like 'runtime/*') {
                    $res.StatusCode = 403
                    Send-StatusMessage -Request $req -Response $res -Key 'status.api_forbidden_directory_listing_disabled_5d107f5b'
                    continue
                }
                $origLocal = $req.Url.LocalPath
                if (-not $origLocal.EndsWith('/')) {
                    # Without a trailing slash the browser resolves the
                    # listing's relative <a href> one segment too high,
                    # so a click on raw_001.png would request
                    # /log/raw_001.png instead of /log/<dir>/raw_001.png.
                    $res.StatusCode = 301
                    $res.Headers.Add('Location', $origLocal + '/')
                    $res.OutputStream.Close()
                    continue
                }
                $entries = @(Get-ChildItem -LiteralPath $file -Force -ErrorAction SilentlyContinue |
                    Sort-Object @{Expression = { -not $_.PSIsContainer }}, Name)
                # See https://yuruna.link/42e5cdfd-0045
                if ($path -eq 'log' -or $path -eq 'log/') {
                    # Backfill can read the pool archive directly. Its local-only
                    # listing must not occupy this listener checking NAS sentinels.
                    $archiveEntries = if ($req.QueryString['localOnly'] -eq 'true') { @() } else { @(Get-ArchivedCycleEntry) }
                    $localNames = @{}
                    foreach ($e in $entries) {
                        $localNames[$e.Name] = $true
                        # The archive names a cycle by its stable identity, so a
                        # local '<base>.aborted.<UTC>' or '<base>.incomplete' folder
                        # is the same cycle as an archived '<base>'.
                        $identity = ConvertTo-ArchiveRelativePath -Rel $e.Name
                        if ($identity) { $localNames[$identity] = $true }
                    }
                    $extra = [System.Collections.Generic.List[object]]::new()
                    foreach ($archived in $archiveEntries) {
                        if (-not $localNames.ContainsKey($archived.Name)) { $extra.Add($archived) }
                    }
                    if ($extra.Count -gt 0) {
                        $entries = @(@($entries) + @($extra) |
                            Sort-Object @{Expression = { -not $_.PSIsContainer }}, Name)
                    }
                }
                # See https://yuruna.link/42e5cdfd-0045
                $listingLocale = Resolve-PageLocale -AcceptLanguage $req.Headers['Accept-Language']
                $sb = [System.Text.StringBuilder]::new()
                # Paths and entry names are attacker-controlled text inside a
                # surrounding sentence/table. Strip injected UAX #9 controls,
                # then keep the real letters inside one FSI/PDI pair. The href
                # below remains independently percent-encoded from the raw name.
                $listingBidiControl = '[' + ([char]0x061c) + ([char]0x200e) + ([char]0x200f) +
                    ([char]0x202a) + '-' + ([char]0x202e) + ([char]0x2066) + '-' + ([char]0x2069) + ']'
                $listingIsolateStart = ([char]0x2068).ToString()
                $listingIsolateEnd = ([char]0x2069).ToString()
                $displayPath = ($origLocal -replace $listingBidiControl, '')
                if ($displayPath) { $displayPath = $listingIsolateStart + $displayPath + $listingIsolateEnd }
                $titleText = Format-CatalogMessage -Key 'status.directory_index_title' -Arguments @{ path = $displayPath } -Locale $listingLocale.Tag
                $captionText = Format-CatalogMessage -Key 'status.directory_contents_caption' -Arguments @{ path = $displayPath } -Locale $listingLocale.Tag
                $columnNameText = Format-CatalogMessage -Key 'status.directory_column_name' -Locale $listingLocale.Tag
                $columnSizeText = Format-CatalogMessage -Key 'status.directory_column_size' -Locale $listingLocale.Tag
                $columnModifiedText = Format-CatalogMessage -Key 'status.directory_column_modified_utc' -Locale $listingLocale.Tag
                $parentText = Format-CatalogMessage -Key 'status.directory_parent' -Locale $listingLocale.Tag
                $titleEnc = [System.Net.WebUtility]::HtmlEncode($titleText)
                $captionEnc = [System.Net.WebUtility]::HtmlEncode($captionText)
                $columnNameEnc = [System.Net.WebUtility]::HtmlEncode($columnNameText)
                $columnSizeEnc = [System.Net.WebUtility]::HtmlEncode($columnSizeText)
                $columnModifiedEnc = [System.Net.WebUtility]::HtmlEncode($columnModifiedText)
                $parentEnc = [System.Net.WebUtility]::HtmlEncode($parentText)
                $listingTagEnc = [System.Net.WebUtility]::HtmlEncode($listingLocale.Tag)
                $listingRequestedEnc = [System.Net.WebUtility]::HtmlEncode($listingLocale.RequestedTag)
                $listingDirectionEnc = [System.Net.WebUtility]::HtmlEncode($listingLocale.Direction)
                $listingSourceEnc = [System.Net.WebUtility]::HtmlEncode($listingLocale.Source)
                # See https://yuruna.link/42e5cdfd-0045
                [void]$sb.AppendLine('<!doctype html><html lang="' + $listingTagEnc + '" dir="' + $listingDirectionEnc + '" data-yuruna-requested-language="' + $listingRequestedEnc + '" data-yuruna-locale-source="' + $listingSourceEnc + '"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover"><title>' + $titleEnc + '</title><link rel="stylesheet" href="/yuruna.common.css"><style>body{margin:1.5em}h1{font-size:1.1em}h1,caption{overflow-wrap:anywhere}table{border-collapse:collapse}td,th{padding:0.2em 1em;border-bottom:1px solid var(--border);font-family:var(--font-mono);text-align:left}th{background:var(--bg-hover)}caption{text-align:left;padding:0.2em 1em 0.6em;font-family:var(--font-mono)}.scroller{overflow-x:auto}</style></head><body>')
                [void]$sb.AppendLine('<main>')
                [void]$sb.AppendLine("<h1>$titleEnc</h1>")
                # See https://yuruna.link/42e5cdfd-0045
                [void]$sb.AppendLine('<div class="scroller">')
                [void]$sb.AppendLine('<table><caption>' + $captionEnc + '</caption><thead><tr><th scope="col">' + $columnNameEnc + '</th><th scope="col">' + $columnSizeEnc + '</th><th scope="col">' + $columnModifiedEnc + '</th></tr></thead><tbody>')
                if ($origLocal -ne '/') {
                    # "../" is the entire accessible name of the only link out of a
                    # directory. The visible text stays so a speech-input user can
                    # still say what they see; the appended words are what a screen
                    # reader announces.
                    [void]$sb.AppendLine('<tr><td><a href="../">../<span class="sr-only"> ' + $parentEnc + '</span></a></td><td></td><td></td></tr>')
                }
                foreach ($e in $entries) {
                    $displayName = ([string]$e.Name -replace $listingBidiControl, '')
                    if ($displayName) { $displayName = $listingIsolateStart + $displayName + $listingIsolateEnd }
                    $nameEnc = [System.Net.WebUtility]::HtmlEncode($displayName)
                    $hrefEnc = [Uri]::EscapeDataString($e.Name)
                    # A round-trip timestamp is a machine format on a page with no
                    # machine consumers. The readable form is the text; the exact
                    # value rides in the datetime attribute for anything that does
                    # come to parse it.
                    $mtimeIso = $e.LastWriteTimeUtc.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
                    $mtime = '<time datetime="' + $mtimeIso + '">' + $e.LastWriteTimeUtc.ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture) + '</time>'
                    if ($e.PSIsContainer) {
                        [void]$sb.Append('<tr><td><a href="').Append($hrefEnc).Append('/">').Append($nameEnc).Append('/</a></td><td></td><td>').Append($mtime).AppendLine('</td></tr>')
                    } else {
                        # Exact bytes stay reachable in the title; the cell shows the
                        # magnitude, which is what a listing is read for.
                        $len = [long]$e.Length
                        if ($len -lt 1024) {
                            $sizeKey = 'status.file_size_bytes'
                            $sizeValue = Format-CatalogNumber -Value $len -Locale $listingLocale.Tag -Decimals 0
                        } elseif ($len -lt 1048576) {
                            $sizeKey = 'status.file_size_kilobytes'
                            $sizeValue = Format-CatalogNumber -Value ($len / 1024) -Locale $listingLocale.Tag -Decimals 1
                        } elseif ($len -lt 1073741824) {
                            $sizeKey = 'status.file_size_megabytes'
                            $sizeValue = Format-CatalogNumber -Value ($len / 1048576) -Locale $listingLocale.Tag -Decimals 1
                        } else {
                            $sizeKey = 'status.file_size_gigabytes'
                            $sizeValue = Format-CatalogNumber -Value ($len / 1073741824) -Locale $listingLocale.Tag -Decimals 1
                        }
                        $sizeText = Format-CatalogMessage -Key $sizeKey -Arguments @{ size = $sizeValue } -Locale $listingLocale.Tag
                        $sizeTextEnc = [System.Net.WebUtility]::HtmlEncode($sizeText)
                        $exactSizeValue = Format-CatalogNumber -Value $len -Locale $listingLocale.Tag -Decimals 0
                        $exactSizeText = Format-CatalogMessage -Key 'status.file_size_bytes' -Arguments @{ size = $exactSizeValue } -Locale $listingLocale.Tag
                        $exactSizeTextEnc = [System.Net.WebUtility]::HtmlEncode($exactSizeText)
                        [void]$sb.Append('<tr><td><a href="').Append($hrefEnc).Append('">').Append($nameEnc).Append('</a></td><td data-bytes="').Append($len).Append('" title="').Append($exactSizeTextEnc).Append('">').Append($sizeTextEnc).Append('</td><td>').Append($mtime).AppendLine('</td></tr>')
                    }
                }
                [void]$sb.AppendLine('</tbody></table>')
                [void]$sb.AppendLine('</div>')
                [void]$sb.AppendLine('</main></body></html>')
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($sb.ToString())
                $res.ContentType = 'text/html; charset=utf-8'
                $res.Headers.Add('Cache-Control', 'no-store, no-cache, must-revalidate')
                if (-not (Set-LocalizedRepresentationValidator -Request $req -Response $res `
                        -Bytes $bytes -Locale $listingLocale)) {
                    $res.OutputStream.Close()
                    continue
                }
                $res.ContentLength64 = $bytes.Length
                if ($req.HttpMethod -ne 'HEAD') { $res.OutputStream.Write($bytes, 0, $bytes.Length) }
                $res.OutputStream.Close()
                continue
            }
            if ($immutableLocaleCatalog -or (Test-Path -LiteralPath $file -PathType Leaf)) {
                $ext = [System.IO.Path]::GetExtension($file)
                $res.ContentType = switch ($ext) {
                    '.html' { 'text/html; charset=utf-8' }
                    '.json' { 'application/json; charset=utf-8' }
                    '.css'  { 'text/css; charset=utf-8' }
                    '.js'   { 'application/javascript; charset=utf-8' }
                    '.txt'  { 'text/plain; charset=utf-8' }
                    '.png'  { 'image/png' }
                    '.sh'   { 'text/x-shellscript; charset=utf-8' }
                    '.ps1'  { 'text/plain; charset=utf-8' }
                    '.psm1' { 'text/plain; charset=utf-8' }
                    '.yml'  { 'text/yaml; charset=utf-8' }
                    '.yaml' { 'text/yaml; charset=utf-8' }
                    '.md'   { 'text/markdown; charset=utf-8' }
                    default { 'application/octet-stream' }
                }
                $assetBytes = $null
                # See https://yuruna.link/42e5cdfd-0045
                if ($immutableLocaleCatalog) {
                    if (-not (Set-ImmutableAssetValidator -Request $req -Response $res `
                            -Asset $immutableLocaleCatalog)) {
                        $res.OutputStream.Close()
                        continue
                    }
                } elseif ($ext -eq '.html') {
                    $res.Headers.Add('Cache-Control', 'public, max-age=60, must-revalidate')
                    $res.Headers.Add('Last-Modified', ([System.IO.File]::GetLastWriteTimeUtc($file).ToString('R')))
                } elseif ($ext -in '.css','.js') {
                    # The page code changes only with a deployment and is most of
                    # what a view pulls, so a browser revalidates it on every load
                    # and an unchanged copy is answered with 304 instead of being
                    # sent again.
                    $res.Headers.Add('Cache-Control', 'no-cache')
                    $assetBytes = [System.IO.File]::ReadAllBytes($file)
                    $assetETag = Get-RepresentationETag -Bytes $assetBytes
                    $res.Headers.Set('ETag', $assetETag)
                    if (Test-RepresentationETagMatch -Header $req.Headers['If-None-Match'] -ETag $assetETag) {
                        $res.StatusCode = 304
                        $res.OutputStream.Close()
                        continue
                    }
                } elseif ($ext -in '.json','.txt','.sh','.ps1','.psm1','.yml','.yaml','.md') {
                    $res.Headers.Add('Cache-Control', 'no-store, no-cache, must-revalidate')
                    $res.Headers.Add('Pragma', 'no-cache')
                    $res.Headers.Add('Expires', '0')
                }
                $fileLength = if ($immutableLocaleCatalog) {
                    [long]$immutableLocaleCatalog.Bytes.Length
                } else {
                    [long]([System.IO.FileInfo]::new($file).Length)
                }
                if ($fileLength -gt 50MB) {
                    $errorLocale = Resolve-PageLocale -AcceptLanguage $req.Headers['Accept-Language']
                    $errorResponse = Set-StatusErrorRepresentation -Request $req -Response $res -StatusCode 413 -Key 'status.error_file_too_large' -Locale $errorLocale
                    if ($errorResponse.ShouldWrite -and $req.HttpMethod -ne 'HEAD') {
                        $res.OutputStream.Write($errorResponse.Bytes, 0, $errorResponse.Bytes.Length)
                    }
                    $res.OutputStream.Close()
                    continue
                }
                # --- REGION: Serve captured asset bytes
                # See https://yuruna.link/42e220c4-001c
                # Assign per branch to preserve empty byte arrays.
                if ($immutableLocaleCatalog) {
                    $bytes = [byte[]]$immutableLocaleCatalog.Bytes
                } elseif ($null -ne $assetBytes) {
                    # The bytes the ETag above was computed from.
                    $bytes = $assetBytes
                } else {
                    $bytes = [System.IO.File]::ReadAllBytes($file)
                }
                if ($ext -eq '.html') {
                    # See https://yuruna.link/42e5cdfd-0045
                    $locale = Resolve-PageLocale -AcceptLanguage $req.Headers['Accept-Language']
                    $html = [System.Text.Encoding]::UTF8.GetString($bytes)
                    $html = ConvertTo-LocalizedPageHtml -Html $html -Locale $locale
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes($html)
                    if (-not (Set-LocalizedRepresentationValidator -Request $req -Response $res `
                            -Bytes $bytes -Locale $locale)) {
                        $res.OutputStream.Close()
                        continue
                    }
                }
                $res.ContentLength64 = $bytes.Length
                # HEAD returns the headers (incl. Content-Length) but no body:
                # skip the read+write so a large file isn't loaded only to be
                # discarded, and the managed HttpListener (Linux/macOS) doesn't
                # emit an unexpected body on a HEAD response.
                if ($req.HttpMethod -ne 'HEAD') { $res.OutputStream.Write($bytes, 0, $bytes.Length) }
            } else {
                $errorLocale = Resolve-PageLocale -AcceptLanguage $req.Headers['Accept-Language']
                $errorResponse = Set-StatusErrorRepresentation -Request $req -Response $res -StatusCode 404 -Key 'status.error_not_found' -Locale $errorLocale
                if ($errorResponse.ShouldWrite -and $req.HttpMethod -ne 'HEAD') {
                    $res.OutputStream.Write($errorResponse.Bytes, 0, $errorResponse.Bytes.Length)
                }
                # See https://yuruna.link/42e5cdfd-0045
                if ($path -like 'yuruna-repo/*') {
                    Write-ServerErr "yuruna-repo 404: path=$path resolved=$file"
                }
            }
            $res.OutputStream.Close()
        } catch {
            # See https://yuruna.link/42e5cdfd-0045
            Write-ServerErr "handler error: path=$path $($_.Exception.GetType().FullName): $($_.Exception.Message)"
            try { $ctx.Response.Abort() } catch { Write-Debug $_ }
        }
      } catch {
        # Log iteration failures and clear the accept task so the next pass
        # can retry while the listener remains active.
        Write-ServerErr "iteration error: $($_.Exception.GetType().FullName): $($_.Exception.Message)"
        $contextTask = $null
        Start-Sleep -Milliseconds 200
      }
    }
} catch {
    Write-ServerErr "fatal: $($_.Exception.GetType().FullName): $($_.Exception.Message)"
    throw
} finally {
    $listener.Stop()
    try { Step-ArchiveMountRelease -Force } catch { Write-ServerErr "archive mount release: $($_.Exception.Message)" }
}
