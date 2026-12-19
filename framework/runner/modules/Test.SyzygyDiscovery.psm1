<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42639487-cbe5-4897-b7d0-354172955b9e
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna syzygy lab pool discovery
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

$script:SyzygyDashboardRoutes = @{
    LanDirect    = 'LAN-direct cache VM'
    Forwarded    = 'via the host port forwarder'
    CacheAddress = 'cache VM address'
}

function Get-YurunaSyzygyDashboardLabel {
    <#
    .SYNOPSIS
        Return the dashboard label used by startup and the worker setup prompt.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([ValidateSet('LanDirect', 'Forwarded', 'CacheAddress')][string]$Route = 'LanDirect')

    return "Lab dashboard ($($script:SyzygyDashboardRoutes[$Route]))"
}

function Resolve-YurunaSyzygyDashboardAddress {
    <#
    .SYNOPSIS
        Extract the URL from a copied lab dashboard line or return the address as entered.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Address)

    $text = $Address.Trim()
    foreach ($route in $script:SyzygyDashboardRoutes.Keys) {
        $prefix = [regex]::Escape((Get-YurunaSyzygyDashboardLabel -Route $route))
        if ($text -cmatch "\A(?:Syzygy )?${prefix}:[ \t]*(?<url>https?://\S+)\z") { return $Matches.url }
    }
    return $Address
}

function Test-SyzygyLocalHost {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][uri]$Origin)

    $name = $Origin.DnsSafeHost.TrimEnd('.')
    if ($Origin.IsLoopback -or $name -eq 'localhost' -or $name -eq [Net.Dns]::GetHostName()) { return $true }
    $ip = $null
    if (-not [Net.IPAddress]::TryParse($name, [ref]$ip)) { return $false }
    if ($ip.IsIPv4MappedToIPv6) { $ip = $ip.MapToIPv4() }
    if ([Net.IPAddress]::IsLoopback($ip) -or $ip.Equals([Net.IPAddress]::Any) -or $ip.Equals([Net.IPAddress]::IPv6Any)) { return $true }
    try {
        foreach ($adapter in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            foreach ($address in $adapter.GetIPProperties().UnicastAddresses) {
                if ($ip.Equals($address.Address)) { return $true }
            }
        }
    } catch { Write-Verbose 'Local network interface addresses are unavailable for Syzygy address validation.' }
    return $false
}

function ConvertTo-SyzygyOrigin {
    [CmdletBinding()]
    [OutputType([uri])]
    param([AllowEmptyString()][string]$Address, [Parameter(Mandatory)][string]$Label, [switch]$AllowBareAddress, [switch]$AllowThisMachine)

    $text = $Address.Trim()
    if ($AllowBareAddress -and $text -notmatch '^\w+://') {
        $ip = $null
        if ([Net.IPAddress]::TryParse($text, [ref]$ip) -and $ip.AddressFamily -eq 'InterNetworkV6') { $text = "[$ip]" }
        $text = "http://$text"
    }
    $origin = $null
    if ($text -match '[\x00-\x20\x7f\\]' -or -not [uri]::TryCreate($text, [UriKind]::Absolute, [ref]$origin) -or
        $origin.Scheme -notin @('http', 'https') -or $origin.HostNameType -notin @('Dns', 'IPv4', 'IPv6') -or
        $origin.UserInfo -or $origin.Query -or $origin.Fragment -or $origin.AbsolutePath -ne '/') {
        throw "$Label must be an HTTP or HTTPS address with no credentials, path, query, or fragment."
    }
    if (-not $AllowThisMachine -and (Test-SyzygyLocalHost -Origin $origin)) { throw "$Label points to this machine. Enter the address of the remote Syzygy lab." }
    return $origin
}

function Get-SyzygyJson {
    [CmdletBinding()]
    [OutputType([psobject])]
    param([Parameter(Mandatory)][uri]$Uri, [Parameter(Mandatory)][string]$Label, [switch]$SkipCertificateCheck)

    try {
        return Invoke-RestMethod -Uri $Uri -Method Get -TimeoutSec 5 -NoProxy -MaximumRedirection 0 `
            -SkipCertificateCheck:$SkipCertificateCheck -ErrorAction Stop -Verbose:$false -Debug:$false
    } catch {
        # Responses from the dashboard can contain the live code. Error records
        # must never copy a response body into the setup transcript.
        throw "Could not read $Label at $Uri."
    }
}

function Get-SyzygyExtensionUrl {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)]$Registry, [Parameter(Mandatory)][string]$Area, [switch]$Optional, [switch]$AllowThisMachine)

    $entry = $Registry.areas.$Area
    if (-not $entry -or $entry.suppressed -or -not $entry.target) {
        if ($Optional) { return '' }
        throw "The Syzygy aggregator has no reachable $Area address."
    }
    $origin = ConvertTo-SyzygyOrigin -Address ([string]$entry.target) -Label "The $Area address" -AllowThisMachine:$AllowThisMachine
    return $origin.GetLeftPart([UriPartial]::Authority)
}

$script:SyzygyEntryRetrySeconds = 5
$script:SyzygyLabRetrySeconds = 10

function Format-SyzygyEntryText {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    # Aggregator text reaches the setup transcript: one line, bounded.
    $text = ([string]$Value -replace '[\x00-\x1f\x7f]', ' ').Trim()
    if ($text.Length -gt 200) { $text = $text.Substring(0, 200) + '...' }
    return $text
}

function Get-SyzygyEntryProblem {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Entry, [Parameter(Mandatory)][string]$BuilderHostID)

    $lastError = Format-SyzygyEntryText $Entry.lastError
    $because = if ($lastError) { " ($lastError)" } else { '' }
    $address = Format-SyzygyEntryText $Entry.baseUrl
    if ($Entry.configured -ne $true) { return "the cache VM names no Syzygy service address$because" }
    if (-not $address) { return 'the aggregator reports no Syzygy service address' }
    if ($Entry.reachable -ne $true) {
        if ($lastError) { return "its last read of $address failed$because" }
        return "it has not read $address yet"
    }
    $answering = Format-SyzygyEntryText $Entry.hostID
    if ($answering -cne $BuilderHostID) { return "$address answers as host $answering, not host $BuilderHostID" }
    return ''
}

function Get-YurunaSyzygyLab {
    <#
    .SYNOPSIS
        Discover the services and the Syzygy reference host for a Syzygy cache address.
    .DESCRIPTION
        Read the structured endpoints used by the landing page. The aggregator
        and Grafana use the cache's host on their own service ports. The cache
        identifies its builder by host ID. The aggregator's Syzygy entry names
        the Syzygy service that serves the builder's configuration; the Syzygy
        is not a pool host, so it is not in the pool status. No request uses an
        inherited proxy or follows a redirect.
    .PARAMETER Address
        The cache landing page's HTTP or HTTPS origin, bare hostname, or IP address.
        Accepts the complete dashboard line copied from Syzygy startup as well.
    .PARAMETER SyzygyWaitSeconds
        How long to keep re-reading an aggregator that has not yet confirmed the
        Syzygy service before failing with the reason it reports. The default
        covers three of the aggregator's 30-second polls.
    .PARAMETER AllowThisMachine
        Accept addresses of this machine. A joining host refuses them, so it
        never takes itself for the lab; the Syzygy reads its own lab with it,
        where its Syzygy service and a forwarded dashboard are this machine.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$Address, [ValidateRange(0, 600)][int]$SyzygyWaitSeconds = 90, [switch]$AllowThisMachine)

    $local = @{ AllowThisMachine = $AllowThisMachine }
    $proxy = ConvertTo-SyzygyOrigin -Address (Resolve-YurunaSyzygyDashboardAddress -Address $Address) -Label 'The Syzygy address' -AllowBareAddress @local
    $aggregate = [UriBuilder]::new('https', $proxy.DnsSafeHost, 9400)
    try {
        # The aggregator's HTTPS leaf is issued by the cache CA, which a new
        # worker has not installed. The operator supplied the cache address.
        $status = Get-SyzygyJson -Uri ([uri]::new($aggregate.Uri, '/api/v1/pool-status')) -Label 'the Syzygy pool status' -SkipCertificateCheck
    } catch {
        $aggregate.Scheme = 'http'
        $status = Get-SyzygyJson -Uri ([uri]::new($aggregate.Uri, '/api/v1/pool-status')) -Label 'the Syzygy pool status'
    }
    if (-not ($status.pool -is [string]) -or -not $status.pool.Trim()) { throw 'The Syzygy aggregator did not identify its lab.' }
    $registry = Get-SyzygyJson -Uri ([uri]::new($aggregate.Uri, '/api/v1/extension-hosts')) `
        -Label 'the Syzygy service registry' -SkipCertificateCheck:($aggregate.Scheme -eq 'https')
    if ($registry.pool -cne $status.pool) { throw 'The Syzygy pool status and service registry identify different labs.' }

    $management = [UriBuilder]::new('http', $proxy.DnsSafeHost, 9310, 'api/hostinfo')
    $cacheIdentity = try { Get-SyzygyJson -Uri $management.Uri -Label 'the caching proxy host identity' }
    catch { Write-Verbose 'The caching proxy management port is unavailable. Checking the pool service registry.' }
    $hostID = [string]$cacheIdentity.localHostId
    if (-not $hostID) {
        # The NAT port map does not include management port 9310. A registry
        # with a single live caching proxy identity can still name the builder.
        $cacheHosts = @($registry.services | Where-Object { $_.area -eq 'caching-proxy-service' -and -not $_.suppressed -and $_.target } |
                ForEach-Object hostID | Sort-Object -Unique)
        if ($cacheHosts.Count -eq 1) { $hostID = [string]$cacheHosts[0] }
    }
    if ($hostID -notmatch '^[0-9a-f]{32}$') { throw 'The Syzygy lab did not identify the host that built its caching proxy.' }
    # The entry is the aggregator's last poll of the Syzygy, refreshed every 30
    # seconds by default: a lab built moments ago, or one probe that timed out,
    # reads as unconfirmed until a later poll. Re-read for a few polls before
    # calling the Syzygy service unreachable.
    $syzygyUri = [uri]::new($aggregate.Uri, '/api/v1/syzygy')
    $attempts = 1 + [math]::Ceiling($SyzygyWaitSeconds / $script:SyzygyEntryRetrySeconds)
    for ($attempt = 1; ; $attempt++) {
        $syzygy = Get-SyzygyJson -Uri $syzygyUri -Label 'the Syzygy service entry' -SkipCertificateCheck:($aggregate.Scheme -eq 'https')
        $problem = Get-SyzygyEntryProblem -Entry $syzygy -BuilderHostId $hostID
        if (-not $problem) { break }
        if ($attempt -ge $attempts) {
            throw "The Syzygy aggregator does not reach the Syzygy service of the host that built its caching proxy: $problem. Run Start-Syzygy.ps1 on that host."
        }
        if ($attempt -eq 1) {
            Write-Information "Waiting up to $SyzygyWaitSeconds s for the Syzygy aggregator to confirm the Syzygy service: $problem."
        }
        Start-Sleep -Seconds $script:SyzygyEntryRetrySeconds
    }
    $reference = ConvertTo-SyzygyOrigin -Address ([string]$syzygy.baseUrl) -Label 'The Syzygy service address' @local
    if ($reference.Scheme -ne 'http') { throw 'The Syzygy reference host must advertise its HTTP Syzygy service address.' }

    $proxyBase = $proxy.GetLeftPart([UriPartial]::Authority)
    return @{
        ProxyAddress            = $proxy.DnsSafeHost
        ProxyBaseUrl            = $proxyBase
        AggregatorBaseUrl       = $aggregate.Uri.GetLeftPart([UriPartial]::Authority)
        GrafanaBaseUrl          = [UriBuilder]::new('http', $proxy.DnsSafeHost, 3000).Uri.GetLeftPart([UriPartial]::Authority)
        PoolName                = $status.pool
        ReferenceHost           = $reference.DnsSafeHost
        ReferencePort           = $reference.Port
        ReferenceBaseUrl        = $reference.GetLeftPart([UriPartial]::Authority)
        ReferenceHostId         = $hostID
        PoolConfigurationGitUrl = "$proxyBase/pool-configuration.git"
        PoolControlBaseUrl      = Get-SyzygyExtensionUrl -Registry $registry -Area 'pool-control-service' @local
        DownloadAgentBaseUrl    = Get-SyzygyExtensionUrl -Registry $registry -Area 'download-agent-service' -Optional @local
        StashBaseUrl            = Get-SyzygyExtensionUrl -Registry $registry -Area 'stash-service' -Optional @local
    }
}

function Get-YurunaSyzygyLabToken {
    <#
    .SYNOPSIS
        Read the current six-character lab token from the Yuruna hosts dashboard.
    .DESCRIPTION
        Read the dashboard's Prometheus data source on Grafana. The aggregator's
        raw metrics endpoint is loopback-only, and the dashboard's data source
        already serves the rotating code to viewers. Filter based on the scrape
        timestamp on the server so an old label cannot outlive a stopped scrape.
    .PARAMETER Lab
        The result of Get-YurunaSyzygyLab, or a hashtable with only ProxyBaseUrl
        for the lab whose caching proxy this host built. Without PoolName any
        pool label is accepted: the proxy's Prometheus scrapes only its own
        aggregator, so a unique fresh code is still this lab's.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][hashtable]$Lab)

    $proxy = ConvertTo-SyzygyOrigin -Address ([string]$Lab.ProxyBaseUrl) -Label 'The Syzygy address'
    $grafana = [UriBuilder]::new('http', $proxy.DnsSafeHost, 3000)
    $query = [uri]::EscapeDataString('timestamp(yuruna_pool_lab_token) > time() - 90')
    $route = "/api/datasources/proxy/uid/yuruna-prometheus/api/v1/query?query=$query"
    $reply = Get-SyzygyJson -Uri ([uri]::new($grafana.Uri, $route)) -Label 'the lab token from the Yuruna hosts dashboard'
    if ($reply.status -cne 'success' -or $reply.data.resultType -cne 'vector') { throw 'The lab dashboard did not return a lab token.' }
    $anyPool = -not $Lab.ContainsKey('PoolName')
    $codes = @($reply.data.result | Where-Object { ($anyPool -or $_.metric.pool -ceq $Lab.PoolName) -and $_.metric.token -cmatch '^[a-z0-9]{6}$' } |
            ForEach-Object { [string]$_.metric.token } | Sort-Object -Unique)
    if ($codes.Count -ne 1) { throw 'The lab dashboard does not have a unique, fresh lab token for this lab.' }
    return $codes[0]
}

function Wait-YurunaSyzygyLabDiscoverable {
    <#
    .SYNOPSIS
        Wait, on the Syzygy, until a joining host can discover its lab.
    .DESCRIPTION
        Repeat what install/Invoke-YurunaSetup.ps1 and Join-YurunaSyzygy read on a joining
        host: Get-YurunaSyzygyLab and the lab token on the dashboard. The lab is
        discoverable once both succeed, the aggregator names this machine's
        Syzygy service, and every service in RequiredService is in the service
        registry. Each read is the aggregator's view, refreshed on its 30-second
        poll, so a lab started moments ago is retried until Timeout.
    .PARAMETER Address
        The dashboard line or address the Syzygy start reports.
    .PARAMETER RequiredService
        The optional services that started and that a joining host must find:
        stash-service, download-agent-service. The pool control service is
        always required, as discovery fails without it.
    .PARAMETER TimeoutSeconds
        How long to keep trying before failing with the last reason.
    .OUTPUTS
        The lab, as Get-YurunaSyzygyLab returns it.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$Address,
        [ValidateSet('stash-service', 'download-agent-service')][string[]]$RequiredService = @(),
        [ValidateRange(0, 3600)][int]$TimeoutSeconds = 300
    )

    $attempts = 1 + [math]::Ceiling($TimeoutSeconds / $script:SyzygyLabRetrySeconds)
    $problem = ''
    for ($attempt = 1; $attempt -le $attempts; $attempt++) {
        if ($attempt -gt 1) { Start-Sleep -Seconds $script:SyzygyLabRetrySeconds }
        try {
            $lab = Get-YurunaSyzygyLab -Address $Address -SyzygyWaitSeconds 0 -AllowThisMachine
            $reference = [uri]$lab.ReferenceBaseUrl
            $missing = @(foreach ($service in $RequiredService) {
                    $url = if ($service -eq 'stash-service') { $lab.StashBaseUrl } else { $lab.DownloadAgentBaseUrl }
                    if (-not $url) { $service }
                })
            $problem = if (-not (Test-SyzygyLocalHost -Origin $reference)) {
                "the aggregator names the Syzygy service at $($lab.ReferenceBaseUrl), not this machine"
            } elseif ($missing.Count) {
                "the service registry does not list $($missing -join ' or ') yet"
            } else {
                $null = Get-YurunaSyzygyLabToken -Lab $lab
                ''
            }
        } catch {
            $problem = ($_.Exception.Message -replace '[\x00-\x1f\x7f]', ' ').Trim()
        }
        if (-not $problem) { return $lab }
        Write-Verbose "The lab is not discoverable yet (read $attempt of $attempts): $problem"
    }
    throw "Joining hosts cannot discover this lab after $TimeoutSeconds s: $problem"
}

Export-ModuleMember -Function Get-YurunaSyzygyDashboardLabel, Resolve-YurunaSyzygyDashboardAddress, Get-YurunaSyzygyLab, Get-YurunaSyzygyLabToken, Wait-YurunaSyzygyLabDiscoverable
