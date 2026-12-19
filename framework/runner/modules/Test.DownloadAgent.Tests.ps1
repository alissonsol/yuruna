<#PSScriptInfo
.VERSION 2026.12.18
.GUID 421157f0-4a70-494a-a09e-b13c89c002b4
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna download agent extension service pester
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
    Pester coverage for Test.DownloadAgent.psm1 (the runtime marker
    round-trip, the readiness verdict the marker carries, and the address the
    host publishes on UTM Shared NAT versus a bridged network) and for the
    host-side client framework/host/modules/Yuruna.DownloadAgent.psm1.
.DESCRIPTION
    Throw-based assertions so the file runs under Pester 5+. Uses an isolated $env:YURUNA_RUNTIME_DIR so the tests write into a
    throwaway directory instead of a live runtime dir.

    The client half runs against a real in-process HTTP server on a loopback
    port -- a fake agent speaking the daemon's routes -- rather than against
    mocked cmdlets. What is being tested is a wire protocol (an ensure that
    answers localCurrent, a 202 that becomes ready, a Range resume, a hash that
    does not match), and a mock of Invoke-WebRequest would only prove that the
    module calls the cmdlet the test told it to expect.
    Run: pwsh -File framework/runner/modules/Test.DownloadAgent.Tests.ps1
#>

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'Test.CatalogSource.psm1') -DisableNameChecking
Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking
$here = Split-Path -Parent $PSCommandPath

# --- REGION: https://yuruna.link/42d38664-000a
# The runtime dir is named from $PID and held in an UNQUALIFIED file-scope
# variable. Both are load-bearing -- see the doc before changing either.
$AgentTestRuntime = Join-Path ([System.IO.Path]::GetTempPath()) "yrn-dlagent-$PID"
$script:SuiteEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
$env:YURUNA_RUNTIME_DIR = $AgentTestRuntime
Remove-Item -LiteralPath $AgentTestRuntime -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $AgentTestRuntime | Out-Null
Import-Module (Join-Path $here 'Test.DownloadAgent.psm1') -Force -DisableNameChecking

# Same unqualified-file-scope rule as $AgentTestRuntime above: It blocks read
# these by walking the scope chain, so they must not be $script:-qualified.
$AgentRepoRoot     = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $here))
$AgentClientModule = Join-Path $AgentRepoRoot 'framework/host' -AdditionalChildPath 'modules', 'Yuruna.DownloadAgent.psm1'

Import-Module (Join-Path $AgentRepoRoot 'framework/automation' -AdditionalChildPath 'Yuruna.Common.psm1') -DisableNameChecking
Import-Module $AgentClientModule -Force -DisableNameChecking
# The real 4-line sentinel writer and reader. The metadata quadruple the client
# hands back is only useful if it round-trips through THESE, so the interop is
# tested against the shipping implementation rather than a restatement of it.
Import-Module (Join-Path $AgentRepoRoot 'framework/host' -AdditionalChildPath 'modules', 'Yuruna.HostDownload.psm1') -Force -DisableNameChecking


function Get-DownloadAgentScratchDirectory {
    <#
    .SYNOPSIS
        Throwaway directory for staging paths and sentinels, created on demand.
    .OUTPUTS
        [string]
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) "yrn-dlagent-client-$PID"
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    return $dir
}

function Get-FakeAgentPlan {
    <#
    .SYNOPSIS
        Mutable script for one fake agent: what /healthz answers, the ensure
        responses in order, the artifact bytes, and the request log.
    .DESCRIPTION
        Synchronized because the listener loop runs on a thread job in this same
        process: the test writes the plan, the responder reads it, and the test
        reads the request log back afterwards.
    .OUTPUTS
        [hashtable]
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    $plan = [hashtable]::Synchronized(@{})
    $plan.HealthStatus = 200
    # Consumed front to back; the last entry repeats, so a poll loop keeps
    # getting the terminal answer instead of falling off the end.
    $plan.EnsureQueue = [System.Collections.ArrayList]::Synchronized([System.Collections.ArrayList]::new())
    $plan.MetadataStatus = 404
    $plan.MetadataJson = '{"ok":false,"error":"no pool entry"}'
    $plan.FileBytes = [byte[]]@()
    # Serve only the first half of the artifact on the first non-ranged fetch,
    # which is the deterministic stand-in for a stream that dies mid-body: both
    # leave a short file, and both are answered by asking for the rest.
    $plan.TruncateFirstFileResponse = $false
    $plan.OriginLastModified = ''
    $plan.Requests = [System.Collections.ArrayList]::Synchronized([System.Collections.ArrayList]::new())
    $plan.LastEnsureBody = ''
    return $plan
}

function Get-FakeAgent {
    <#
    .SYNOPSIS
        Start a fake download agent on a loopback port and return
        @{ BaseUrl; Listener; Job }.
    .PARAMETER Plan
        The plan from Get-FakeAgentPlan.
    .OUTPUTS
        [hashtable]
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseUsingScopeModifierInNewRunspaces', '',
        Justification = 'Both values reach the responder through -ArgumentList into its param() block; the analyzer does not follow that path.')]
    param([Parameter(Mandatory)][hashtable]$Plan)

    $listener = $null
    $attempts = 1..40 | ForEach-Object { Get-Random -Minimum 20000 -Maximum 60000 }
    foreach ($candidatePort in $attempts) {
        $candidate = [System.Net.HttpListener]::new()
        $candidate.Prefixes.Add("http://127.0.0.1:$candidatePort/")
        try {
            $candidate.Start()
            $listener = $candidate
            break
        } catch {
            Write-Verbose "Get-FakeAgent: port $candidatePort unusable ($($_.Exception.Message))."
            $candidate.Close()
        }
    }
    if ($null -eq $listener) {
        throw 'Could not bind a loopback HttpListener for the fake download agent.'
    }

    $job = Start-ThreadJob -ScriptBlock {
        param($Listener, $Plan)
        # Everything is inside one try: an exception escaping a thread job is
        # unhandled and kills the process, so even the loop condition -- which
        # touches a listener the test may be disposing -- must not throw out.
        try {
        while ($Listener.IsListening) {
            $context = $null
            try { $context = $Listener.GetContext() } catch { break }
            try {
                $request = $context.Request
                $response = $context.Response
                $path = $request.Url.AbsolutePath
                [void]$Plan.Requests.Add("$($request.HttpMethod) $($request.Url.PathAndQuery)")

                $status = 404
                $contentType = 'application/json'
                $payload = [System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"no route"}')

                if ($path -eq '/healthz') {
                    $status = [int]$Plan.HealthStatus
                    $contentType = 'text/plain'
                    $payload = [System.Text.Encoding]::UTF8.GetBytes("ok`n")
                } elseif ($request.HttpMethod -eq 'POST' -and $path.EndsWith('/ensure')) {
                    $reader = [System.IO.StreamReader]::new($request.InputStream)
                    $Plan.LastEnsureBody = $reader.ReadToEnd()
                    $reader.Dispose()
                    if ($Plan.EnsureQueue.Count -gt 0) {
                        $step = $Plan.EnsureQueue[0]
                        if ($Plan.EnsureQueue.Count -gt 1) { $Plan.EnsureQueue.RemoveAt(0) }
                        $status = [int]$step.Status
                        $payload = [System.Text.Encoding]::UTF8.GetBytes([string]$step.Json)
                    } else {
                        $status = 503
                        $payload = [System.Text.Encoding]::UTF8.GetBytes('{"ok":false,"state":"unavailable","reason":"pool-unavailable"}')
                    }
                } elseif ($path -match '/file/') {
                    if ($Plan.FileDelaySeconds) { Start-Sleep -Seconds $Plan.FileDelaySeconds }
                    $bytes = [byte[]]$Plan.FileBytes
                    $offset = 0
                    $rangeHeader = [string]$request.Headers['Range']
                    if ($rangeHeader -match 'bytes=(\d+)-') { $offset = [int]$Matches[1] }
                    $contentType = 'application/octet-stream'
                    if ($offset -ge $bytes.Length) {
                        $status = 416
                        $payload = [byte[]]@()
                    } elseif ($offset -gt 0) {
                        $status = 206
                        $payload = [byte[]]($bytes[$offset..($bytes.Length - 1)])
                        $response.AddHeader('Content-Range', "bytes $offset-$($bytes.Length - 1)/$($bytes.Length)")
                    } elseif ($Plan.TruncateFirstFileResponse) {
                        $Plan.TruncateFirstFileResponse = $false
                        $status = 200
                        $payload = [byte[]]($bytes[0..([int]($bytes.Length / 2) - 1)])
                    } else {
                        $status = 200
                        $payload = $bytes
                    }
                } elseif ($path.StartsWith('/origin/')) {
                    # Stands in for the publisher: what the host-side skip guard
                    # HEADs when it reads the sentinel back.
                    $status = 200
                    $contentType = 'application/octet-stream'
                    if ($Plan.OriginLastModified) { $response.AddHeader('Last-Modified', [string]$Plan.OriginLastModified) }
                    $payload = [byte[]]$Plan.FileBytes
                } elseif ($request.HttpMethod -eq 'GET' -and $path -match '^/api/v1/extension-hosts$') {
                    $status = [int]$Plan.MetadataStatus
                    $payload = [System.Text.Encoding]::UTF8.GetBytes([string]$Plan.MetadataJson)
                } elseif ($request.HttpMethod -eq 'GET' -and $path -match '^/api/v1/images/[^/]+/[^/]+$') {
                    $status = [int]$Plan.MetadataStatus
                    $payload = [System.Text.Encoding]::UTF8.GetBytes([string]$Plan.MetadataJson)
                }

                $response.StatusCode = $status
                $response.ContentType = $contentType
                $response.ContentLength64 = $payload.Length
                if ($request.HttpMethod -ne 'HEAD' -and $payload.Length -gt 0) {
                    $response.OutputStream.Write($payload, 0, $payload.Length)
                }
                $response.OutputStream.Close()
            } catch {
                Write-Verbose "fake agent: $($_.Exception.Message)"
                try { $context.Response.Abort() } catch { Write-Verbose 'fake agent: abort failed' }
            }
        }
        } catch {
            # The listener was disposed under us, or the thread was torn down
            # mid-serve. Either way the test is finished with this agent.
            Write-Verbose "fake agent: responder exiting ($($_.Exception.Message))."
        }
    } -ArgumentList $listener, $Plan

    return @{
        BaseUrl  = ($listener.Prefixes | Select-Object -First 1).TrimEnd('/')
        Listener = $listener
        Job      = $job
    }
}

function Close-FakeAgent {
    <#
    .SYNOPSIS
        Stop a fake agent's listener and reap its responder job.
    .PARAMETER Agent
        The record Get-FakeAgent returned, or $null.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param([AllowNull()][hashtable]$Agent)
    if ($null -eq $Agent) { return }

    # See https://yuruna.link/42e220c4-0014
    try { $Agent.Listener.Stop() } catch { Write-Verbose "Close-FakeAgent: stop failed ($($_.Exception.Message))." }

    if ($Agent.Job) {
        $null = Wait-Job -Job $Agent.Job -Timeout 10 -ErrorAction SilentlyContinue
        $Agent.Job | Remove-Job -Force -ErrorAction SilentlyContinue
    }

    try { $Agent.Listener.Close() } catch { Write-Verbose "Close-FakeAgent: close failed ($($_.Exception.Message))." }
}

function Resolve-FakePoolAgentEndpoint {
    <#
    .SYNOPSIS
        Resolve using the fixture aggregator's port, isolated from the live lab.
    .PARAMETER Port
        Loopback port reserved for the fixture.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][int]$Port)

    & (Get-Module Yuruna.DownloadAgent) {
        param($FixturePort)
        $savedPort = $script:AggregatorPort
        try {
            $script:AggregatorPort = $FixturePort
            Resolve-DownloadAgentEndpoint -Refresh
        } finally {
            $script:AggregatorPort = $savedPort
        }
    } $Port
}

function Get-FakeArtifactByte {
    <#
    .SYNOPSIS
        Deterministic artifact bytes for the fake pool.
    .PARAMETER Length
        Byte count.
    .OUTPUTS
        [byte[]]
    #>
    [CmdletBinding()]
    [OutputType([byte[]])]
    param([int]$Length = 8192)
    $bytes = [byte[]]::new($Length)
    for ($i = 0; $i -lt $Length; $i++) { $bytes[$i] = [byte](($i * 7 + 13) % 251) }
    return $bytes
}

function Get-FakeArtifactHash {
    <#
    .SYNOPSIS
        Lowercase hex SHA-256 of a byte array, matching what the agent records.
    .PARAMETER Bytes
        The artifact.
    .OUTPUTS
        [string]
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][byte[]]$Bytes)
    return ([System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::HashData($Bytes)) -replace '-', '').ToLowerInvariant()
}

function Get-FakeEnsureJson {
    <#
    .SYNOPSIS
        One ensure response body, in the daemon's shape.
    .PARAMETER State
        'ready', 'downloading' or 'failed'.
    .PARAMETER Image
        Catalog entry to embed, or $null.
    .PARAMETER LocalCurrent
        Answer the host's fingerprint as matching the current pointer.
    .PARAMETER Stale
        Mark the entry past its freshness window.
    .PARAMETER RefreshInFlight
        Report a refresh already running.
    .PARAMETER BytesDone
        Progress numerator.
    .PARAMETER BytesTotal
        Progress denominator.
    .PARAMETER ErrorText
        Failure string for state 'failed'.
    .OUTPUTS
        [string]
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$State,
        [AllowNull()]$Image = $null,
        [switch]$LocalCurrent,
        [switch]$Stale,
        [switch]$RefreshInFlight,
        [int64]$BytesDone = 0,
        [int64]$BytesTotal = 0,
        [string]$ErrorText = ''
    )
    $body = [ordered]@{
        ok              = ($State -ne 'failed')
        state           = $State
        localCurrent    = [bool]$LocalCurrent
        stale           = [bool]$Stale
        refreshInFlight = [bool]$RefreshInFlight
        bytesDone       = $BytesDone
        bytesTotal      = $BytesTotal
        image           = $Image
    }
    if ($ErrorText) { $body['error'] = $ErrorText }
    return ($body | ConvertTo-Json -Depth 6 -Compress)
}

function Get-FakeCatalogEntry {
    <#
    .SYNOPSIS
        A catalog entry for the fake pool, keyed the way the pool tree is.
    .PARAMETER BaseUrl
        The fake agent's base URL; the origin route hangs off it.
    .PARAMETER Filename
        Upstream filename.
    .PARAMETER ByteCount
        Origin Content-Length.
    .PARAMETER Sha256
        Artifact hash.
    .PARAMETER LastModified
        Origin Last-Modified.
    .OUTPUTS
        [System.Collections.Specialized.OrderedDictionary]
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][string]$BaseUrl,
        [Parameter(Mandatory)][string]$Filename,
        [Parameter(Mandatory)][int64]$ByteCount,
        [Parameter(Mandatory)][string]$Sha256,
        [string]$LastModified = 'Thu, 23 Jul 2026 09:14:02 GMT'
    )
    $generation = "$Filename.$($Sha256.Substring(0, 12))"
    return [ordered]@{
        hostPlatform         = 'ubuntu.kvm'
        imageKey         = 'guest.ubuntu.server.26'
        arch             = 'amd64'
        variant          = 'stable'
        state            = 'fresh'
        supported        = $true
        upstreamFilename = $Filename
        generation       = $generation
        # Query-less by design: the byte route is keyed by (hostPlatform, imageKey,
        # generation) and 400s on an arch parameter, so the client must use this
        # verbatim rather than recomposing it.
        fileUrl          = "/api/v1/images/ubuntu.kvm/guest.ubuntu.server.26/file/$generation"
        sourceUrl        = "$BaseUrl/origin/$Filename"
        sha256           = $Sha256
        checksumVerdict  = 'verified'
        byteCount        = $ByteCount
        lastModified     = $LastModified
        currentBytes     = $ByteCount
        previousBytes    = 0
        generationCount  = 1
        downloadedAt     = '2026-08-03T14:11:07Z'
        lastVerifiedAt   = '2026-08-03T14:11:07Z'
    }
}

}

Describe 'Test.DownloadAgent marker' {
    # Cleanup belongs in AfterAll, not at the end of the file: file-level code runs
    # during discovery, BEFORE any It, so a trailing Remove-Item would delete the
    # directory the tests are about to write into rather than clean up after them.
    # The path is re-read from the process-global env var (which the file body
    # pointed at the throwaway dir) because a run-phase block cannot rely on seeing
    # the file's own variables; the name check keeps this off a real runtime dir.
    AfterAll {
        $dir = $env:YURUNA_RUNTIME_DIR
        if ($dir -and (Split-Path -Leaf $dir) -like 'yrn-dlagent-*') {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'round-trips every field the aggregator reads, under the fixed file name' {
        $dir  = $env:YURUNA_RUNTIME_DIR
        $path = Write-DownloadAgentMarker -RuntimeDir $dir -Active $true `
            -VMName 'yuruna-download-agent-service' -HostPlatform 'host.ubuntu.kvm' `
            -BaseUrl 'http://192.168.1.42/' -StartedAtUtc '2026-08-03T14:11:07Z'
        Assert-StringEqual 'download-agent-service.json' (Split-Path -Leaf $path) -Because 'the marker file name is the area slug'
        Assert-StringEqual $path (Get-DownloadAgentMarkerPath -RuntimeDir $dir) -Because 'the path helper agrees with the writer'

        $marker = Read-DownloadAgentMarker -RuntimeDir $dir
        Assert-True ($null -ne $marker) 'the marker reads back'
        Assert-True ([bool]$marker.active) 'active round-trips'
        Assert-StringEqual 'yuruna-download-agent-service' $marker.vmName -Because 'vmName round-trips'
        Assert-StringEqual 'host.ubuntu.kvm' $marker.hostPlatform -Because 'hostPlatform round-trips'
        Assert-StringEqual 'http://192.168.1.42/' $marker.downloadAgentBaseUrl -Because 'the deep-link round-trips'

        # The timestamp is asserted against the FILE, not the parsed object:
        # ConvertFrom-Json coerces an ISO-8601 string into a [datetime] and the
        # Zulu form is lost on the way out. The aggregator reads the bytes, so
        # the bytes are what has to carry the timezone-unambiguous form.
        $raw = Get-Content -Raw -LiteralPath $path
        Assert-True ($raw -match '"startedAtUtc":\s*"2026-08-03T14:11:07Z"') "startedAtUtc is stored in Zulu form; file said: $raw"
    }

    It 'writes the marker without a BOM (the aggregator parses the bytes as-is)' {
        $dir  = $env:YURUNA_RUNTIME_DIR
        $path = Write-DownloadAgentMarker -RuntimeDir $dir -Active $true -VMName 'v' -HostPlatform 'h' -BaseUrl ''
        $bytes = [System.IO.File]::ReadAllBytes($path)
        $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
        Assert-True (-not $hasBom) 'no UTF-8 BOM ahead of the JSON'
    }

    It 'carries the readiness verdict into active, not the fact that a bring-up ran' {
        $dir = $env:YURUNA_RUNTIME_DIR
        foreach ($verdict in @($true, $false)) {
            [void](Write-DownloadAgentMarker -RuntimeDir $dir -Active $verdict `
                -VMName 'yuruna-download-agent-service' -HostPlatform 'host.windows.hyper-v' -BaseUrl 'http://10.0.0.9/')
            $marker = Read-DownloadAgentMarker -RuntimeDir $dir
            Assert-StringEqual $verdict ([bool]$marker.active) -Because "a readiness verdict of $verdict is what the marker publishes"
        }
    }

    It 'removes the marker and reports nothing to remove the second time' {
        $dir = $env:YURUNA_RUNTIME_DIR
        [void](Write-DownloadAgentMarker -RuntimeDir $dir -Active $true -VMName 'v' -HostPlatform 'h' -BaseUrl '')
        Assert-True (Remove-DownloadAgentMarker -RuntimeDir $dir -Confirm:$false) 'the present marker is removed'
        Assert-True ($null -eq (Read-DownloadAgentMarker -RuntimeDir $dir)) 'an absent marker reads back as $null'
        Assert-True (-not (Remove-DownloadAgentMarker -RuntimeDir $dir -Confirm:$false)) 'a second removal reports $false, not an error'
    }

    It 'treats an unreadable marker as no claim at all' {
        $dir = $env:YURUNA_RUNTIME_DIR
        [System.IO.File]::WriteAllText((Get-DownloadAgentMarkerPath -RuntimeDir $dir), 'not json {')
        Assert-True ($null -eq (Read-DownloadAgentMarker -RuntimeDir $dir)) 'a malformed marker is $null, never a throw'
        [void](Remove-DownloadAgentMarker -RuntimeDir $dir -Confirm:$false)
    }

    It 'is a no-op when there is no runtime dir to write into' {
        Assert-StringEqual '' (Get-DownloadAgentMarkerPath -RuntimeDir '') -Because 'no runtime dir means no path'
        Assert-StringEqual '' (Write-DownloadAgentMarker -RuntimeDir '' -Active $true -VMName 'v' -HostPlatform 'h' -BaseUrl '') -Because 'the writer declines rather than guessing a location'
        Assert-True ($null -eq (Read-DownloadAgentMarker -RuntimeDir '')) 'the reader declines too'
    }
}

Describe 'Test.DownloadAgent published address' {
    It 'publishes the VM address on a directly routable network' {
        Assert-StringEqual 'http://192.168.1.42' (Resolve-DownloadAgentServiceBaseUrl -VMIP '192.168.1.42' -NetworkMode 'Bridged' -HostAddress '10.0.0.9') -Because 'bridged peers reach the VM itself'
        Assert-StringEqual 'http://192.168.1.42' (Resolve-DownloadAgentServiceBaseUrl -VMIP '192.168.1.42') -Because 'Hyper-V / KVM report no network mode at all'
    }

    It 'publishes the host forward on UTM Shared NAT, where the VM address is unroutable' {
        Assert-StringEqual 'http://10.0.0.9:8082' (Resolve-DownloadAgentServiceBaseUrl -VMIP '192.168.64.7' -NetworkMode 'Shared' -HostAddress '10.0.0.9') -Because 'peers reach the Mac, not the NAT segment'
        Assert-StringEqual 8082 (Get-DownloadAgentServiceForwardedPort) -Because 'the forwarded port is the one the start script maps'
    }

    It 'falls back to the VM address when a Shared-NAT host cannot name itself' {
        Assert-StringEqual 'http://192.168.64.7' (Resolve-DownloadAgentServiceBaseUrl -VMIP '192.168.64.7' -NetworkMode 'Shared' -HostAddress '') -Because 'locally usable beats publishing nothing'
    }

    It 'publishes nothing when no address resolved at all' {
        Assert-StringEqual '' (Resolve-DownloadAgentServiceBaseUrl -VMIP '' -NetworkMode '' -HostAddress '') -Because 'an unresolved VM yields no deep-link'
        Assert-StringEqual '' (Resolve-DownloadAgentServiceBaseUrl -VMIP '' -NetworkMode 'Bridged' -HostAddress '10.0.0.9') -Because 'a bridged host address is not the agent address'
    }

    It 'brackets an IPv6 literal so the URL authority parses' {
        Assert-StringEqual 'http://[fd00::1]' (Resolve-DownloadAgentServiceBaseUrl -VMIP 'fd00::1')
        Assert-StringEqual 'http://[fd00::5]:8082' (Resolve-DownloadAgentServiceBaseUrl -VMIP '192.168.64.7' -NetworkMode 'Shared' -HostAddress 'fd00::5')
        Assert-StringEqual '[fd00::1]' (Format-DownloadAgentEndpointHost -Address 'fd00::1')
        Assert-StringEqual '[fd00::1]' (Format-DownloadAgentEndpointHost -Address '[fd00::1]') -Because 'an already-bracketed literal is left alone'
        Assert-StringEqual '192.168.1.42' (Format-DownloadAgentEndpointHost -Address '192.168.1.42') -Because 'an IPv4 literal is never bracketed'
    }
}

Describe 'Test.DownloadAgent readiness' {
    It 'defaults the readiness budget to the slow-first-build value and honors a sane override' {
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_DOWNLOAD_AGENT_SERVICE_READY_TIMEOUT_SECONDS'
        try {
            $env:YURUNA_DOWNLOAD_AGENT_SERVICE_READY_TIMEOUT_SECONDS = ''
            Assert-StringEqual 2700 (Get-DownloadAgentServiceReadyTimeoutSeconds) -Because 'a first boot installs a Go toolchain and compiles the daemon in-guest, which runs to roughly half an hour on a slow arch against a cold mirror'
            $env:YURUNA_DOWNLOAD_AGENT_SERVICE_READY_TIMEOUT_SECONDS = '120'
            Assert-StringEqual 120 (Get-DownloadAgentServiceReadyTimeoutSeconds) -Because 'a quick re-check can shorten the wait'
        } finally {
            Restore-YurunaTestEnvironment -Saved $saved
        }
    }

    It 'ignores an override that is not a positive integer instead of failing instantly' {
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_DOWNLOAD_AGENT_SERVICE_READY_TIMEOUT_SECONDS'
        try {
            foreach ($bad in @('abc', '0', '-30', '90s')) {
                $env:YURUNA_DOWNLOAD_AGENT_SERVICE_READY_TIMEOUT_SECONDS = $bad
                Assert-StringEqual 2700 (Get-DownloadAgentServiceReadyTimeoutSeconds) -Because "'$bad' is not a usable budget, so the default stands"
            }
        } finally {
            Restore-YurunaTestEnvironment -Saved $saved
        }
    }

    It 'reports a listener as reachable and a closed port as not, without blocking' {
        $listener = New-YurunaTestTcpListener
        # Read the bound port while the listener is still up: LocalEndpoint is
        # only meaningful on a started listener.
        $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
        try {
            Assert-True (Test-DownloadAgentPort -Address '127.0.0.1' -Port $port -TimeoutMs 2000) 'an accepting listener probes true'
        } finally {
            $listener.Stop()
        }
        # The listener is stopped, so the same port now refuses -- a refusal, not
        # a timeout, which is what the poll loop sees while the guest builds.
        Assert-True (-not (Test-DownloadAgentPort -Address '127.0.0.1' -Port $port -TimeoutMs 2000)) 'a closed port probes false'
        Assert-True (-not (Test-DownloadAgentPort -Address '' -Port 80)) 'an unresolved VM address probes false without a connect attempt'
    }
}

Describe 'Yuruna.DownloadAgent endpoint ladder' {

    It 'exports exactly the three client functions, and nothing that could evict a driver wrapper' {
        $exported = @((Get-Module Yuruna.DownloadAgent).ExportedFunctions.Keys | Sort-Object)
        Assert-StringEqual 'Get-DownloadAgentImageMetadata,Request-DownloadAgentImage,Resolve-DownloadAgentEndpoint' ($exported -join ',') `
            -Because 'exporting a fourth name is how a shared helper starts shadowing a driver wrapper'
        foreach ($forbidden in @('Save-CachedHttpUri', 'Test-DownloadAlreadyCurrent', 'Write-ImageSentinel')) {
            Assert-True ($exported -notcontains $forbidden) "$forbidden must never be re-exported by the agent client"
        }
    }

    It 'takes the operator pin ahead of anything it could discover' {
        $plan = Get-FakeAgentPlan
        $agent = Get-FakeAgent -Plan $plan
        $savedPin = Save-YurunaTestEnvironment -Name 'YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE'
        $savedCache = Save-YurunaTestEnvironment -Name 'YURUNA_CACHING_PROXY_SERVICE_IP'
        try {
            $env:YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE = $agent.BaseUrl
            $env:YURUNA_CACHING_PROXY_SERVICE_IP = ''
            Assert-StringEqual $agent.BaseUrl (Resolve-DownloadAgentEndpoint -Refresh) -Because 'the pin is the operator escape hatch and must win'
            Assert-True (@($plan.Requests) -contains 'GET /healthz') 'the pinned candidate is proved with a /healthz probe, not believed'
        } finally {
            Restore-YurunaTestEnvironment -Saved $savedPin
            Restore-YurunaTestEnvironment -Saved $savedCache
            Close-FakeAgent -Agent $agent
        }
    }

    It 'accepts a bare address and a published non-default port alike' {
        $plan = Get-FakeAgentPlan
        $agent = Get-FakeAgent -Plan $plan
        $savedPin = Save-YurunaTestEnvironment -Name 'YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE'
        try {
            # A Shared-NAT Mac publishes http://<mac-lan-ip>:8082/, so the port
            # has to survive normalization; a driver's Get-VMIP hands over a bare
            # address, which has to acquire a scheme.
            $port = ([System.Uri]$agent.BaseUrl).Port
            $env:YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE = "http://127.0.0.1:$port/"
            Assert-StringEqual "http://127.0.0.1:$port" (Resolve-DownloadAgentEndpoint -Refresh) -Because 'a trailing slash is trimmed, the port is kept'
        } finally {
            Restore-YurunaTestEnvironment -Saved $savedPin
            Close-FakeAgent -Agent $agent
        }
    }

    It 'looks up the local download agent by its recorded Syzygy VM name' {
        $runtimeDir = Join-Path $TestDrive 'syzygy-runtime'
        $null = New-Item -ItemType Directory -Path $runtimeDir
        $vmName = 'yuruna-download-agent-42'
        [void](Write-DownloadAgentMarker -RuntimeDir $runtimeDir -Active $true -VMName $vmName)
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR', 'YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE', 'YURUNA_CACHING_PROXY_SERVICE_IP'
        try {
            $env:YURUNA_RUNTIME_DIR = $runtimeDir
            $env:YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE = ''
            $env:YURUNA_CACHING_PROXY_SERVICE_IP = ''
            InModuleScope Yuruna.DownloadAgent -Parameters @{ ExpectedName = $vmName } {
                param($ExpectedName)
                function Get-VMIP { param($VMName) "http://$VMName" }
                (Get-DownloadAgentEndpointCandidate).BaseUrl | Should -BeExactly "http://$ExpectedName"
            }
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
    }

    It 'discards a candidate that does not pass /healthz' {
        $plan = Get-FakeAgentPlan
        $plan.HealthStatus = 503
        $agent = Get-FakeAgent -Plan $plan
        $savedPin = Save-YurunaTestEnvironment -Name 'YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE'
        $savedCache = Save-YurunaTestEnvironment -Name 'YURUNA_CACHING_PROXY_SERVICE_IP'
        try {
            $env:YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE = $agent.BaseUrl
            $env:YURUNA_CACHING_PROXY_SERVICE_IP = ''
            # Something IS listening there -- it just is not a working agent.
            # Believing the address anyway is how a cycle spends its timeouts on
            # a service that cannot answer.
            Assert-StringEqual '' (Resolve-DownloadAgentEndpoint -Refresh) -Because 'a listening socket is not an agent'
        } finally {
            Restore-YurunaTestEnvironment -Saved $savedPin
            Restore-YurunaTestEnvironment -Saved $savedCache
            Close-FakeAgent -Agent $agent
        }
    }

    It 'collapses every failure shape to an empty string instead of throwing' {
        $savedPin = Save-YurunaTestEnvironment -Name 'YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE'
        $savedCache = Save-YurunaTestEnvironment -Name 'YURUNA_CACHING_PROXY_SERVICE_IP'
        try {
            $env:YURUNA_CACHING_PROXY_SERVICE_IP = ''

            # Nothing pinned, no driver loaded, no proxy known: every rung is
            # absent, which is a supported state and not an error.
            $env:YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE = ''
            Assert-StringEqual '' (Resolve-DownloadAgentEndpoint -Refresh) -Because 'no rung resolves anything'

            # A pin that outlived its service: bind a port only to learn the
            # address, then release it.
            $dead = Get-FakeAgent -Plan (Get-FakeAgentPlan)
            $deadUrl = $dead.BaseUrl
            Close-FakeAgent -Agent $dead
            $env:YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE = $deadUrl
            Assert-StringEqual '' (Resolve-DownloadAgentEndpoint -Refresh) -Because 'a refused connection is no agent'

            foreach ($garbage in @('not a url at all', 'ftp://10.0.0.9', 'nonsense://x', '://')) {
                $env:YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE = $garbage
                Assert-StringEqual '' (Resolve-DownloadAgentEndpoint -Refresh) -Because "'$garbage' cannot become an endpoint, and must not become an exception either"
            }

            # A proxy claim pointing at nothing: the aggregator lookup fails and
            # the ladder simply runs out of rungs.
            $env:YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE = ''
            $env:YURUNA_CACHING_PROXY_SERVICE_IP = '127.0.0.1'
            Assert-StringEqual '' (Resolve-FakePoolAgentEndpoint -Port ([uri]$deadUrl).Port) `
                -Because 'an aggregator that is not there contributes nothing'
        } finally {
            Restore-YurunaTestEnvironment -Saved $savedPin
            Restore-YurunaTestEnvironment -Saved $savedCache
        }
    }

    It 'memoizes the answer for the process and re-walks the ladder only on -Refresh' {
        $plan = Get-FakeAgentPlan
        $agent = Get-FakeAgent -Plan $plan
        $savedPin = Save-YurunaTestEnvironment -Name 'YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE'
        $savedCache = Save-YurunaTestEnvironment -Name 'YURUNA_CACHING_PROXY_SERVICE_IP'
        try {
            $env:YURUNA_CACHING_PROXY_SERVICE_IP = ''
            $env:YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE = $agent.BaseUrl
            Assert-StringEqual $agent.BaseUrl (Resolve-DownloadAgentEndpoint -Refresh)
            $probes = @($plan.Requests | Where-Object { $_ -eq 'GET /healthz' }).Count

            $env:YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE = ''
            Assert-StringEqual $agent.BaseUrl (Resolve-DownloadAgentEndpoint) -Because 'a Save-YurunaVMImage run asks once per family and must not re-walk the ladder each time'
            Assert-StringEqual $probes (@($plan.Requests | Where-Object { $_ -eq 'GET /healthz' }).Count) -Because 'the memoized answer costs no probe'

            Assert-StringEqual '' (Resolve-DownloadAgentEndpoint -Refresh) -Because '-Refresh is what re-resolves'
        } finally {
            Restore-YurunaTestEnvironment -Saved $savedPin
            Restore-YurunaTestEnvironment -Saved $savedCache
            Close-FakeAgent -Agent $agent
        }
    }

    It 'honors the address the pool advertises, port and all' {
        $agentPlan = Get-FakeAgentPlan
        $agent = Get-FakeAgent -Plan $agentPlan
        $aggregatorPlan = Get-FakeAgentPlan
        $aggregatorPlan.MetadataStatus = 200
        $aggregatorPlan.MetadataJson = (@{
            area   = 'download-agent-service'
            host   = '127.0.0.1'
            target = "$($agent.BaseUrl)/"
            source = 'announce'
        } | ConvertTo-Json -Compress)
        $aggregator = Get-FakeAgent -Plan $aggregatorPlan
        $savedPin = Save-YurunaTestEnvironment -Name 'YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE'
        $savedCache = Save-YurunaTestEnvironment -Name 'YURUNA_CACHING_PROXY_SERVICE_IP'
        try {
            $env:YURUNA_EXTENSION_HOST_DOWNLOAD_AGENT_SERVICE = ''
            $env:YURUNA_CACHING_PROXY_SERVICE_IP = '127.0.0.1'
            # The advertised target carries the port; assuming :80 would reach
            # nothing on a Shared-NAT Mac, which publishes :8082.
            Assert-StringEqual $agent.BaseUrl (Resolve-FakePoolAgentEndpoint -Port ([uri]$aggregator.BaseUrl).Port) `
                -Because 'the advertised target is used verbatim'
            Assert-True (@($aggregatorPlan.Requests) -contains 'GET /api/v1/extension-hosts?area=download-agent-service') `
                "the pool is asked by area; saw: $(@($aggregatorPlan.Requests) -join ' | ')"
        } finally {
            Restore-YurunaTestEnvironment -Saved $savedPin
            Restore-YurunaTestEnvironment -Saved $savedCache
            Close-FakeAgent -Agent $aggregator
            Close-FakeAgent -Agent $agent
        }
    }
}

Describe 'Yuruna.DownloadAgent metadata read' {

    It 'returns the catalog entry the agent published' {
        $bytes = Get-FakeArtifactByte -Length 4096
        $sha = Get-FakeArtifactHash -Bytes $bytes
        $plan = Get-FakeAgentPlan
        $agent = Get-FakeAgent -Plan $plan
        try {
            $entry = Get-FakeCatalogEntry -BaseUrl $agent.BaseUrl -Filename 'ubuntu-26.04.1-live-server-amd64.iso' -ByteCount $bytes.Length -Sha256 $sha
            $plan.MetadataStatus = 200
            $plan.MetadataJson = (@{ ok = $true; image = $entry } | ConvertTo-Json -Depth 6 -Compress)

            # 'host.ubuntu.kvm' on purpose: Get-HostPlatform answers the prefixed
            # form and a caller may hand over either vocabulary.
            $meta = Get-DownloadAgentImageMetadata -BaseUrl $agent.BaseUrl -HostPlatform 'host.ubuntu.kvm' `
                -ImageKey 'guest.ubuntu.server.26' -Arch 'amd64'
            Assert-True ($null -ne $meta) 'a 200 with an image yields the entry'
            Assert-StringEqual 'ubuntu-26.04.1-live-server-amd64.iso' $meta.upstreamFilename
            Assert-StringEqual $sha $meta.sha256
            Assert-True (@($plan.Requests) -contains 'GET /api/v1/images/ubuntu.kvm/guest.ubuntu.server.26?arch=amd64&variant=stable') `
                "the request carries the stripped host platform plus arch and variant; saw: $(@($plan.Requests) -join ' | ')"
        } finally { Close-FakeAgent -Agent $agent }
    }

    It 'answers nothing at all for every shape that is not an entry, without throwing' {
        $plan = Get-FakeAgentPlan
        $agent = Get-FakeAgent -Plan $plan
        try {
            $plan.MetadataStatus = 404
            Assert-True ($null -eq (Get-DownloadAgentImageMetadata -BaseUrl $agent.BaseUrl -HostPlatform 'ubuntu.kvm' `
                -ImageKey 'guest.ubuntu.server.26' -Arch 'amd64')) 'a 404 is no entry'
            $plan.MetadataStatus = 503
            Assert-True ($null -eq (Get-DownloadAgentImageMetadata -BaseUrl $agent.BaseUrl -HostPlatform 'ubuntu.kvm' `
                -ImageKey 'guest.ubuntu.server.26' -Arch 'amd64')) 'an unmounted pool is no entry'
            Assert-True ($null -eq (Get-DownloadAgentImageMetadata -BaseUrl '' -HostPlatform 'ubuntu.kvm' `
                -ImageKey 'guest.ubuntu.server.26' -Arch 'amd64')) 'no endpoint is no entry'
            Assert-True ($null -eq (Get-DownloadAgentImageMetadata -BaseUrl $agent.BaseUrl -HostPlatform 'freebsd.bhyve' `
                -ImageKey 'guest.ubuntu.server.26' -Arch 'amd64')) 'a host platform the pool cannot be keyed by is refused before the wire'
        } finally { Close-FakeAgent -Agent $agent }
    }
}

Describe 'Yuruna.DownloadAgent image request' {

    It 'skips when the agent says the local copy IS the current artifact' {
        $bytes = Get-FakeArtifactByte -Length 4096
        $sha = Get-FakeArtifactHash -Bytes $bytes
        $plan = Get-FakeAgentPlan
        $plan.FileBytes = $bytes
        $agent = Get-FakeAgent -Plan $plan
        $staging = Join-Path (Get-DownloadAgentScratchDirectory) 'skip.iso'
        Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue
        try {
            $entry = Get-FakeCatalogEntry -BaseUrl $agent.BaseUrl -Filename 'ubuntu-26.04.1-live-server-amd64.iso' -ByteCount $bytes.Length -Sha256 $sha
            [void]$plan.EnsureQueue.Add(@{ Status = 200; Json = (Get-FakeEnsureJson -State 'ready' -Image $entry -LocalCurrent) })

            $result = Request-DownloadAgentImage -BaseUrl $agent.BaseUrl -HostPlatform 'ubuntu.kvm' `
                -ImageKey 'guest.ubuntu.server.26' -Arch 'amd64' `
                -LocalFilename 'ubuntu-26.04.1-live-server-amd64.iso' -LocalByteCount $bytes.Length `
                -StagingPath $staging

            Assert-StringEqual 'skipped' $result.outcome -Because 'matching bytes are never re-fetched'
            Assert-True (-not (Test-Path -LiteralPath $staging)) 'a skip moves no bytes at all'
            Assert-True (@($plan.Requests | Where-Object { $_ -match '/file/' }).Count -eq 0) 'the byte route is never touched on a skip'
            # The fingerprint deliberately carries no hash: the 4-line sentinel
            # has none, and hashing a multi-GB local artifact to ask a question
            # costs more than the download the question avoids.
            $sent = $plan.LastEnsureBody | ConvertFrom-Json
            Assert-StringEqual 'ubuntu-26.04.1-live-server-amd64.iso' $sent.filename
            Assert-StringEqual $bytes.Length $sent.byteCount
            Assert-StringEqual '' ([string]$sent.sha256) -Because 'filename + byte count is exactly the agent fallback comparison'
        } finally { Close-FakeAgent -Agent $agent }
    }

    It 'still skips when the entry is stale and a refresh is already running' {
        $bytes = Get-FakeArtifactByte -Length 4096
        $sha = Get-FakeArtifactHash -Bytes $bytes
        $plan = Get-FakeAgentPlan
        $plan.FileBytes = $bytes
        $agent = Get-FakeAgent -Plan $plan
        $staging = Join-Path (Get-DownloadAgentScratchDirectory) 'stale-skip.iso'
        Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue
        try {
            $entry = Get-FakeCatalogEntry -BaseUrl $agent.BaseUrl -Filename 'ubuntu-26.04.1-live-server-amd64.iso' -ByteCount $bytes.Length -Sha256 $sha
            $entry['state'] = 'stale'
            [void]$plan.EnsureQueue.Add(@{ Status = 200; Json = (Get-FakeEnsureJson -State 'ready' -Image $entry -LocalCurrent -Stale -RefreshInFlight) })

            $result = Request-DownloadAgentImage -BaseUrl $agent.BaseUrl -HostPlatform 'ubuntu.kvm' `
                -ImageKey 'guest.ubuntu.server.26' -Arch 'amd64' `
                -LocalFilename 'ubuntu-26.04.1-live-server-amd64.iso' -LocalByteCount $bytes.Length `
                -StagingPath $staging

            # The skip condition is "these ARE the current bytes", deliberately
            # independent of freshness age: a host must never wait on -- or
            # re-download after -- a refresh of bytes it already holds. It picks
            # the new generation up on its next start.
            Assert-StringEqual 'skipped' $result.outcome -Because 'staleness must not force a host to wait on a refresh'
            Assert-True (-not (Test-Path -LiteralPath $staging)) 'a stale skip moves no bytes either'
            Assert-True (@($plan.Requests | Where-Object { $_ -match '/file/' }).Count -eq 0) 'no byte fetch on a stale skip'
        } finally { Close-FakeAgent -Agent $agent }
    }

    It 'polls a 202 until it turns ready, then fetches and verifies the bytes' {
        $bytes = Get-FakeArtifactByte -Length 65536
        $sha = Get-FakeArtifactHash -Bytes $bytes
        $plan = Get-FakeAgentPlan
        $plan.FileBytes = $bytes
        $agent = Get-FakeAgent -Plan $plan
        $staging = Join-Path (Get-DownloadAgentScratchDirectory) 'polled.iso'
        try {
            $entry = Get-FakeCatalogEntry -BaseUrl $agent.BaseUrl -Filename 'ubuntu-26.04.1-live-server-amd64.iso' -ByteCount $bytes.Length -Sha256 $sha
            [void]$plan.EnsureQueue.Add(@{ Status = 202; Json = (Get-FakeEnsureJson -State 'downloading' -RefreshInFlight -BytesDone 0 -BytesTotal $bytes.Length) })
            [void]$plan.EnsureQueue.Add(@{ Status = 202; Json = (Get-FakeEnsureJson -State 'downloading' -RefreshInFlight -BytesDone ([int64]($bytes.Length / 2)) -BytesTotal $bytes.Length) })
            [void]$plan.EnsureQueue.Add(@{ Status = 200; Json = (Get-FakeEnsureJson -State 'ready' -Image $entry) })

            $result = Request-DownloadAgentImage -BaseUrl $agent.BaseUrl -HostPlatform 'ubuntu.kvm' `
                -ImageKey 'guest.ubuntu.server.26' -Arch 'amd64' -StagingPath $staging -DeadlineSeconds 120

            Assert-StringEqual 'downloaded' $result.outcome -Because "expected a completed fetch, error was: $($result.error)"
            Assert-True (Test-Path -LiteralPath $staging) 'the bytes land at the staging path the caller named'
            Assert-StringEqual $bytes.Length ((Get-Item -LiteralPath $staging).Length)
            Assert-StringEqual $sha ((Get-FileHash -LiteralPath $staging -Algorithm SHA256).Hash.ToLowerInvariant())
            Assert-True (@($plan.Requests | Where-Object { $_ -match '/ensure' }).Count -ge 3) 'the client polls rather than giving up on the first 202'
            # The byte route takes no query parameters; recomposing the URL with
            # an arch would 400 every fetch.
            Assert-True (@($plan.Requests) -contains "GET $($entry.fileUrl)") `
                "the advertised fileUrl is used verbatim; saw: $(@($plan.Requests) -join ' | ')"
        } finally {
            Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue
            Close-FakeAgent -Agent $agent
        }
    }

    It 'allows the full transfer interval after waiting for the agent to prepare an image' {
        $plan = Get-FakeAgentPlan
        $plan.FileBytes = Get-FakeArtifactByte -Length 65536
        $plan.FileDelaySeconds = 3
        $agent = Get-FakeAgent -Plan $plan
        $staging = Join-Path (Get-DownloadAgentScratchDirectory) 'prepared.iso'
        try {
            $sha = Get-FakeArtifactHash -Bytes $plan.FileBytes
            $entry = Get-FakeCatalogEntry -BaseUrl $agent.BaseUrl -Filename 'prepared.iso' -ByteCount $plan.FileBytes.Length -Sha256 $sha
            # The first poll waits two seconds. Each phase fits in four seconds, together they do not.
            [void]$plan.EnsureQueue.Add(@{ Status = 202; Json = (Get-FakeEnsureJson -State 'downloading' -RefreshInFlight) })
            [void]$plan.EnsureQueue.Add(@{ Status = 200; Json = (Get-FakeEnsureJson -State 'ready' -Image $entry) })
            $result = Request-DownloadAgentImage -BaseUrl $agent.BaseUrl -HostPlatform 'ubuntu.kvm' `
                -ImageKey 'guest.ubuntu.server.26' -Arch 'amd64' -StagingPath $staging -DeadlineSeconds 4
            Assert-StringEqual 'downloaded' $result.outcome -Because $result.error
            Assert-StringEqual $sha ((Get-FileHash -LiteralPath $staging -Algorithm SHA256).Hash.ToLowerInvariant())
        } finally {
            Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue
            Close-FakeAgent -Agent $agent
        }
    }

    It 'resumes a short transfer with a Range request instead of starting over' {
        $bytes = Get-FakeArtifactByte -Length 65536
        $sha = Get-FakeArtifactHash -Bytes $bytes
        $plan = Get-FakeAgentPlan
        $plan.FileBytes = $bytes
        $plan.TruncateFirstFileResponse = $true
        $agent = Get-FakeAgent -Plan $plan
        $staging = Join-Path (Get-DownloadAgentScratchDirectory) 'resumed.iso'
        try {
            $entry = Get-FakeCatalogEntry -BaseUrl $agent.BaseUrl -Filename 'ubuntu-26.04.1-live-server-amd64.iso' -ByteCount $bytes.Length -Sha256 $sha
            [void]$plan.EnsureQueue.Add(@{ Status = 200; Json = (Get-FakeEnsureJson -State 'ready' -Image $entry) })

            $result = Request-DownloadAgentImage -BaseUrl $agent.BaseUrl -HostPlatform 'ubuntu.kvm' `
                -ImageKey 'guest.ubuntu.server.26' -Arch 'amd64' -StagingPath $staging -DeadlineSeconds 120

            # Restarting a multi-GB artifact because the last 10% went missing is
            # the failure this avoids: the second request asks only for the rest.
            Assert-StringEqual 'downloaded' $result.outcome -Because "expected a resumed fetch, error was: $($result.error)"
            Assert-StringEqual $sha ((Get-FileHash -LiteralPath $staging -Algorithm SHA256).Hash.ToLowerInvariant()) `
                -Because 'the resumed halves join into the original artifact, not two spliced copies'
            Assert-StringEqual 2 (@($plan.Requests | Where-Object { $_ -match '/file/' }).Count) -Because 'exactly one resume, not a restart loop'
        } finally {
            Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue
            Close-FakeAgent -Agent $agent
        }
    }

    It 'refuses bytes whose hash does not match the metadata, and leaves nothing behind' {
        $bytes = Get-FakeArtifactByte -Length 8192
        $wrongSha = Get-FakeArtifactHash -Bytes (Get-FakeArtifactByte -Length 8191)
        $plan = Get-FakeAgentPlan
        $plan.FileBytes = $bytes
        $agent = Get-FakeAgent -Plan $plan
        $staging = Join-Path (Get-DownloadAgentScratchDirectory) 'mismatch.iso'
        try {
            $entry = Get-FakeCatalogEntry -BaseUrl $agent.BaseUrl -Filename 'ubuntu-26.04.1-live-server-amd64.iso' -ByteCount $bytes.Length -Sha256 $wrongSha
            [void]$plan.EnsureQueue.Add(@{ Status = 200; Json = (Get-FakeEnsureJson -State 'ready' -Image $entry) })

            $result = Request-DownloadAgentImage -BaseUrl $agent.BaseUrl -HostPlatform 'ubuntu.kvm' `
                -ImageKey 'guest.ubuntu.server.26' -Arch 'amd64' -StagingPath $staging -DeadlineSeconds 120

            Assert-True ($result.outcome -ne 'downloaded') "unverified bytes are never reported as downloaded; got '$($result.outcome)'"
            Assert-StringEqual 'failed' $result.outcome -Because 'a hash that does not match is a definite negative verdict, not an absent agent'
            # A caller that only tests for the file would otherwise promote it.
            Assert-True (-not (Test-Path -LiteralPath $staging)) 'the bogus artifact is deleted rather than left for the promote path'
            Assert-True ($result.error -match 'SHA-256 mismatch') "the error names the mismatch; got '$($result.error)'"
            $result.failureClass | Should -BeExactly 'source_integrity'
        } finally {
            Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue
            Close-FakeAgent -Agent $agent
        }
    }

    It 'reports unavailable for a pool that is not mounted and for an image it does not serve' {
        $plan = Get-FakeAgentPlan
        $agent = Get-FakeAgent -Plan $plan
        $staging = Join-Path (Get-DownloadAgentScratchDirectory) 'unavailable.iso'
        try {
            [void]$plan.EnsureQueue.Add(@{ Status = 503; Json = '{"ok":false,"state":"unavailable","reason":"pool-unavailable"}' })
            $unmounted = Request-DownloadAgentImage -BaseUrl $agent.BaseUrl -HostPlatform 'ubuntu.kvm' `
                -ImageKey 'guest.ubuntu.server.26' -Arch 'amd64' -StagingPath $staging -DeadlineSeconds 30
            Assert-StringEqual 'unavailable' $unmounted.outcome -Because 'a 503 sends the caller back to the path it already had'
            Assert-True ($unmounted.error -match 'pool-unavailable') "the machine-readable reason is carried through; got '$($unmounted.error)'"

            $plan.EnsureQueue.Clear()
            [void]$plan.EnsureQueue.Add(@{ Status = 404; Json = '{"ok":false,"state":"unsupported","reason":"unsupported-image"}' })
            $unsupported = Request-DownloadAgentImage -BaseUrl $agent.BaseUrl -HostPlatform 'ubuntu.kvm' `
                -ImageKey 'guest.windows.11' -Arch 'amd64' -StagingPath $staging -DeadlineSeconds 30
            Assert-StringEqual 'unavailable' $unsupported.outcome -Because 'a family the agent has no resolver for is not a failure'

            Assert-StringEqual 'unavailable' (Request-DownloadAgentImage -BaseUrl '' -HostPlatform 'ubuntu.kvm' `
                -ImageKey 'guest.ubuntu.server.26' -Arch 'amd64' -StagingPath $staging).outcome -Because 'no endpoint is the commonest case of all'
            Assert-True (-not (Test-Path -LiteralPath $staging)) 'nothing was staged on any of those paths'
        } finally {
            Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue
            Close-FakeAgent -Agent $agent
        }
    }

    It 'carries the agent''s reason and hand-download folder out of a 404 for a family it cannot resolve' {
        # Ensure answers such a family exactly as it answers an unsupported
        # one; only the plain image route's record says why, and where an
        # operator can drop the artifact for every host.
        $plan = Get-FakeAgentPlan
        $agent = Get-FakeAgent -Plan $plan
        $staging = Join-Path (Get-DownloadAgentScratchDirectory) 'reason.iso'
        $folder = '//ypool-nas/work/pool/images/ubuntu.kvm/guest.windows.11/manual/amd64.stable'
        $reason = 'Fido failed: exit status 3 (Error: Sentinel marked this request as rejected.)'
        try {
            [void]$plan.EnsureQueue.Add(@{ Status = 404; Json = '{"ok":false,"state":"unsupported","reason":"unsupported-image","image":{"hostPlatform":"","imageKey":"","state":""}}' })
            $plan.MetadataStatus = 404
            $plan.MetadataJson = (@{ ok = $false; error = 'no pool entry for ubuntu.kvm/guest.windows.11/amd64/stable'; image = [ordered]@{
                hostPlatform = 'ubuntu.kvm'; imageKey = 'guest.windows.11'; arch = 'amd64'; variant = 'stable'
                state = 'unavailable'; supported = $true; bestEffort = $true; unavailableReason = $reason
                manualFallback = [ordered]@{
                    pageUrl = 'https://www.microsoft.com/en-us/software-download/windows11'
                    selections = @('Windows 11 (multi-edition ISO for x64 devices)', 'English')
                    folder = $folder
                }
            } } | ConvertTo-Json -Depth 6 -Compress)

            $result = Request-DownloadAgentImage -BaseUrl $agent.BaseUrl -HostPlatform 'ubuntu.kvm' `
                -ImageKey 'guest.windows.11' -Arch 'amd64' -StagingPath $staging -DeadlineSeconds 30

            Assert-StringEqual 'unavailable' $result.outcome -Because 'the caller still takes its own path'
            Assert-StringEqual $reason $result.unavailableReason -Because 'the agent''s own reason reaches the operator'
            Assert-StringEqual $folder $result.manualFallbackFolder -Because 'the drop folder the agent adopts from reaches the operator'
            Assert-True (@($plan.Requests) -contains 'GET /api/v1/images/ubuntu.kvm/guest.windows.11?arch=amd64&variant=stable') `
                "the record is read from the plain image route; saw: $(@($plan.Requests) -join ' | ')"
            Assert-True (-not (Test-Path -LiteralPath $staging)) 'nothing was staged'
        } finally {
            Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue
            Close-FakeAgent -Agent $agent
        }
    }

    It 'reports refused media from ensure immediately and fetches it on the next scheduled request' {
        $plan = Get-FakeAgentPlan
        $agent = Get-FakeAgent -Plan $plan
        $plan.FileBytes = Get-FakeArtifactByte
        $request = @{ BaseUrl=$agent.BaseUrl; HostPlatform='ubuntu.kvm'; ImageKey='guest.windows.11'
            Arch='amd64'; StagingPath=(Join-Path $TestDrive 'windows.iso') }
        try {
            $folder = '//nas/work/guest.windows.11/manual/amd64.stable'
            $refused = @{ hostPlatform='ubuntu.kvm'; imageKey='guest.windows.11'; arch='amd64'; variant='stable'
                state='unavailable'; windowsRefusedUntilUtc=[datetime]::UtcNow.AddMinutes(10).ToString('o')
                manualFallback=@{folder=$folder} }
            $json = @{ state='unsupported'; reason='unsupported-image'; image=$refused } | ConvertTo-Json -Compress -Depth 5
            [void]$plan.EnsureQueue.Add(@{ Status=404; Json=$json })
            $ready = Get-FakeCatalogEntry -BaseUrl $agent.BaseUrl -Filename 'Win11.iso' -ByteCount $plan.FileBytes.Length `
                -Sha256 (Get-FakeArtifactHash -Bytes $plan.FileBytes)
            $ready.imageKey = 'guest.windows.11'
            [void]$plan.EnsureQueue.Add(@{ Status=200; Json=(Get-FakeEnsureJson -State ready -Image $ready) })
            $first = Request-DownloadAgentImage @request
            $first.windowsRefused | Should -BeTrue
            $first.manualFallbackFolder | Should -BeExactly $folder
            $plan.Requests.Count | Should -Be 1
            (Request-DownloadAgentImage @request).outcome | Should -BeExactly 'downloaded'
        } finally { Close-FakeAgent -Agent $agent }
    }
    It 'defers a host Fido request only for an unexpired Microsoft refusal for the requested Windows image' {
        $plan = Get-FakeAgentPlan
        $agent = Get-FakeAgent -Plan $plan
        $plan.MetadataStatus = 404
        $staging = Join-Path (Get-DownloadAgentScratchDirectory) 'refusal.iso'
        try {
            foreach ($case in 'matching', 'other-arch', 'expired', 'old-agent', 'malformed') {
                $image = @{
                    hostPlatform = 'macos.utm'; imageKey = 'guest.windows.11'; arch = 'arm64'; variant = 'stable'
                    state = 'unavailable'; unavailableReason = 'Fido failed: exit status 3 (Error: Sentinel marked this request as rejected.)'
                    windowsRefusedUntilUtc = [datetime]::UtcNow.AddMinutes(3).ToString('o')
                }
                switch ($case) {
                    'other-arch' { $image.arch = 'amd64' }
                    'expired' { $image.windowsRefusedUntilUtc = [datetime]::UtcNow.AddMinutes(-1).ToString('o') }
                    'old-agent' { $image.Remove('windowsRefusedUntilUtc') }
                    'malformed' { $image.windowsRefusedUntilUtc = 'not a date' }
                }
                [void]$plan.EnsureQueue.Add(@{ Status = 404; Json = '{"ok":false,"state":"unsupported","reason":"unsupported-image"}' })
                $plan.MetadataJson = @{ image = $image } | ConvertTo-Json -Depth 5 -Compress
                $result = Request-DownloadAgentImage -BaseUrl $agent.BaseUrl -HostPlatform 'macos.utm' `
                    -ImageKey 'guest.windows.11' -Arch 'arm64' -StagingPath $staging -DeadlineSeconds 30
                $result.windowsRefused | Should -Be ($case -eq 'matching') -Because $case
            }
        } finally {
            Close-FakeAgent -Agent $agent
        }
    }

    It 'leaves the reason and folder empty when the agent names neither' {
        $plan = Get-FakeAgentPlan
        $agent = Get-FakeAgent -Plan $plan
        $staging = Join-Path (Get-DownloadAgentScratchDirectory) 'no-reason.iso'
        try {
            [void]$plan.EnsureQueue.Add(@{ Status = 404; Json = '{"ok":false,"state":"unsupported","reason":"unsupported-image"}' })
            $plan.MetadataStatus = 404
            $plan.MetadataJson = '{"ok":false,"error":"no pool entry","image":{"imageKey":"guest.windows.11","state":"absent"}}'
            $named = Request-DownloadAgentImage -BaseUrl $agent.BaseUrl -HostPlatform 'ubuntu.kvm' `
                -ImageKey 'guest.windows.11' -Arch 'amd64' -StagingPath $staging -DeadlineSeconds 30
            Assert-StringEqual 'unavailable' $named.outcome
            Assert-True ($named.ContainsKey('unavailableReason') -and $named.ContainsKey('manualFallbackFolder')) 'the result keeps one shape'
            Assert-StringEqual '' $named.unavailableReason -Because 'a record with no reason names none'
            Assert-StringEqual '' $named.manualFallbackFolder -Because 'a record with no fallback names no folder'

            $plan.MetadataJson = '{"ok":false,"error":"no route"}'
            $bare = Request-DownloadAgentImage -BaseUrl $agent.BaseUrl -HostPlatform 'ubuntu.kvm' `
                -ImageKey 'guest.windows.11' -Arch 'amd64' -StagingPath $staging -DeadlineSeconds 30
            Assert-StringEqual 'unavailable' $bare.outcome
            Assert-StringEqual '' $bare.unavailableReason -Because 'an answer with no record names no reason'
            Assert-StringEqual '' $bare.manualFallbackFolder -Because 'an answer with no record names no folder'
        } finally {
            Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue
            Close-FakeAgent -Agent $agent
        }
    }

    It 'keeps an agent integrity verdict and rejects unknown classes' {
        $plan = Get-FakeAgentPlan
        $agent = Get-FakeAgent -Plan $plan
        try {
            foreach ($class in 'source_integrity', 'injected') {
                $json = @{ state='failed'; failureClass=$class; error='fixture' } | ConvertTo-Json -Compress
                [void]$plan.EnsureQueue.Add(@{ Status=200; Json=$json })
            }
            foreach ($expected in 'source_integrity', 'network_timeout') {
                $r = Request-DownloadAgentImage -BaseUrl $agent.BaseUrl -HostPlatform 'ubuntu.kvm' `
                    -ImageKey 'guest.ubuntu.server.26' -Arch amd64 -StagingPath (Join-Path $TestDrive 'fixture.iso')
                $r.failureClass | Should -BeExactly $expected
            }
        } finally { Close-FakeAgent -Agent $agent }
    }
    It 'reports a failed agent download as failed, not as an absent agent' {
        $plan = Get-FakeAgentPlan
        $agent = Get-FakeAgent -Plan $plan
        $staging = Join-Path (Get-DownloadAgentScratchDirectory) 'failed.iso'
        try {
            [void]$plan.EnsureQueue.Add(@{ Status = 200; Json = (Get-FakeEnsureJson -State 'failed' -ErrorText 'origin probe releases.ubuntu.com: dial tcp i/o timeout') })
            $result = Request-DownloadAgentImage -BaseUrl $agent.BaseUrl -HostPlatform 'ubuntu.kvm' `
                -ImageKey 'guest.ubuntu.server.26' -Arch 'amd64' -StagingPath $staging -DeadlineSeconds 30
            Assert-StringEqual 'failed' $result.outcome
            Assert-True ($result.error -match 'i/o timeout') "the agent's own error is surfaced; got '$($result.error)'"
        } finally {
            Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue
            Close-FakeAgent -Agent $agent
        }
    }

    It 'refuses an artifact of a shape the caller cannot stage, before moving any bytes' {
        # The Amazon Linux 2023 case: the publisher's `hyperv` platform is
        # x86-64 only, so an ARM64 Hyper-V host takes the ARM64 qcow2 and
        # converts it. An agent that answers that identity with the x86-64
        # .vhdx.zip hands a zip to a qcow2 converter, and the SHA-256 gate
        # would pass -- it proves the agent served the artifact it described,
        # not that the artifact is the one the host asked for.
        $bytes = Get-FakeArtifactByte -Length 8192
        $sha = Get-FakeArtifactHash -Bytes $bytes
        $plan = Get-FakeAgentPlan
        $plan.FileBytes = $bytes
        $agent = Get-FakeAgent -Plan $plan
        $staging = Join-Path (Get-DownloadAgentScratchDirectory) 'shape.qcow2'
        Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue
        try {
            $wrong = 'al2023-hyperv-2023.12.20260817.0-kernel-6.1-x86_64.xfs.gpt.vhdx.zip'
            $entry = Get-FakeCatalogEntry -BaseUrl $agent.BaseUrl -Filename $wrong -ByteCount $bytes.Length -Sha256 $sha
            [void]$plan.EnsureQueue.Add(@{ Status = 200; Json = (Get-FakeEnsureJson -State 'ready' -Image $entry) })

            $result = Request-DownloadAgentImage -BaseUrl $agent.BaseUrl -HostPlatform 'windows.hyper-v' `
                -ImageKey 'guest.amazon.linux.2023' -Arch 'arm64' -StagingPath $staging `
                -ExpectedFilenamePattern '\.qcow2$' -DeadlineSeconds 30

            Assert-StringEqual 'failed' $result.outcome -Because 'an agent naming the wrong platform is a broken agent, not an absent one'
            Assert-True ($result.error -match [regex]::Escape($wrong)) "the error names the artifact that was refused; got '$($result.error)'"
            Assert-True (@($plan.Requests | Where-Object { $_ -match '/file/' }).Count -eq 0) `
                'the refusal happens before the transfer, not after gigabytes have moved'
            Assert-True (-not (Test-Path -LiteralPath $staging)) 'nothing reaches the staging path the converter reads'
        } finally {
            Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue
            Close-FakeAgent -Agent $agent
        }
    }

    It 'refuses to skip against a pooled artifact of the wrong shape' {
        # "Current" is measured against the agent's own entry, so an entry built
        # from the wrong platform makes the host copy that matches it wrong too.
        # Refusing the skip is what sends the caller to the origin path, where
        # the source URL comparison downloads the artifact it actually wants.
        $bytes = Get-FakeArtifactByte -Length 4096
        $sha = Get-FakeArtifactHash -Bytes $bytes
        $plan = Get-FakeAgentPlan
        $plan.FileBytes = $bytes
        $agent = Get-FakeAgent -Plan $plan
        $staging = Join-Path (Get-DownloadAgentScratchDirectory) 'shape-skip.qcow2'
        Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue
        try {
            $wrong = 'al2023-hyperv-2023.12.20260817.0-kernel-6.1-x86_64.xfs.gpt.vhdx.zip'
            $entry = Get-FakeCatalogEntry -BaseUrl $agent.BaseUrl -Filename $wrong -ByteCount $bytes.Length -Sha256 $sha
            [void]$plan.EnsureQueue.Add(@{ Status = 200; Json = (Get-FakeEnsureJson -State 'ready' -Image $entry -LocalCurrent) })

            $result = Request-DownloadAgentImage -BaseUrl $agent.BaseUrl -HostPlatform 'windows.hyper-v' `
                -ImageKey 'guest.amazon.linux.2023' -Arch 'arm64' `
                -LocalFilename $wrong -LocalByteCount $bytes.Length -StagingPath $staging `
                -ExpectedFilenamePattern '\.qcow2$' -DeadlineSeconds 30

            Assert-StringEqual 'failed' $result.outcome -Because 'a skip would leave the wrong-platform image in place forever'
        } finally {
            Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue
            Close-FakeAgent -Agent $agent
        }
    }

    It 'takes the agent answer unchanged when no shape is stated, and when the shape matches' {
        $bytes = Get-FakeArtifactByte -Length 4096
        $sha = Get-FakeArtifactHash -Bytes $bytes
        $plan = Get-FakeAgentPlan
        $plan.FileBytes = $bytes
        $agent = Get-FakeAgent -Plan $plan
        $staging = Join-Path (Get-DownloadAgentScratchDirectory) 'shape-ok.qcow2'
        Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue
        try {
            $right = 'al2023-kvm-2023.12.20260817.0-kernel-6.1-arm64.xfs.gpt.qcow2'
            $entry = Get-FakeCatalogEntry -BaseUrl $agent.BaseUrl -Filename $right -ByteCount $bytes.Length -Sha256 $sha
            [void]$plan.EnsureQueue.Add(@{ Status = 200; Json = (Get-FakeEnsureJson -State 'ready' -Image $entry -LocalCurrent) })
            $matched = Request-DownloadAgentImage -BaseUrl $agent.BaseUrl -HostPlatform 'windows.hyper-v' `
                -ImageKey 'guest.amazon.linux.2023' -Arch 'arm64' `
                -LocalFilename $right -LocalByteCount $bytes.Length -StagingPath $staging `
                -ExpectedFilenamePattern '\.qcow2$' -DeadlineSeconds 30
            Assert-StringEqual 'skipped' $matched.outcome -Because 'the ARM64 qcow2 is exactly what this host stages'

            # The parameter is opt-in: a caller that states no shape keeps the
            # behavior every other family already relies on.
            $plan.EnsureQueue.Clear()
            $wrongEntry = Get-FakeCatalogEntry -BaseUrl $agent.BaseUrl -Filename 'anything.at.all' -ByteCount $bytes.Length -Sha256 $sha
            [void]$plan.EnsureQueue.Add(@{ Status = 200; Json = (Get-FakeEnsureJson -State 'ready' -Image $wrongEntry -LocalCurrent) })
            $unstated = Request-DownloadAgentImage -BaseUrl $agent.BaseUrl -HostPlatform 'windows.hyper-v' `
                -ImageKey 'guest.amazon.linux.2023' -Arch 'arm64' `
                -LocalFilename 'anything.at.all' -LocalByteCount $bytes.Length -StagingPath $staging -DeadlineSeconds 30
            Assert-StringEqual 'skipped' $unstated.outcome -Because 'no pattern means no expectation to violate'
        } finally {
            Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue
            Close-FakeAgent -Agent $agent
        }
    }

    It 'gives up on a deadline instead of throwing when a 202 never turns ready' {
        $plan = Get-FakeAgentPlan
        $agent = Get-FakeAgent -Plan $plan
        $staging = Join-Path (Get-DownloadAgentScratchDirectory) 'deadline.iso'
        try {
            [void]$plan.EnsureQueue.Add(@{ Status = 202; Json = (Get-FakeEnsureJson -State 'downloading' -RefreshInFlight -BytesDone 1 -BytesTotal 100) })
            $result = Request-DownloadAgentImage -BaseUrl $agent.BaseUrl -HostPlatform 'ubuntu.kvm' `
                -ImageKey 'guest.ubuntu.server.26' -Arch 'amd64' -StagingPath $staging -DeadlineSeconds 3
            Assert-StringEqual 'unavailable' $result.outcome -Because 'an exhausted budget sends the caller to the fallback, it does not fail the cycle'
            Assert-True ($result.error -match 'still downloading') "the error says what ran out; got '$($result.error)'"
        } finally {
            Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue
            Close-FakeAgent -Agent $agent
        }
    }
}

Describe 'Yuruna.DownloadAgent sentinel interop' {

    It 'hands back an origin quadruple that Test-DownloadAlreadyCurrent accepts on the next run' {
        # The interop that matters most: a host that took agent bytes must write
        # the SAME 4-line sentinel it would have written from its own download,
        # or the no-agent fallback re-downloads everything on the next run.
        $bytes = Get-FakeArtifactByte -Length 16384
        $sha = Get-FakeArtifactHash -Bytes $bytes
        $lastModified = 'Thu, 23 Jul 2026 09:14:02 GMT'
        $plan = Get-FakeAgentPlan
        $plan.FileBytes = $bytes
        $plan.OriginLastModified = $lastModified
        $agent = Get-FakeAgent -Plan $plan
        $scratch = Get-DownloadAgentScratchDirectory
        $staging = Join-Path $scratch 'downloaded.iso'
        $baseImage = Join-Path $scratch 'ubuntu.server.26.iso'
        $sentinel = Join-Path $scratch 'ubuntu.server.26.txt'
        try {
            $entry = Get-FakeCatalogEntry -BaseUrl $agent.BaseUrl -Filename 'ubuntu-26.04.1-live-server-amd64.iso' `
                -ByteCount $bytes.Length -Sha256 $sha -LastModified $lastModified
            [void]$plan.EnsureQueue.Add(@{ Status = 200; Json = (Get-FakeEnsureJson -State 'ready' -Image $entry) })

            $result = Request-DownloadAgentImage -BaseUrl $agent.BaseUrl -HostPlatform 'ubuntu.kvm' `
                -ImageKey 'guest.ubuntu.server.26' -Arch 'amd64' -StagingPath $staging -DeadlineSeconds 120
            Assert-StringEqual 'downloaded' $result.outcome -Because "expected bytes, error was: $($result.error)"

            # Exactly the promote path a Initialize-GuestImage script runs today.
            Move-Item -LiteralPath $staging -Destination $baseImage -Force
            Write-ImageSentinel -SourceUrl $result.sourceUrl -OriginFile $sentinel `
                -SizeBytes $result.byteCount -LastModified $result.lastModified -Confirm:$false

            $lines = @(Get-Content -LiteralPath $sentinel)
            Assert-StringEqual 4 $lines.Count -Because 'the 4-line format is what the reader requires'
            Assert-StringEqual $result.filename $lines[0].Trim() -Because 'the agent upstreamFilename and the URL-derived filename must agree'
            Assert-StringEqual $result.sourceUrl $lines[1].Trim()
            Assert-StringEqual $result.byteCount $lines[2].Trim()
            Assert-StringEqual $result.lastModified $lines[3].Trim()

            # The real reader, HEADing the real (fake) origin: the quadruple has
            # to survive the round trip or the next run downloads again.
            Assert-True (Test-DownloadAlreadyCurrent -SourceUrl $result.sourceUrl -BaseImageFile $baseImage -OriginFile $sentinel) `
                'the sentinel written from agent metadata satisfies the skip guard'
        } finally {
            Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $baseImage -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $sentinel -Force -ErrorAction SilentlyContinue
            Close-FakeAgent -Agent $agent
        }
    }
}

Describe 'Yuruna.DownloadAgent import precedence' {

    It 'never takes the command-table slot the driver cache wrapper owns' {
        # Loading a whole platform driver has process-wide effects, so the check
        # runs in a child pwsh: import the driver, then this module, and prove
        # Save-CachedHttpUri still resolves to the driver's 2-parameter wrapper.
        # If it resolved to the shared 3-parameter implementation instead, the
        # cache-discovery closure would be dropped and every image download
        # would go direct, with no error anywhere.
        $driverFolder = if ($IsWindows) { 'windows.hyper-v' } elseif ($IsMacOS) { 'macos.utm' } else { 'ubuntu.kvm' }
        $driver = Join-Path $AgentRepoRoot 'framework/host' -AdditionalChildPath $driverFolder, 'modules', 'Yuruna.Host.psm1'
        Assert-True (Test-Path -LiteralPath $driver) "the $driverFolder driver is present at $driver"

        $probe = Join-Path (Get-DownloadAgentScratchDirectory) 'precedence-probe.ps1'
        $body = @(
            "Import-Module '$driver' -DisableNameChecking -WarningAction SilentlyContinue -ErrorAction Stop",
            "Import-Module '$AgentClientModule' -DisableNameChecking -ErrorAction Stop",
            '$command = Get-Command Save-CachedHttpUri -ErrorAction SilentlyContinue',
            'if ($null -eq $command) { "MISSING"; exit 0 }',
            '"$($command.ModuleName)|$($command.Parameters.ContainsKey(''ResolveCacheHostIP''))"'
        )
        Set-Content -LiteralPath $probe -Value $body
        try {
            $pwsh = (Get-Process -ID $PID).Path
            # Bounded: a driver import that never returns must fail this It, not
            # hold the whole suite until the coordinator's kill.
            $run = Invoke-BoundedNativeCommand -FilePath $pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', $probe) -TimeoutSeconds 120
            Assert-True (Test-BoundedNativeResultComplete -Result $run) `
                "the driver import probe must finish inside its 120-second cap with its output whole; started=$($run.Started), timedOut=$($run.TimedOut), truncated=$($run.OutputTruncated), startError=$($run.StartError)"
            $out = @("$($run.StdOut)`n$($run.StdErr)" -split "`r?`n" | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
            $verdict = @($out | Where-Object { $_ -match '^[\w.]+\|(True|False)$' -or $_ -eq 'MISSING' }) | Select-Object -Last 1
            Assert-True ($verdict -ne 'MISSING') 'Save-CachedHttpUri must still be on the command table after both imports'
            Assert-StringEqual 'Yuruna.Host|False' $verdict `
                -Because "the driver wrapper (which has no -ResolveCacheHostIP of its own) must keep the slot; the child said: $($out -join ' / ')"
        } finally { Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Download-agent pins agree across languages' {
    # These constants are duplicated by necessity: the Go daemon cannot read a
    # PowerShell literal and the host scripts cannot read a Go one. Drift is
    # silent rather than loud -- a host would simply install whichever artifact
    # the agent pinned, so two KVM hosts (one with an agent, one without) would
    # end up with different driver bundles and the agentless one would
    # re-download once after every switch. Nothing else compares them.

    It 'pins the same virtio-win build in the KVM script and the Go resolver' {
        $kvm = Get-Content -Raw -LiteralPath (Join-Path $AgentRepoRoot 'framework/host/ubuntu.kvm/guest.windows.11/Initialize-GuestImage.ps1')
        $go  = Get-Content -Raw -LiteralPath (Join-Path $AgentRepoRoot 'framework/runner/extension/download-agent-service/server/internal/imagestore/resolve.go')
        $rx  = 'https://fedorapeople\.org/[^\s''"]*?virtio-win-[0-9.]+\.iso'
        $kvmUrl = ([regex]::Match($kvm, $rx)).Value
        $goUrl  = ([regex]::Match($go,  $rx)).Value
        Assert-True ([bool]$kvmUrl) 'the KVM script still pins a versioned virtio-win URL'
        Assert-True ([bool]$goUrl)  'the Go resolver still pins a versioned virtio-win URL'
        Assert-StringEqual $kvmUrl $goUrl -Because 'a host served by the agent would otherwise get a different driver bundle than the same host without one'
    }

    It 'pins the same Fido release and hash in the host scripts and the agent seed' {
        $sites = @(
            'framework/host/windows.hyper-v/guest.windows.11/Initialize-GuestImage.ps1',
            'framework/host/macos.utm/guest.windows.11/Initialize-GuestImage.ps1',
            'framework/host/vmconfig/download-agent-service.base.user-data'
        )
        $tags = @(); $hashes = @()
        foreach ($s in $sites) {
            $text = Get-Content -Raw -LiteralPath (Join-Path $AgentRepoRoot $s)
            $tags   += ([regex]::Match($text, 'Fido/(v[0-9.]+)/Fido\.ps1')).Groups[1].Value
            $hashes += ([regex]::Match($text, '[0-9a-f]{64}')).Value
        }
        Assert-True (($tags | Where-Object { $_ }).Count -eq $sites.Count) "every site names a pinned Fido tag; got: $($tags -join ',')"
        Assert-StringEqual 1 (@($tags   | Sort-Object -Unique).Count) -Because "the agent must vendor the same Fido release the hosts run; got: $($tags -join ', ')"
        Assert-StringEqual 1 (@($hashes | Sort-Object -Unique).Count) -Because "a hash that differs from the pinned release would refuse to install, silently disabling the Windows family"
    }

    It 'sends an operator to the same Windows page, and the same choices on it, from the host scripts and the pool page' {
        # See https://yuruna.link/42e220c4-0014
        $go = @('manual.go', 'fido.go' | ForEach-Object {
            Get-Content -Raw -LiteralPath (Join-Path $AgentRepoRoot "framework/runner/extension/download-agent-service/server/internal/imagestore/$_")
        }) -join "`n"
        # The Hyper-V script names both: it picks the page and the labels from
        # the host architecture, and a Hyper-V host is AMD64 or ARM64. The
        # other two hosts each run one architecture, so they name one page.
        $expectations = @(
            @{ Script = 'framework/host/windows.hyper-v/guest.windows.11/Initialize-GuestImage.ps1'; Arch = @('x64', 'ARM64') },
            @{ Script = 'framework/host/ubuntu.kvm/guest.windows.11/Initialize-GuestImage.ps1';      Arch = @('x64') },
            @{ Script = 'framework/host/macos.utm/guest.windows.11/Initialize-GuestImage.ps1';       Arch = @('ARM64') }
        )
        foreach ($e in $expectations) {
            $text = Get-Content -Raw -LiteralPath (Join-Path $AgentRepoRoot $e.Script)
            $pages = @([regex]::Matches($text, "https://www\.microsoft\.com/[^\s'`"]*software-download/windows11[^\s'`"]*") |
                ForEach-Object { $_.Value } | Sort-Object -Unique)
            Assert-True ($pages.Count -gt 0) "$($e.Script) still names a manual download page"
            foreach ($page in $pages) {
                Assert-True ($go.Contains($page)) `
                    -Because "the agent sends operators to $page too, or the two surfaces disagree about where the media comes from"
            }

            foreach ($choice in @($e.Arch | ForEach-Object { "Windows 11 (multi-edition ISO for $_ devices)" }) + @('English')) {
                Assert-True (($text + "`n" + ((Get-CatalogSourceMessage -Source $text) -join "`n")).Contains($choice)) "$($e.Script) still tells the operator to select '$choice'"
                Assert-True ($go.Contains($choice)) `
                    -Because "the pool page must name the same choice ('$choice') as $($e.Script), or the pool fills with an edition no host asked for"
            }
        }
    }
}

Describe 'Fido is fetched at the moment of need, never enlistment content' {
    # Fido is external code on somebody else's release cadence. Both host
    # scripts fetch and hash-verify a copy per run and the guest daemon
    # installs one into its own file system, so the copy that executes is always
    # one this run just verified. A copy written next to a host script instead
    # would be scanned as repository source, would answer a lint sweep with
    # roughly ninety findings nobody may fix (editing it breaks the hash gate
    # that authorizes it to run), and is one `git add` away from being carried
    # by the enlistment and never re-verified again.

    # Inlined per It, not hoisted to the Describe body: that body runs during
    # discovery, so a variable set there reads as $null in the run phase and
    # every foreach over it would iterate zero times -- a guard that passes
    # while asserting nothing.
    It 'fetches into a per-run temp directory and deletes it, in every host script' {
        $sites = @(
            'framework/host/windows.hyper-v/guest.windows.11/Initialize-GuestImage.ps1',
            'framework/host/macos.utm/guest.windows.11/Initialize-GuestImage.ps1'
        )
        Assert-True ($sites.Count -eq 2) 'both Fido-fetching host scripts are under test'
        foreach ($s in $sites) {
            $text = Get-Content -Raw -LiteralPath (Join-Path $AgentRepoRoot $s)
            Assert-True ($text -match "\`$fidoWork\s*=\s*Join-Path\s*\(\[System\.IO\.Path\]::GetTempPath\(\)\)\s*\('yuruna-fido-") `
                -Because "$s must name a per-run temp directory for the fetch"
            Assert-True ($text -match '\$fidoScript\s*=\s*Join-Path\s+\$fidoWork') `
                -Because "$s must fetch Fido into that directory"
            Assert-True ($text -notmatch '\$fidoScript\s*=\s*Join-Path\s+\$PSScriptRoot') `
                -Because "$s would leave external code sitting in the enlistment"
            Assert-True ($text -match '(?s)\}\s*finally\s*\{[^{}]*Remove-Item -LiteralPath \$fidoWork -Recurse -Force') `
                -Because "$s must delete the fetched copy however its Fido block exits, including the success path's exit"
        }
    }

    It 'clears a copy left beside the script, in every host script' {
        # Self-healing rather than a chore left to the operator: a host that
        # already carries one keeps answering lint with it until something
        # removes it, and this runs on every invocation whether or not the
        # Fido path is the one taken.
        $sites = @(
            'framework/host/windows.hyper-v/guest.windows.11/Initialize-GuestImage.ps1',
            'framework/host/macos.utm/guest.windows.11/Initialize-GuestImage.ps1'
        )
        Assert-True ($sites.Count -eq 2) 'both Fido-fetching host scripts are under test'
        foreach ($s in $sites) {
            $text = Get-Content -Raw -LiteralPath (Join-Path $AgentRepoRoot $s)
            Assert-True ($text -match "Remove-Item -LiteralPath \(Join-Path \`$PSScriptRoot 'Fido\.ps1'\)") `
                -Because "$s must clear a Fido copy sitting next to it"
        }
    }

    It 'tracks no Fido copy anywhere in the tree' {
        if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
            Set-ItResult -Skipped -Because 'git is not installed on this host, and tracked-ness is what this asserts'
            return
        }
        # Bounded, and the capture is large enough for a whole tracked-file list:
        # a truncated list would let the guard pass on the files it never saw.
        # -z lists paths as written, so git does not quote a name it considers unusual.
        $listing = Invoke-BoundedNativeCommand -FilePath 'git' -ArgumentList @('-C', $AgentRepoRoot, 'ls-files', '--cached', '-z') `
            -TimeoutSeconds 120 -MaxCapturedChars 8388608
        if (-not (Test-BoundedNativeResultComplete -Result $listing)) {
            throw "git ls-files did not finish whole within 120 seconds in $AgentRepoRoot (timedOut=$($listing.TimedOut), truncated=$($listing.OutputTruncated), startError=$($listing.StartError), stderr=$($listing.StdErr))"
        }
        if ($listing.ExitCode -ne 0) { throw "git ls-files failed (exit $($listing.ExitCode)) in $AgentRepoRoot`: $($listing.StdErr)" }
        $tracked = @($listing.StdOut -split "`0" | Where-Object { $_ })
        Assert-True ($tracked.Count -gt 0) 'git ls-files returned nothing -- the guard would pass vacuously'
        $fido = @($tracked | Where-Object { $_ -match '(^|/)Fido\.ps1$' })
        Assert-True ($fido.Count -eq 0) `
            -Because "Fido is fetched per run, so a tracked copy is stale external code the enlistment would carry; found: $($fido -join ', ')"
    }
}

# At file level: later Describes call Get-DownloadAgentScratchDirectory again, so a
# teardown inside the first one removed the folder only for the next to make it
# again and leave it.
AfterAll {
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) "yrn-dlagent-client-$PID"
    if ((Split-Path -Leaf $dir) -like 'yrn-dlagent-client-*') {
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
    Restore-YurunaTestEnvironment -Saved $script:SuiteEnvironment
}
