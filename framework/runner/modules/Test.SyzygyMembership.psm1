<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42f2a400-4ea8-4ffc-a618-a3a29b13a067
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna setup syzygy pool membership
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

function Invoke-YurunaSyzygyPoolControlRequest {
    <#
    .SYNOPSIS
        Read a pool-control JSON response without exposing credentials or server text in errors.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory)][string]$Path,
        [hashtable]$Body
    )
    $content = $null
    $response = $null
    $status = 0
    try {
        if ($Body) {
            $content = [System.Net.Http.StringContent]::new(
                (ConvertTo-Json -InputObject $Body -Compress), [Text.Encoding]::UTF8, 'application/json')
            $response = $Client.PostAsync($Path, $content).GetAwaiter().GetResult()
        } else {
            $response = $Client.GetAsync($Path).GetAwaiter().GetResult()
        }
        $status = [int]$response.StatusCode
        if ($response.IsSuccessStatusCode) {
            $document = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json -AsHashtable -ErrorAction Stop
            if ($document -is [System.Collections.IDictionary]) { return @{ Status = $status; Document = $document } }
        }
    } catch {
        # A malformed response or request failure is reported by the caller with
        # the operation and HTTP status, without echoing the response or body.
        return @{ Status = $status; Document = $null }
    } finally {
        if ($response) { $response.Dispose() }
        if ($content) { $content.Dispose() }
    }
    return @{ Status = $status; Document = $null }
}

function Get-YurunaSyzygyMembershipState {
    <#
    .SYNOPSIS
        Read the pool configuration repository view and find the host's current pool.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory)][string]$HostID
    )
    # Unlike the hosts view, the configuration includes offline and unregistered members.
    $state = Invoke-YurunaSyzygyPoolControlRequest -Client $Client -Path '/api/state'
    if ($state.Status -eq 500) {
        throw ('Setup cannot read pool membership from pool-control (HTTP status 500). ' +
            'Open /api/diagnostics on pool-control. Examine configuration-store and configuration-read. ' +
            'If configuration-read shows merge-base rc=1, the local Git clone contains commits that the configuration store does not have.')
    }
    if ($state.Document.ok -isnot [bool] -or -not $state.Document.ok -or $state.Document.pools -isnot [array]) {
        throw "Could not read pool membership from pool-control (HTTP status $($state.Status))."
    }
    $poolID = ''
    $poolIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($pool in $state.Document.pools) {
        if ($pool.poolID -isnot [string] -or [string]::IsNullOrWhiteSpace($pool.poolID) -or $pool.members -isnot [array]) {
            throw 'Pool-control returned an invalid pool configuration.'
        }
        [void]$poolIds.Add($pool.poolID)
        if ($pool.members -contains $HostID) { $poolID = $pool.poolID }
    }
    return @{ PoolID = $poolID; PoolIds = $poolIds }
}

function Select-YurunaSyzygyJoinPool {
    <#
    .SYNOPSIS
        Choose the pool an unassigned host joins, or '' when there is none.
    .DESCRIPTION
        The pool pool-control reports as its default, which is the Syzygy's own
        pool, when the store has it. Otherwise 'default', the pool of a lab set
        up before Syzygy pools existed. A pool-control that reports no default,
        or that cannot be read, leaves only that fallback.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.HashSet[string]]$PoolIds
    )
    $info = Invoke-YurunaSyzygyPoolControlRequest -Client $Client -Path '/api/hostinfo'
    $reported = if ($info.Document) { $info.Document['defaultPoolId'] }
    if ($reported -is [string] -and $reported -and $PoolIds.Contains($reported)) { return $reported }
    if ($PoolIds.Contains('default')) { return 'default' }
    return ''
}

function Add-YurunaSyzygyDefaultMembership {
    <#
    .SYNOPSIS
        Add an unassigned host to the Syzygy default pool through pool-control.
    .DESCRIPTION
        Uses a session from the rotating Lab token so the internal authentication
        key never needs to be sent to the pool control service. Existing members
        stay in their current pool. The service enforces this again on write.
        The pool is the one Select-YurunaSyzygyJoinPool chooses. When the lab
        has neither its Syzygy pool nor a 'default' pool, the host stays
        unassigned and the result's PoolID is empty.
    .PARAMETER PoolControlBaseUrl
        HTTP or HTTPS origin advertised by the pool control service.
    .PARAMETER LabToken
        The current rotating Lab token for this Syzygy pool.
    .PARAMETER HostID
        This host's canonical 32-hex Yuruna host ID.
    .OUTPUTS
        [pscustomobject] with PoolID and Added. PoolID is empty when the host
        stays unassigned, including on a declined preview.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$PoolControlBaseUrl,
        [Parameter(Mandatory)][string]$LabToken,
        [Parameter(Mandatory)][ValidatePattern('^42[0-9a-fA-F]{30}$')][string]$HostID
    )
    $origin = $null
    if (-not [Uri]::TryCreate($PoolControlBaseUrl, [UriKind]::Absolute, [ref]$origin) -or
        $origin.Scheme -notin @('http', 'https') -or $origin.UserInfo -or $origin.Query -or $origin.Fragment -or $origin.AbsolutePath -ne '/') {
        throw 'Pool-control must advertise an HTTP or HTTPS origin.'
    }
    $hostKey = $HostID.ToLowerInvariant()
    $handler = [System.Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $handler.UseProxy = $false
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.BaseAddress = $origin
    $client.Timeout = [TimeSpan]::FromSeconds(30)
    try {
        $membership = Get-YurunaSyzygyMembershipState -Client $client -HostID $hostKey
        if ($membership.PoolID) { return [pscustomobject]@{ PoolID = $membership.PoolID; Added = $false } }
        $joinPool = Select-YurunaSyzygyJoinPool -Client $client -PoolIds $membership.PoolIds
        if (-not $joinPool) { return [pscustomobject]@{ PoolID = ''; Added = $false } }
        if (-not $PSCmdlet.ShouldProcess($hostKey, "Add to the Syzygy pool '$joinPool'")) {
            return [pscustomobject]@{ PoolID = ''; Added = $false }
        }

        $code = $LabToken.Trim().ToLowerInvariant()
        if ($code -cnotmatch '^[a-z0-9]{6}$') { throw 'The Lab token must contain six letters or digits.' }
        $login = Invoke-YurunaSyzygyPoolControlRequest -Client $client -Path '/api/login' -Body @{ labToken = $code }
        if ($login.Document.ok -isnot [bool] -or -not $login.Document.ok) {
            throw "Pool-control did not accept the Lab token (HTTP status $($login.Status)). Check the service and try again with the current token."
        }

        $add = Invoke-YurunaSyzygyPoolControlRequest -Client $client -Path '/api/pool/host' -Body @{ poolID = $joinPool; hostID = $hostKey }
        if ($add.Document.ok -is [bool] -and $add.Document.ok) { return [pscustomobject]@{ PoolID = $joinPool; Added = $true } }

        # A lost response may follow a completed write. A concurrent assignment
        # to another pool must also stand. Re-read the store before reporting failure.
        try { $membership = Get-YurunaSyzygyMembershipState -Client $client -HostID $hostKey } catch { $membership = $null }
        if ($membership.PoolID) { return [pscustomobject]@{ PoolID = $membership.PoolID; Added = $false } }
        throw "Pool-control did not confirm the assignment to pool '$joinPool' (HTTP status $($add.Status)). Check the service and run setup again."
    } finally {
        $client.Dispose()
    }
}

Export-ModuleMember -Function Add-YurunaSyzygyDefaultMembership
