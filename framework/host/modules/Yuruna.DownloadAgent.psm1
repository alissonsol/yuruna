<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4221a024-d615-4d3e-9f0b-4a285f85b611
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna download agent image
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

# See https://yuruna.link/42e5cdfd-000e

# The resumable download engine every image path shares. A driver has already
# imported it globally; a caller that imported only this module still gets it.
if (-not (Get-Command -Name Invoke-YurunaResumableDownload -ErrorAction SilentlyContinue) -or
    -not (Get-Command -Name Write-YurunaImageProgress -ErrorAction SilentlyContinue)) {
    Import-Module (Join-Path $PSScriptRoot 'Yuruna.HostDownload.psm1') -DisableNameChecking
}

# The service VM name the local-VM rung of the ladder asks the driver about, and
# the extension area slug the pool rung asks the aggregator about.
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
$script:DownloadAgentVMName = 'yuruna-download-agent-service'
$script:DownloadAgentArea   = 'download-agent-service'

# Operator pin, spelled the way Get-ExtensionHostAddress derives it from an area.
$script:DownloadAgentPinVariable = 'YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE'

# The pool-aggregator-service listen port (its systemd unit and manifest agree
# on 9400); the aggregator rides inside the caching-proxy-service VM.
$script:AggregatorPort = 9400

# Every candidate is proved with a /healthz probe before it is accepted, on a
# budget short enough that three dead rungs cannot delay a cycle noticeably.
$script:HealthTimeoutSeconds = 2

# Per-request budget for the small JSON calls. Bytes are streamed separately and
# are NOT bounded by this.
$script:ApiTimeoutSeconds = 30

# Poll pacing while ensure answers "downloading": start responsive, back off so a
# multi-hour cold ISO does not produce thousands of requests.
$script:PollInitialSeconds = 2
$script:PollMaxSeconds     = 30

# Attempts one artifact fetch may consume. A resume costs a Range request, not a
# restart, so a small bound still covers a stream that breaks repeatedly -- while
# keeping a server that hands back nothing from looping forever.
$script:MaxFetchAttempt = 5

# Memoized discovery result. '' is a real answer (no agent), so the "have we
# looked" flag is separate from the value.
$script:EndpointResolved = $false
$script:EndpointValue    = ''

# The framework/host/ directory names, which are what the pool tree is keyed by. Anything
# else is a caller mistake the agent would 400, so it is refused here instead of
# on the wire.
$script:KnownHostPlatform = @('windows.hyper-v', 'ubuntu.kvm', 'macos.utm')

# --- REGION: Endpoint URL helpers
# --- REGION: Format-DownloadAgentUrlHost
function Format-DownloadAgentUrlHost {
    <#
    .SYNOPSIS
        Bracket an IPv6 literal so a URL authority parses; pass anything else
        through unchanged.
    .DESCRIPTION
        Local rather than borrowed from Yuruna.Common on purpose: this module
        imports nothing, so it cannot evict a driver's command-table entry.
    .PARAMETER Address
        Bare address or hostname.
    .OUTPUTS
        [string]
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string]$Address)
    $value = ([string]$Address).Trim()
    if ($value -eq '') { return '' }
    if ($value.StartsWith('[')) { return $value }
    $parsed = $null
    if ([System.Net.IPAddress]::TryParse($value, [ref]$parsed) -and
        $parsed.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) {
        return "[$value]"
    }
    return $value
}

function ConvertTo-DownloadAgentBaseUrl {
    <#
    .SYNOPSIS
        Normalize an advertised address into a scheme://authority base URL, or ''
        when it cannot become one.
    .DESCRIPTION
        The three rungs of the ladder hand back three shapes: an operator pin
        may be a bare IP or a full URL, the driver's Get-VMIP answers a bare IP,
        and the pool advertises a base URL verbatim -- the only one that carries
        a non-default port (a UTM Shared-NAT Mac publishes :8082). Everything
        collapses here so the rest of the module composes paths onto one shape.

        An address carrying quotes or whitespace is dropped rather than
        composed: it cannot be a URL authority, and gluing it into one would
        produce a request against something nobody advertised.
    .PARAMETER Address
        Bare address, host:port, or an http(s) URL.
    .OUTPUTS
        [string] base URL with no trailing slash, or ''.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string]$Address)

    $value = ([string]$Address).Trim()
    if ($value -eq '') { return '' }
    if ($value -match "['`"\s]") {
        Write-Verbose "ConvertTo-DownloadAgentBaseUrl: dropping '$value' -- an address carrying quotes or whitespace cannot be a URL authority."
        return ''
    }
    if ($value -notmatch '^[A-Za-z][A-Za-z0-9+.-]*://') {
        $value = 'http://' + (Format-DownloadAgentUrlHost -Address $value)
    }
    $uri = $null
    if (-not [System.Uri]::TryCreate($value, [System.UriKind]::Absolute, [ref]$uri)) {
        Write-Verbose "ConvertTo-DownloadAgentBaseUrl: '$Address' does not parse as an absolute URL."
        return ''
    }
    if ($uri.Scheme -ne 'http' -and $uri.Scheme -ne 'https') {
        Write-Verbose "ConvertTo-DownloadAgentBaseUrl: scheme '$($uri.Scheme)' is not http(s)."
        return ''
    }
    if ([string]::IsNullOrWhiteSpace($uri.Authority)) { return '' }
    return "$($uri.Scheme)://$($uri.Authority)"
}

function ConvertTo-DownloadAgentPlatformKey {
    <#
    .SYNOPSIS
        Normalize a host platform to the framework/host/ directory name the pool tree uses, or
        '' when it is not one of the three.
    .DESCRIPTION
        Get-HostPlatform answers the 'host.'-prefixed form ('host.ubuntu.kvm') while
        the pool is keyed by the directory name ('ubuntu.kvm'), and a caller may
        hand over either. Stripping defensively here keeps every call site from
        having to remember which vocabulary it holds.
    .PARAMETER HostPlatform
        'ubuntu.kvm' or 'host.ubuntu.kvm', either case.
    .OUTPUTS
        [string]
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string]$HostPlatform)
    $value = ([string]$HostPlatform).Trim()
    if ($value -match '^(?i)host\.') { $value = $value.Substring(5) }
    $value = $value.ToLowerInvariant()
    if ($script:KnownHostPlatform -notcontains $value) {
        Write-Verbose "ConvertTo-DownloadAgentPlatformKey: '$HostPlatform' is not one of $($script:KnownHostPlatform -join ', ')."
        return ''
    }
    return $value
}

# --- REGION: Agent discovery
# --- REGION: Test-DownloadAgentHealth
function Test-DownloadAgentHealth {
    <#
    .SYNOPSIS
        $true when $BaseUrl/healthz answers 200 inside the probe budget.
    .DESCRIPTION
        Every rung of the discovery ladder is a HINT -- an operator pin that
        outlived its VM, a driver lookup that returned a lease-recycled address,
        a pool record for a service that has since stopped. The probe is what
        turns a hint into an endpoint, so a wrong answer costs one bounded
        request instead of a cycle's worth of timeouts.
    .PARAMETER BaseUrl
        Normalized scheme://authority base URL.
    .PARAMETER TimeoutSeconds
        Probe budget.
    .OUTPUTS
        [bool]
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowEmptyString()][string]$BaseUrl,
        [int]$TimeoutSeconds = 2
    )
    if ([string]::IsNullOrWhiteSpace($BaseUrl)) { return $false }
    try {
        $response = Invoke-WebRequest -Uri "$BaseUrl/healthz" -Method Get `
            -TimeoutSec ([Math]::Max(1, $TimeoutSeconds)) -SkipCertificateCheck -SkipHttpErrorCheck -ErrorAction Stop
        if ([int]$response.StatusCode -eq 200) { return $true }
        Write-Verbose "Test-DownloadAgentHealth: $BaseUrl/healthz answered HTTP $([int]$response.StatusCode)."
        return $false
    } catch {
        Write-Verbose "Test-DownloadAgentHealth: $BaseUrl/healthz failed: $($_.Exception.Message)"
        return $false
    }
}

function Get-DownloadAgentPoolAddress {
    <#
    .SYNOPSIS
        The base URL the pool advertises for the download-agent-service area, or
        ''.
    .DESCRIPTION
        Reads the aggregator's extension-host record -- the same record that
        fills the dashboard's Extension hosts panel. The advertised 'target' is
        preferred over the bare 'host' because the target is the only one that
        carries a published port, and a Shared-NAT Mac is reachable only through
        the forward its marker published.

        https first, http second: a provisioned proxy mints the aggregator's TLS
        leaf in cloud-init, but an older plain-HTTP aggregator must still be
        askable. The leaf is signed by the proxy's own CA, which a harness host
        has no trust-store entry for, so verification is skipped -- the payload
        is LAN service coordinates and the answer is proved by /healthz anyway.
    .PARAMETER CacheHost
        Caching-proxy-service address; the aggregator lives in that VM.
    .PARAMETER TimeoutSeconds
        Per-request budget.
    .OUTPUTS
        [string]
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowEmptyString()][string]$CacheHost,
        [int]$TimeoutSeconds = 5
    )
    $urlHost = Format-DownloadAgentUrlHost -Address $CacheHost
    if ($urlHost -eq '') { return '' }
    $query = "/api/v1/extension-hosts?area=$([uri]::EscapeDataString($script:DownloadAgentArea))"
    foreach ($scheme in @('https', 'http')) {
        $uri = "${scheme}://${urlHost}:$($script:AggregatorPort)$query"
        try {
            $response = Invoke-WebRequest -Uri $uri -Method Get -TimeoutSec $TimeoutSeconds `
                -SkipCertificateCheck -SkipHttpErrorCheck -ErrorAction Stop
            if ([int]$response.StatusCode -ne 200) {
                # 404 is the documented "no live host for this area" answer, not
                # a transport failure -- and an aggregator too old to know the
                # route answers the Go mux's own 404. Both mean the same thing
                # here, so neither is worth branching on.
                Write-Verbose "Get-DownloadAgentPoolAddress: $uri answered HTTP $([int]$response.StatusCode)."
                continue
            }
            $entry = $response.Content | ConvertFrom-Json
            $advertised = [string]$entry.target
            if ([string]::IsNullOrWhiteSpace($advertised)) { $advertised = [string]$entry.host }
            if (-not [string]::IsNullOrWhiteSpace($advertised)) { return $advertised.Trim() }
            Write-Verbose "Get-DownloadAgentPoolAddress: $uri answered with no address."
        } catch {
            Write-Verbose "Get-DownloadAgentPoolAddress: $uri failed: $($_.Exception.Message)"
        }
    }
    return ''
}

function Get-DownloadAgentEndpointCandidate {
    <#
    .SYNOPSIS
        The discovery ladder's candidates, nearest first, as
        @{ BaseUrl; Source } records.
    .DESCRIPTION
        Split out from Resolve-DownloadAgentEndpoint so the ORDER (an operator
        pin beats a local VM beats the pool) stays separate from the probing,
        and so a rung that fails is one skipped candidate rather than a failed
        resolution.
    .OUTPUTS
        [hashtable[]]
    #>
    [CmdletBinding()]
    [OutputType([hashtable[]])]
    param()

    $candidate = [System.Collections.Generic.List[hashtable]]::new()

    # 1. Operator pin. Always first: it is the escape hatch for a lab whose
    #    discovery is wrong, and discovery must never win over it.
    $pinned = [System.Environment]::GetEnvironmentVariable($script:DownloadAgentPinVariable)
    if (-not [string]::IsNullOrWhiteSpace($pinned)) {
        [void]$candidate.Add(@{ Address = $pinned; Source = "`$env:$($script:DownloadAgentPinVariable)" })
    }

    # 2. An agent VM on this host. Get-VMIP arrives with the host driver, and a
    #    Initialize-GuestImage script has one loaded -- but a bare caller may not, which is
    #    a missing rung, not an error.
    if (Get-Command -Name Get-VMIP -ErrorAction SilentlyContinue) {
        $vmName = $script:DownloadAgentVMName
        # A full harness checkout can resolve the deployed VM from its marker.
        # Host-only callers still have the conventional standalone name.
        try {
            $resolveVMName = Get-Command -Name Get-ExtensionServiceLocalVMName -ErrorAction SilentlyContinue
            if (-not $resolveVMName) {
                $modulePath = Join-Path $PSScriptRoot '../../runner/modules/Test.ExtensionService.psm1'
                if (Test-Path -LiteralPath $modulePath -PathType Leaf) {
                    $extensionModule = Import-Module -Name $modulePath -Scope Local -PassThru -DisableNameChecking -ErrorAction Stop
                    $resolveVMName = $extensionModule.ExportedFunctions['Get-ExtensionServiceLocalVMName']
                }
            }
            if ($resolveVMName) { $vmName = & $resolveVMName -Area $script:DownloadAgentArea }
        } catch {
            Write-Verbose "Get-DownloadAgentEndpointCandidate: local service marker lookup failed: $($_.Exception.Message)"
        }

        try {
            $vmIP = [string](Get-VMIP -VMName $vmName)
            if (-not [string]::IsNullOrWhiteSpace($vmIP)) {
                [void]$candidate.Add(@{ Address = $vmIP; Source = "VM '$vmName' on this host" })
            }
        } catch {
            Write-Verbose "Get-DownloadAgentEndpointCandidate: Get-VMIP '$vmName' failed: $($_.Exception.Message)"
        }
    } else {
        Write-Verbose "Get-DownloadAgentEndpointCandidate: no Get-VMIP in scope; skipping the local-VM rung."
    }

    # 3. The pool's record, reached through the caching proxy that hosts the
    #    aggregator. The driver's Resolve-CacheHostIP probes its claims before
    #    answering; the env var is the claim a host with no driver still has.
    $cacheHost = ''
    if (Get-Command -Name Resolve-CacheHostIP -ErrorAction SilentlyContinue) {
        try { $cacheHost = [string](Resolve-CacheHostIP) }
        catch { Write-Verbose "Get-DownloadAgentEndpointCandidate: Resolve-CacheHostIP failed: $($_.Exception.Message)" }
    }
    if ([string]::IsNullOrWhiteSpace($cacheHost)) {
        $cacheHost = [string][System.Environment]::GetEnvironmentVariable('YURUNA_CACHING_PROXY_SERVICE_IP')
    }
    if (-not [string]::IsNullOrWhiteSpace($cacheHost)) {
        $advertised = Get-DownloadAgentPoolAddress -CacheHost $cacheHost.Trim()
        if (-not [string]::IsNullOrWhiteSpace($advertised)) {
            [void]$candidate.Add(@{ Address = $advertised; Source = "the pool (aggregator at $($cacheHost.Trim()))" })
        }
    } else {
        Write-Verbose 'Get-DownloadAgentEndpointCandidate: no caching proxy address known, so no aggregator to ask.'
    }

    $normalized = [System.Collections.Generic.List[hashtable]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $candidate) {
        $baseUrl = ConvertTo-DownloadAgentBaseUrl -Address ([string]$entry.Address)
        if ($baseUrl -eq '') { continue }
        if (-not $seen.Add($baseUrl)) { continue }
        [void]$normalized.Add(@{ BaseUrl = $baseUrl; Source = [string]$entry.Source })
    }
    return [hashtable[]]$normalized.ToArray()
}

function Resolve-DownloadAgentEndpoint {
    <#
    .SYNOPSIS
        Base URL of a healthy download agent, or '' when there is none.
    .DESCRIPTION
        The discovery ladder, nearest first:

          1. $env:YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE -- the operator pin;
          2. an agent VM on this host, via the driver's Get-VMIP (feature-detected,
             because a caller outside a cycle may have loaded no driver);
          3. the pool's own record, read from the aggregator inside the
             cache VM.

        Every candidate is /healthz-probed before it is accepted, so an address
        that outlived its service is discarded rather than believed. Every
        failure shape -- no pin, no driver, no proxy, no aggregator, an
        aggregator that 404s, a probe that times out -- collapses to '', and
        nothing here throws: the caller's fallback is the origin path, and a
        broken agent must not be able to fail a cycle.

        The answer is memoized for the process. A Save-YurunaVMImage run asks once per
        family and would otherwise re-walk the whole ladder for each; -Refresh
        re-resolves for the rare caller that started an agent mid-process.
    .PARAMETER Refresh
        Re-run the ladder instead of answering from the memo.
    .OUTPUTS
        [string] base URL such as 'http://10.0.0.9' (or 'http://10.0.0.9:8082'
        where the marker published a forwarded port), or ''.
    .EXAMPLE
        $agent = Resolve-DownloadAgentEndpoint
        if ($agent) { ... }
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([switch]$Refresh)

    if (-not $Refresh -and $script:EndpointResolved) { return $script:EndpointValue }

    $script:EndpointResolved = $true
    $script:EndpointValue    = ''
    try {
        foreach ($entry in (Get-DownloadAgentEndpointCandidate)) {
            if (Test-DownloadAgentHealth -BaseUrl $entry.BaseUrl -TimeoutSeconds $script:HealthTimeoutSeconds) {
                Write-Verbose "Resolve-DownloadAgentEndpoint: $($entry.BaseUrl) (from $($entry.Source)) answered /healthz."
                $script:EndpointValue = $entry.BaseUrl
                break
            }
            Write-Verbose "Resolve-DownloadAgentEndpoint: discarding $($entry.BaseUrl) (from $($entry.Source)) -- no healthy agent there."
        }
    } catch {
        # Deliberately total. Anything unforeseen in the ladder -- a driver
        # command that throws in a shape the rung did not expect, a malformed
        # aggregator payload -- means "no agent", which is a supported state.
        Write-Verbose "Resolve-DownloadAgentEndpoint: discovery failed: $($_.Exception.Message)"
        $script:EndpointValue = ''
    }
    return $script:EndpointValue
}

# --- REGION: Artifact transfer
# --- REGION: Get-DownloadAgentImageUri
function Get-DownloadAgentImageUri {
    <#
    .SYNOPSIS
        Compose an image-route URL for one identity.
    .PARAMETER BaseUrl
        Normalized agent base URL.
    .PARAMETER HostPlatform
        Pool host platform, already normalized to the framework/host/ directory name.
    .PARAMETER ImageKey
        Pool image key.
    .PARAMETER Arch
        'amd64' or 'arm64'.
    .PARAMETER Variant
        'stable' or 'daily'.
    .PARAMETER Suffix
        Route suffix appended after the identity, e.g. '/ensure'.
    .OUTPUTS
        [string]
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$BaseUrl,
        [Parameter(Mandatory)][string]$HostPlatform,
        [Parameter(Mandatory)][string]$ImageKey,
        [Parameter(Mandatory)][string]$Arch,
        [Parameter(Mandatory)][string]$Variant,
        [AllowEmptyString()][string]$Suffix = ''
    )
    $path = "/api/v1/images/$([uri]::EscapeDataString($HostPlatform))/$([uri]::EscapeDataString($ImageKey))$Suffix"
    return "$($BaseUrl.TrimEnd('/'))$path" +
        "?arch=$([uri]::EscapeDataString($Arch))&variant=$([uri]::EscapeDataString($Variant))"
}

function Invoke-DownloadAgentEnsure {
    <#
    .SYNOPSIS
        One ensure POST. Returns @{ Status; Body } with Body possibly $null.
    .DESCRIPTION
        The fingerprint body is what the agent compares against its current
        pointer, and it deliberately carries no hash: hashing a multi-GB local
        artifact just to ask a question would cost more than the download the
        question avoids. The agent's fallback comparison is exactly filename +
        byte count, which the host's 4-line sentinel supplies for free.
    .PARAMETER Uri
        Fully composed ensure URL.
    .PARAMETER LocalFilename
        Upstream filename the host already holds, or ''.
    .PARAMETER LocalByteCount
        Byte count the host already holds, or 0.
    .PARAMETER LocalSha256
        Hash the host already holds, or '' when it has none.
    .OUTPUTS
        [hashtable]
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$Uri,
        [AllowEmptyString()][string]$LocalFilename = '',
        [int64]$LocalByteCount = 0,
        [AllowEmptyString()][string]$LocalSha256 = '',
        [int]$TimeoutSeconds = $script:ApiTimeoutSeconds
    )
    $body = @{
        filename  = [string]$LocalFilename
        byteCount = [int64]$LocalByteCount
        sha256    = [string]$LocalSha256
    } | ConvertTo-Json -Compress
    try {
        $response = Invoke-WebRequest -Uri $Uri -Method Post -Body $body -ContentType 'application/json' `
            -TimeoutSec $TimeoutSeconds -SkipCertificateCheck -SkipHttpErrorCheck -ErrorAction Stop
        $parsed = $null
        try { $parsed = $response.Content | ConvertFrom-Json }
        catch { Write-Verbose "Invoke-DownloadAgentEnsure: $Uri answered unparseable JSON: $($_.Exception.Message)" }
        return @{ Status = [int]$response.StatusCode; Body = $parsed; Error = '' }
    } catch {
        return @{ Status = 0; Body = $null; Error = $_.Exception.Message }
    }
}

function Save-DownloadAgentArtifact {
    <#
    .SYNOPSIS
        Stream one generation to $OutFile on the resumable download engine,
        resuming with Range instead of restarting when a transfer comes up
        short.
    .DESCRIPTION
        A multi-GB artifact that stops at 90% must not be re-fetched from zero:
        the byte route is http.ServeContent, so it honors Range and a resumed
        attempt costs only the remainder. An exception mid-body and a body that
        simply ended early (a proxy that truncated, a peer that stopped
        relaying) are treated the same, because to the file on disk they ARE the
        same: both leave a short file, answered by asking for the rest. The
        artifact is content-named, so the bytes behind one URI never change and
        a transfer resumes without a validator, in this call or a later one.

        Attempts are bounded so a server that hands back nothing cannot loop
        forever, and the wall-clock deadline is honored between attempts so the
        caller's budget still means something.
    .PARAMETER Uri
        Fully composed byte-route URL.
    .PARAMETER OutFile
        Staging path to write.
    .PARAMETER ExpectedByteCount
        Size the agent's metadata reports, or 0 when unknown.
    .PARAMETER Deadline
        UTC wall-clock deadline for the whole fetch.
    .OUTPUTS
        [hashtable] @{ Ok; ByteCount; Error }
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][string]$OutFile,
        [int64]$ExpectedByteCount = 0,
        [datetime]$Deadline = [datetime]::MaxValue,
        [ValidateRange(1, 3600)][int]$IdleTimeoutSeconds = 60
    )
    Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue
    try {
        $written = Invoke-YurunaResumableDownload -Uri $Uri -OutFile $OutFile -ExpectedByteCount $ExpectedByteCount -AssumeImmutable `
            -Deadline $Deadline -IdleTimeoutSeconds $IdleTimeoutSeconds -MaxAttempt $script:MaxFetchAttempt `
            -Activity (Format-YurunaOperatorMessage -Key 'host.operator_90cb61bda0fc16e4' -Arguments @{ uri = "$Uri" })
    } catch {
        $partial = "$OutFile.partial"
        $staged = if (Test-Path -LiteralPath $partial) { (Get-Item -LiteralPath $partial).Length } else { 0L }
        return @{ Ok = $false; ByteCount = $staged; Error = $_.Exception.Message }
    }
    if ($written -le 0) {
        Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue
        return @{ Ok = $false; ByteCount = 0; Error = 'the agent served no bytes' }
    }
    return @{ Ok = $true; ByteCount = $written; Error = '' }
}

function Test-DownloadAgentArtifactShape {
    <#
    .SYNOPSIS
        Does the artifact the agent named have the shape the caller can stage?
    .DESCRIPTION
        A Initialize-GuestImage script stages agent bytes under a fixed local name and then
        unpacks or converts them by that name, so the upstream filename is the
        only thing between an agent that resolved the wrong publisher platform
        and a corrupt base image. Amazon Linux 2023 is the case that bites: the
        publisher's `hyperv` platform is x86-64 only, so an ARM64 Hyper-V host
        takes the ARM64 qcow2 and converts it, and bytes answered from the
        x86-64 .vhdx.zip instead would reach a qcow2 converter.

        The check is worth its own gate rather than folding into the SHA-256
        comparison that follows: the hash proves the agent served the artifact
        it described, not that the artifact it described is the one asked for.

        An empty pattern means the caller states no expectation and everything
        passes, so the check stays opt-in per family.
    .PARAMETER Filename
        Upstream filename the agent published for the artifact.
    .PARAMETER Pattern
        Regex the filename must match, or '' to accept anything.
    .OUTPUTS
        [bool]
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowEmptyString()][string]$Filename,
        [AllowEmptyString()][string]$Pattern
    )
    if ([string]::IsNullOrWhiteSpace($Pattern)) { return $true }
    # An agent that publishes no filename cannot be checked, and an unverifiable
    # artifact is not worth taking when the origin path is right there.
    if ([string]::IsNullOrWhiteSpace($Filename)) { return $false }
    return ($Filename -match $Pattern)
}

# --- REGION: Image request protocol
# --- REGION: Get-DownloadAgentImageMetadata
function Get-DownloadAgentImageMetadata {
    <#
    .SYNOPSIS
        The agent's catalog entry for one image identity, or $null.
    .DESCRIPTION
        A plain read of GET /api/v1/images/{hostPlatform}/{imageKey}. $null covers
        every "no answer" shape -- the agent knows no entry (404), the family is
        unsupported, the pool share is unmounted (503), the request failed -- so
        a caller branches on $null rather than on HTTP.

        The returned object is the agent's CatalogEntry: upstreamFilename,
        sourceUrl, byteCount, lastModified, sha256, fileUrl, state, and the
        freshness stamps. Callers that need bytes should use
        Request-DownloadAgentImage, which speaks the whole protocol.
    .PARAMETER BaseUrl
        Agent base URL, as Resolve-DownloadAgentEndpoint returns it.
    .PARAMETER HostPlatform
        'ubuntu.kvm' or 'host.ubuntu.kvm' -- either vocabulary.
    .PARAMETER ImageKey
        Pool image key, e.g. 'guest.ubuntu.server.26'.
    .PARAMETER Arch
        'amd64' or 'arm64'.
    .PARAMETER Variant
        'stable' (default) or 'daily'.
    .OUTPUTS
        [psobject] the catalog entry, or $null.
    .EXAMPLE
        Get-DownloadAgentImageMetadata -BaseUrl $agent -HostPlatform (Get-HostPlatform) `
            -ImageKey 'guest.ubuntu.server.26' -Arch 'amd64'
    #>
    [CmdletBinding()]
    [OutputType([psobject])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'Metadata is the mass noun for the record, not a collection of metadatums; the name also matches the wire vocabulary the daemon and the design use.')]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$BaseUrl,
        [Parameter(Mandatory)][string]$HostPlatform,
        [Parameter(Mandatory)][string]$ImageKey,
        [Parameter(Mandatory)][ValidateSet('amd64', 'arm64')][string]$Arch,
        [ValidateSet('stable', 'daily')][string]$Variant = 'stable'
    )

    $base = ConvertTo-DownloadAgentBaseUrl -Address $BaseUrl
    $pool = ConvertTo-DownloadAgentPlatformKey -HostPlatform $HostPlatform
    if ($base -eq '' -or $pool -eq '') { return $null }

    $uri = Get-DownloadAgentImageUri -BaseUrl $base -HostPlatform $pool -ImageKey $ImageKey -Arch $Arch -Variant $Variant
    try {
        $response = Invoke-WebRequest -Uri $uri -Method Get -TimeoutSec $script:ApiTimeoutSeconds `
            -SkipCertificateCheck -SkipHttpErrorCheck -ErrorAction Stop
        if ([int]$response.StatusCode -ne 200) {
            Write-Verbose "Get-DownloadAgentImageMetadata: $uri answered HTTP $([int]$response.StatusCode)."
            return $null
        }
        $parsed = $response.Content | ConvertFrom-Json
        if ($null -eq $parsed.image) { return $null }
        return $parsed.image
    } catch {
        Write-Verbose "Get-DownloadAgentImageMetadata: $uri failed: $($_.Exception.Message)"
        return $null
    }
}

function Request-DownloadAgentImage {
    <#
    .SYNOPSIS
        Ask the agent for one image and, when it has bytes the caller lacks,
        fetch and verify them into $StagingPath.
    .DESCRIPTION
        The whole ensure protocol behind one call, answering a plain hashtable a
        Initialize-GuestImage script can branch on without knowing any HTTP:

            @{ outcome      = 'skipped' | 'downloaded' | 'unavailable' | 'failed'
               filename     = ''   # upstream filename
               sourceUrl    = ''   # origin URL the agent fetched from
               byteCount    = 0    # origin Content-Length
               lastModified = ''   # origin Last-Modified
               sha256       = ''   # the agent's hash of the artifact
               error        = ''
               windowsRefused       = $false # current Microsoft refusal for this Windows architecture
               unavailableReason    = ''   # why the agent cannot fetch it
               manualFallbackFolder = '' } # where it adopts a hand-placed copy

        The four metadata fields are the origin quadruple Write-ImageSentinel
        needs, so a host that took agent bytes writes the same 4-line sentinel
        it would have written from its own download -- which is what keeps the
        no-agent fallback path coherent on the next run.

        unavailableReason and manualFallbackFolder are filled only on a 404,
        and only when the agent's catalog record names them: a best-effort
        family the agent cannot resolve (Windows 11 when Fido is refused) and
        the pool folder where a copy an operator downloads by hand is adopted
        and then served to every host.

        Outcomes:

          skipped      The agent answered localCurrent: what the host already
                       holds IS the current artifact. No bytes move and
                       $StagingPath is not touched. This holds even when the
                       entry is stale and a refresh is running -- a host must
                       never wait on, or re-download after, a refresh of bytes
                       it already has; it picks the new generation up next run.
          downloaded   Bytes are at $StagingPath and their SHA-256 matches the
                       agent's metadata. Claimed only after the hash matches.
          unavailable  No endpoint, unreachable, 404, 503, an unsupported
                       family, or a deadline that expired while the agent was
                       still downloading. The caller falls back to the origin.
          failed       A definite negative verdict: the agent reported a failed
                       download, the bytes it served did not verify, or the
                       artifact it named is not the shape the caller asked for
                       via -ExpectedFilenamePattern. Same caller action as
                       unavailable -- fall back -- but it names a broken agent
                       rather than an absent one.

        Never throws. A staging file is removed whenever the outcome is not
        'downloaded', so a bogus artifact can never be promoted by a caller that
        only checks for the file.
    .PARAMETER BaseUrl
        Agent base URL from Resolve-DownloadAgentEndpoint. '' yields
        'unavailable'.
    .PARAMETER HostPlatform
        'ubuntu.kvm' or 'host.ubuntu.kvm' -- either vocabulary.
    .PARAMETER ImageKey
        Pool image key, e.g. 'guest.amazon.linux.2023'.
    .PARAMETER Arch
        'amd64' or 'arm64'.
    .PARAMETER Variant
        'stable' (default) or 'daily'.
    .PARAMETER LocalFilename
        Upstream filename the host already holds (sentinel line 1), or ''.
    .PARAMETER LocalByteCount
        Byte count the host already holds (sentinel line 3), or 0.
    .PARAMETER LocalSha256
        Hash the host already holds. Normally '': the 4-line sentinel carries no
        hash, and filename + byte count is exactly the agent's fallback
        comparison.
    .PARAMETER ExpectedFilenamePattern
        Regex the agent's upstream filename must match for its answer to be
        taken, or '' (the default) to accept whatever the agent names. Callers
        whose staging step is shape-specific -- it unzips, or converts a
        container format -- pass the shape here so an agent that resolved the
        wrong publisher platform falls back to the origin instead of feeding a
        multi-gigabyte artifact of the wrong kind to the unpacker.
    .PARAMETER StagingPath
        Where downloaded bytes land. The caller's existing staging file, so the
        promote path that follows is unchanged.
    .PARAMETER DeadlineSeconds
        Wall-clock limit for each phase. The agent has this long to prepare
        the image. The host then has the same interval for all transfer
        attempts combined. Defaults to two hours per phase.
    .OUTPUTS
        [hashtable]
    .EXAMPLE
        $r = Request-DownloadAgentImage -BaseUrl $agent -HostPlatform (Get-HostPlatform) `
            -ImageKey 'guest.ubuntu.server.26' -Arch 'amd64' `
            -LocalFilename $sentinelName -LocalByteCount $sentinelSize `
            -StagingPath $downloadFile
        switch ($r.outcome) {
            'skipped'    { return 'skipped' }
            'downloaded' { Write-ImageSentinel -SourceUrl $r.sourceUrl -OriginFile $origin `
                               -SizeBytes $r.byteCount -LastModified $r.lastModified }
            default      { Write-Warning $r.error }
        }
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$BaseUrl,
        [Parameter(Mandatory)][string]$HostPlatform,
        [Parameter(Mandatory)][string]$ImageKey,
        [Parameter(Mandatory)][ValidateSet('amd64', 'arm64')][string]$Arch,
        [ValidateSet('stable', 'daily')][string]$Variant = 'stable',
        [AllowEmptyString()][string]$LocalFilename = '',
        [int64]$LocalByteCount = 0,
        [AllowEmptyString()][string]$LocalSha256 = '',
        [AllowEmptyString()][string]$ExpectedFilenamePattern = '',
        [Parameter(Mandatory)][string]$StagingPath,
        [int]$DeadlineSeconds = 7200
    )

    $result = @{
        outcome = 'unavailable'; filename = ''; sourceUrl = ''
        byteCount = [int64]0; lastModified = ''; sha256 = ''; error = ''
        unavailableReason = ''; manualFallbackFolder = ''; imageStorageMode = ''; unsupported = $false
        windowsRefused = $false; failureClass = ''; imagePhase = 'agent'
    }

    $base = ConvertTo-DownloadAgentBaseUrl -Address $BaseUrl
    if ($base -eq '') {
        $result.error = 'no download-agent endpoint'
        return $result
    }
    $pool = ConvertTo-DownloadAgentPlatformKey -HostPlatform $HostPlatform
    if ($pool -eq '') {
        $result.error = "'$HostPlatform' is not a pool host platform"
        return $result
    }

    $phaseSeconds = [Math]::Max(1, $DeadlineSeconds)
    $prepareDeadline = [datetime]::UtcNow.AddSeconds($phaseSeconds)
    $ensureUri = Get-DownloadAgentImageUri -BaseUrl $base -HostPlatform $pool -ImageKey $ImageKey `
        -Arch $Arch -Variant $Variant -Suffix '/ensure'
    $identity = "$pool/$ImageKey/$Arch/$Variant"

    $image = $null
    $pollSeconds = $script:PollInitialSeconds
    Write-YurunaImageProgress -Phase agent -ImageKey $ImageKey -Deadline $prepareDeadline
    while ($true) {
        $remaining = ($prepareDeadline - [datetime]::UtcNow).TotalSeconds
        if ($remaining -le 0) {
            if ($result.imageStorageMode -eq 'nas') { $result.outcome = 'pending' }
            $result.error = "the agent was still downloading $identity after $phaseSeconds second(s)"
            return $result
        }
        $answer = Invoke-DownloadAgentEnsure -Uri $ensureUri -LocalFilename $LocalFilename `
            -LocalByteCount $LocalByteCount -LocalSha256 $LocalSha256 `
            -TimeoutSeconds ([Math]::Min($script:ApiTimeoutSeconds, [int][Math]::Ceiling($remaining)))
        $status = [int]$answer.Status
        $body = $answer.Body
        if ($body.imageStorageMode -cin 'local', 'nas') { $result.imageStorageMode = [string]$body.imageStorageMode }

        if ($status -eq 0) {
            $result.error = "the agent at $base could not be reached: $($answer.Error)"
            return $result
        }
        if ($status -eq 404) {
            $result.error = "the agent serves no $identity (HTTP 404)"
            $result.unsupported = $body.reason -ceq 'unsupported-image'
            Copy-DownloadAgentUnavailableDetail -Result $result -Identity $identity -Image $body.image -Uri (Get-DownloadAgentImageUri -BaseUrl $base `
                -HostPlatform $pool -ImageKey $ImageKey -Arch $Arch -Variant $Variant)
            return $result
        }
        if ($status -ge 500 -or $status -eq 400) {
            $reason = if ($body -and $body.reason) { [string]$body.reason } else { "HTTP $status" }
            $result.error = "the agent refused $identity ($reason)"
            return $result
        }
        if ($null -eq $body) {
            $result.error = "the agent answered HTTP $status with no usable body for $identity"
            return $result
        }

        $state = [string]$body.state
        if ($state -eq 'failed') {
            $result.outcome = 'failed'
            $result.failureClass = if ($body.failureClass -ceq 'source_integrity') { 'source_integrity' } else { 'network_timeout' }
            $result.error = if ($body.error) { [string]$body.error } else { "the agent reports a failed download for $identity" }
            return $result
        }
        if ([bool]$body.localCurrent) {
            # Freshness is deliberately not consulted: the skip condition is
            # "what this host holds IS the current artifact", so a stale entry
            # under refresh still skips instead of blocking on work whose result
            # this run would not use anyway.
            Copy-DownloadAgentOriginMetadata -Result $result -Image $body.image
            if (-not (Test-DownloadAgentArtifactShape -Filename $result.filename -Pattern $ExpectedFilenamePattern)) {
                # "Current" is measured against the agent's own entry, so an
                # entry built from the wrong platform makes the host's matching
                # local copy wrong too. Refusing the skip sends the caller to
                # the origin, where the source URL comparison re-downloads.
                $result.outcome = 'failed'
                $result.error = "the agent holds '$($result.filename)' for $identity, which is not the artifact this host stages (expected a name matching '$ExpectedFilenamePattern')"
                return $result
            }
            $result.outcome = 'skipped'
            Write-Verbose "Request-DownloadAgentImage: $identity is already current locally; nothing to transfer."
            return $result
        }
        if ($state -eq 'ready') {
            $image = $body.image
            break
        }
        if ($state -ne 'downloading') {
            $result.error = "the agent answered an unexpected state '$state' for $identity"
            return $result
        }

        $done = [int64]$body.bytesDone
        $totalBytes = [int64]$body.bytesTotal
        Write-YurunaImageProgress -Phase agent -ImageKey $ImageKey -Bytes $done -TotalBytes $totalBytes `
            -Deadline $prepareDeadline -AgentImage $body.image
        if ($totalBytes -gt 0) {
            $percent = [Math]::Min(100, [Math]::Round($done * 100.0 / $totalBytes, 1))
            Write-Progress -Activity (Format-YurunaOperatorMessage -Key 'host.operator_c9fdc637e88b4b29' -Arguments @{ identity = "$identity" }) -PercentComplete $percent `
                -Status (Format-YurunaOperatorMessage -Key 'host.operator_903fd0cd1bbdfa50' -FormatValues (($done / 1MB), ($totalBytes / 1MB), $percent) -FormatBindings @{ mB = '0:N1'; mB2 = '1:N1'; percent = '2' })
        } else {
            Write-Progress -Activity (Format-YurunaOperatorMessage -Key 'host.operator_c9fdc637e88b4b29' -Arguments @{ identity = "$identity" }) -Status 'starting'
        }
        $remaining = ($prepareDeadline - [datetime]::UtcNow).TotalSeconds
        if ($remaining -gt 0) { Start-Sleep -Seconds ([Math]::Min([double]$pollSeconds, $remaining)) }
        $pollSeconds = [Math]::Min($script:PollMaxSeconds, $pollSeconds * 2)
    }
    Write-Progress -Activity (Format-YurunaOperatorMessage -Key 'host.operator_c9fdc637e88b4b29' -Arguments @{ identity = "$identity" }) -Completed

    if ($null -eq $image) {
        $result.error = "the agent reported $identity ready but sent no metadata"
        return $result
    }
    Copy-DownloadAgentOriginMetadata -Result $result -Image $image
    if (-not (Test-DownloadAgentArtifactShape -Filename $result.filename -Pattern $ExpectedFilenamePattern)) {
        # Checked before the transfer, not after: the bytes are multi-gigabyte
        # and the SHA-256 gate below would pass, because it proves only that the
        # agent served the artifact it described.
        $result.outcome = 'failed'
        $result.error = "the agent offers '$($result.filename)' for $identity, which is not the artifact this host stages (expected a name matching '$ExpectedFilenamePattern')"
        return $result
    }

    $fileUrl = [string]$image.fileUrl
    if ([string]::IsNullOrWhiteSpace($fileUrl)) {
        $result.error = "the agent reported $identity ready but advertised no artifact URL"
        return $result
    }
    if ([string]::IsNullOrWhiteSpace($result.sha256)) {
        # Generation-addressed storage always carries a hash. Without one there
        # is nothing to verify the served bytes against, and unverifiable bytes
        # are not worth taking when the origin path is right there.
        $result.failureClass = 'source_integrity'
        $result.error = "the agent published no SHA-256 for $identity"
        return $result
    }

    # The byte route takes NO query parameters -- every arch/variant of a key
    # shares one directory and the artifact is content-named -- so the
    # advertised fileUrl is used verbatim, not recomposed.
    $byteUri = if ($fileUrl -match '^[A-Za-z][A-Za-z0-9+.-]*://') { $fileUrl } else { "$base$fileUrl" }
    # A catalog hit can carry the last hash measurement. Keep its original
    # timestamp separate from this host's transfer and local verification.
    Write-YurunaImageProgress -Phase agent -ImageKey $ImageKey -Deadline $prepareDeadline -AgentImage $image
    Write-Verbose "Request-DownloadAgentImage: fetching $identity"
    $transferDeadline = [datetime]::UtcNow.AddSeconds($phaseSeconds)
    $result.imagePhase = 'transfer'
    $fetch = Save-DownloadAgentArtifact -Uri $byteUri -OutFile $StagingPath `
        -ExpectedByteCount $result.byteCount -Deadline $transferDeadline
    if (-not $fetch.Ok) {
        Remove-Item -LiteralPath $StagingPath -Force -ErrorAction SilentlyContinue
        $result.error = "fetching $identity from the agent failed: $($fetch.Error)"
        return $result
    }

    $result.imagePhase = 'verify'
    Write-YurunaImageProgress -Phase verify -ImageKey $ImageKey -Bytes $fetch.ByteCount -TotalBytes $result.byteCount
    $verifyClock = [Diagnostics.Stopwatch]::StartNew()
    $actual = ''
    try { $actual = (Get-FileHash -LiteralPath $StagingPath -Algorithm SHA256).Hash }
    catch { $actual = '' }
    $verifyClock.Stop()
    if (-not $actual -or -not $actual.Equals($result.sha256, [System.StringComparison]::OrdinalIgnoreCase)) {
        # Bytes that do not match the hash the agent published are discarded
        # here rather than left for a caller that only tests for the file's
        # existence to promote.
        Remove-Item -LiteralPath $StagingPath -Force -ErrorAction SilentlyContinue
        $result.outcome = 'failed'
        $result.failureClass = 'source_integrity'
        $result.error = "SHA-256 mismatch for ${identity}: the agent published $($result.sha256), the transfer produced '$actual'"
        return $result
    }

    Write-YurunaImageProgress -Phase verify -ImageKey $ImageKey -Bytes $fetch.ByteCount -TotalBytes $result.byteCount `
        -VerifyDurationMs $verifyClock.ElapsedMilliseconds
    $result.outcome = 'downloaded'
    return $result
}

function Copy-DownloadAgentOriginMetadata {
    <#
    .SYNOPSIS
        Copy the origin quadruple (plus the hash) out of an agent catalog entry
        into the result hashtable.
    .DESCRIPTION
        One place where the wire field names are read, so the sentinel the
        caller writes and the metadata the agent recorded cannot drift apart in
        two spellings. Mutates $Result in place: a hashtable is a reference.
    .PARAMETER Result
        Result hashtable to fill.
    .PARAMETER Image
        The agent's CatalogEntry, or $null.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'Metadata is the mass noun for the record, not a collection of metadatums, and it names the same thing Get-DownloadAgentImageMetadata reads.')]
    param(
        [Parameter(Mandatory)][hashtable]$Result,
        [AllowNull()][psobject]$Image
    )
    if ($null -eq $Image) { return }
    $Result.filename     = [string]$Image.upstreamFilename
    $Result.sourceUrl    = [string]$Image.sourceUrl
    $Result.byteCount    = [int64]$Image.byteCount
    $Result.lastModified = [string]$Image.lastModified
    $Result.sha256       = [string]$Image.sha256
}

function Copy-DownloadAgentUnavailableDetail {
    <#
    .SYNOPSIS
        Copy the agent's reason for not serving an image, and its hand-download
        folder, from the image's catalog record into the result hashtable.
    .DESCRIPTION
        Prefer the catalog entry returned by ensure. Only a response without
        an image identity needs a separate lookup. Never use a refusal or
        manual folder for a different architecture.
    .PARAMETER Result
        Result hashtable to fill.
    .PARAMETER Uri
        Fully composed image-route URL, without the ensure suffix.
    .PARAMETER Identity
        Expected host platform, image, architecture and variant, separated by slashes.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][hashtable]$Result,
        [Parameter(Mandatory)][string]$Identity,
        [AllowNull()][object]$Image,
        [Parameter(Mandatory)][string]$Uri
    )
    if (-not $Image.imageKey) {
        try {
            $response = Invoke-WebRequest -Uri $Uri -Method Get -TimeoutSec $script:ApiTimeoutSeconds `
                -SkipCertificateCheck -SkipHttpErrorCheck -ErrorAction Stop
            $Image = ($response.Content | ConvertFrom-Json -ErrorAction Stop).image
        } catch {
            Write-Verbose "Copy-DownloadAgentUnavailableDetail: $Uri failed: $($_.Exception.Message)"
            return
        }
    }
    if ($null -eq $image) { return }
    if ("$($image.hostPlatform)/$($image.imageKey)/$($image.arch)/$($image.variant)" -cne $Identity) { return }
    # A 404 or a raw error on an older agent cannot tell us which architecture
    # Microsoft refused, or when. Only the matching row's live deadline can.
    if ($Result.unsupported -and $image.imageKey -ceq 'guest.windows.11' -and $image.state -ceq 'unavailable' -and
        $image.windowsRefusedUntilUtc) {
        try {
            $until = ([datetimeoffset]$image.windowsRefusedUntilUtc).UtcDateTime
            $Result.windowsRefused = $until -gt [datetime]::UtcNow
        } catch {
            Write-Verbose 'The download agent returned an invalid Windows resolver deadline.'
        }
    }
    $Result.unavailableReason = [string]$image.unavailableReason
    if ($null -ne $image.manualFallback) {
        $Result.manualFallbackFolder = [string]$image.manualFallback.folder
    }
}

# --- REGION: Exports
# Exactly three functions, all uniquely named. Never Save-CachedHttpUri or
# Test-DownloadAlreadyCurrent: re-exporting either would let this module take
# the command-table slot a driver's cache-injecting wrapper owns.
Export-ModuleMember -Function Resolve-DownloadAgentEndpoint, Get-DownloadAgentImageMetadata, Request-DownloadAgentImage
