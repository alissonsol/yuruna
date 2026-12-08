<#PSScriptInfo
.VERSION 2026.12.07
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
        Extract the URL from a copied Syzygy dashboard line or return the address as entered.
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
    param([AllowEmptyString()][string]$Address, [Parameter(Mandatory)][string]$Label, [switch]$AllowBareAddress)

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
    if (Test-SyzygyLocalHost -Origin $origin) { throw "$Label points to this machine. Enter the address of the remote Syzygy lab." }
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
    param([Parameter(Mandatory)]$Registry, [Parameter(Mandatory)][string]$Area, [switch]$Optional)

    $entry = $Registry.areas.$Area
    if (-not $entry -or $entry.suppressed -or -not $entry.target) {
        if ($Optional) { return '' }
        throw "The Syzygy aggregator has no reachable $Area address."
    }
    $origin = ConvertTo-SyzygyOrigin -Address ([string]$entry.target) -Label "The $Area address"
    return $origin.GetLeftPart([UriPartial]::Authority)
}

function Get-YurunaSyzygyLab {
    <#
    .SYNOPSIS
        Discover the services and reference status host for a Syzygy cache address.
    .DESCRIPTION
        Read the structured endpoints used by the landing page. The aggregator
        and Grafana use the cache's host on their own service ports. The cache
        identifies its builder by host ID. The pool registry resolves that ID to
        the status service that can serve the builder's configuration. No request
        uses an inherited proxy or follows a redirect.
    .PARAMETER Address
        The cache landing page's HTTP or HTTPS origin, bare hostname, or IP address.
        Accepts the complete dashboard line copied from Syzygy startup as well.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$Address)

    $proxy = ConvertTo-SyzygyOrigin -Address (Resolve-YurunaSyzygyDashboardAddress -Address $Address) -Label 'The Syzygy address' -AllowBareAddress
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
    $hostId = [string]$cacheIdentity.localHostId
    if (-not $hostId) {
        # The NAT port map does not include management port 9310. A registry
        # with a single live caching-proxy identity can still name the builder.
        $cacheHosts = @($registry.services | Where-Object { $_.area -eq 'caching-proxy-service' -and -not $_.suppressed -and $_.target } |
                ForEach-Object hostId | Sort-Object -Unique)
        if ($cacheHosts.Count -eq 1) { $hostId = [string]$cacheHosts[0] }
    }
    if ($hostId -notmatch '^[0-9a-f]{32}$') { throw 'The Syzygy lab did not identify the host that built its caching proxy.' }
    $referenceHosts = @($status.hosts | Where-Object { $_.hostId -eq $hostId -and $_.reachable -eq $true -and $_.baseUrl })
    if ($referenceHosts.Count -ne 1) { throw 'The Syzygy aggregator has no unique, reachable status service for its caching proxy builder.' }
    $reference = ConvertTo-SyzygyOrigin -Address ([string]$referenceHosts[0].baseUrl) -Label 'The Syzygy reference host status address'
    if ($reference.Scheme -ne 'http') { throw 'The Syzygy reference host must advertise its HTTP status service address.' }

    $proxyBase = $proxy.GetLeftPart([UriPartial]::Authority)
    return @{
        ProxyAddress            = $proxy.DnsSafeHost
        ProxyBaseUrl            = $proxyBase
        AggregatorBaseUrl       = $aggregate.Uri.GetLeftPart([UriPartial]::Authority)
        GrafanaBaseUrl          = [UriBuilder]::new('http', $proxy.DnsSafeHost, 3000).Uri.GetLeftPart([UriPartial]::Authority)
        PoolName                = $status.pool
        ReferenceHost           = $reference.DnsSafeHost
        StatusPort              = $reference.Port
        ReferenceBaseUrl        = $reference.GetLeftPart([UriPartial]::Authority)
        ReferenceHostId         = $hostId
        PoolConfigurationGitUrl = "$proxyBase/pool-configuration.git"
        PoolControlBaseUrl      = Get-SyzygyExtensionUrl -Registry $registry -Area 'pool-control-service'
        DownloadAgentBaseUrl    = Get-SyzygyExtensionUrl -Registry $registry -Area 'download-agent-service' -Optional
        StashBaseUrl            = Get-SyzygyExtensionUrl -Registry $registry -Area 'stash-service' -Optional
    }
}

function Get-YurunaSyzygyLabToken {
    <#
    .SYNOPSIS
        Read the current six-character lab code from the Syzygy hosts dashboard.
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
    $reply = Get-SyzygyJson -Uri ([uri]::new($grafana.Uri, $route)) -Label 'the Syzygy dashboard lab code'
    if ($reply.status -cne 'success' -or $reply.data.resultType -cne 'vector') { throw 'The Syzygy dashboard did not return a lab code.' }
    $anyPool = -not $Lab.ContainsKey('PoolName')
    $codes = @($reply.data.result | Where-Object { ($anyPool -or $_.metric.pool -ceq $Lab.PoolName) -and $_.metric.token -cmatch '^[a-z0-9]{6}$' } |
            ForEach-Object { [string]$_.metric.token } | Sort-Object -Unique)
    if ($codes.Count -ne 1) { throw 'The Syzygy dashboard does not have a unique, fresh lab code for this lab.' }
    return $codes[0]
}

Export-ModuleMember -Function Get-YurunaSyzygyDashboardLabel, Resolve-YurunaSyzygyDashboardAddress, Get-YurunaSyzygyLab, Get-YurunaSyzygyLabToken
