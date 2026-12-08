<#PSScriptInfo
.VERSION 2026.12.07
.GUID 4238bc78-c11a-402a-968a-b632c68efcf0
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS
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

# --- REGION: https://yuruna.link/42d69dfa-0012
# Shared port-ownership diagnostics: the Windows HTTP.sys / netsh vs Unix lsof
# dispatch, and the classification Start-StatusService refuses to start on.
# Each function's contract is in its own .SYNOPSIS block below.

# Test-YurunaCanPrompt: the one predicate for "can a question reach a person",
# which decides whether the elevated takeover below may ask for a password or
# must report instead. -Global -Force matches every other consumer of this
# module (a nested non-global import evicts a caller's view of it).
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path -Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) -ChildPath 'automation' -AdditionalChildPath 'Yuruna.Common.psm1') -Global -Force -DisableNameChecking

function Get-PortListenerPid {
    <#
    .SYNOPSIS
        PID(s) holding $Port. Returns @() when no holder is detected,
        when the OS does not expose ownership (netsh / lsof missing or
        access-restricted), or when a netsh listing names the port without
        the request-queue line that scopes its process IDs.
    .PARAMETER Diagnostic
        Caller passes [ref]$diag to collect a human-readable description
        of what was attempted when no PID is resolved, so the "unavailable
        or empty" warning at the call site can point the operator at the
        real cause (missing lsof, an access-restricted owner, a non-LISTEN
        holder, etc.).
    .PARAMETER QueueLabelUnreadable
        Caller passes [ref]$flag, set to $true when the netsh listing names
        the port but prints its request queue under a label this module
        cannot read (Windows in another display language), so no PID is tied
        to the port at any privilege. Left as passed otherwise, and always on
        macOS and Linux, where lsof prints no such label. Callers branch on
        this flag, never on the rendered Diagnostic.
    #>
    [CmdletBinding()]
    [OutputType([int[]], [object[]])]
    param(
        [Parameter(Mandatory)][int]$Port,
        [ref]$Diagnostic,
        [ref]$QueueLabelUnreadable
    )

    if ($PSVersionTable.Platform -eq 'Unix') {
        # lsof is standard on macOS and most Linux.
        if (-not (Get-Command lsof -ErrorAction SilentlyContinue)) {
            if ($Diagnostic) { $Diagnostic.Value = (Format-YurunaOperatorMessage -Key 'remediation.operator_cf05b7bb4e5371b4') }
            return @()
        }

        # Primary: LISTEN-only, PID-only output. Capture stderr so that a
        # permission failure or an lsof-internal error is visible rather than
        # silently collapsed into "empty".
        $errFile = [System.IO.Path]::GetTempFileName()
        try {
            $listenOut = & lsof -nP -iTCP:$Port -sTCP:LISTEN -Fp 2>$errFile
        } finally {
            $lsofStderr = (Get-Content $errFile -Raw -ErrorAction SilentlyContinue) -as [string]
            Remove-Item $errFile -Force -ErrorAction SilentlyContinue
        }
        $listenPids = @($listenOut | Where-Object { $_ -like 'p*' } | ForEach-Object { [int]$_.Substring(1) } | Select-Object -Unique)
        if ($listenPids.Count) { return $listenPids }

        # Fallback: any TCP state on this port. macOS lsof without sudo can
        # miss listeners owned by other users, and a half-closed socket that
        # still holds :$Port shows up under states other than LISTEN.
        $anyOut  = & lsof -nP -iTCP:$Port -Fp 2>$null
        $anyPids = @($anyOut | Where-Object { $_ -like 'p*' } | ForEach-Object { [int]$_.Substring(1) } | Select-Object -Unique)
        if ($anyPids.Count) {
            if ($Diagnostic) {
                $Diagnostic.Value = (Format-YurunaOperatorMessage -Key 'remediation.operator_092d2a9134cdc6f6' -Arguments @{ join = "$($anyPids -join ',')" })
            }
            return $anyPids
        }

        if ($Diagnostic) {
            $trimErr = if ($lsofStderr) { $lsofStderr.Trim() } else { '' }
            $parts   = @("lsof -nP -iTCP:$Port -sTCP:LISTEN -> empty", (Format-YurunaOperatorMessage -Key 'remediation.operator_ababc4b189a176eb' -Arguments @{ port = "$Port" }))
            if ($trimErr) { $parts += (Format-YurunaOperatorMessage -Key 'remediation.operator_5db26636a6ed4019' -Arguments @{ trimErr = "$trimErr" }) }
            $parts += (Format-YurunaOperatorMessage -Key 'remediation.operator_9944c15ceb34ec02' -Arguments @{ port = "$Port" })
            $Diagnostic.Value = $parts -join '; '
        }
        return @()
    }

    # See https://yuruna.link/4213a0b3-00ce
    $raw = @(netsh http show servicestate 2>$null)
    if (-not $raw) {
        if ($Diagnostic) { $Diagnostic.Value = (Format-YurunaOperatorMessage -Key 'remediation.port_netsh_empty' -Arguments @{ command = 'netsh http show servicestate' }) }
        return @()
    }

    $parsed = ConvertFrom-HttpServiceState -Listing $raw -Port $Port
    if ($Diagnostic -and $parsed.Diagnostic) { $Diagnostic.Value = $parsed.Diagnostic }
    if ($QueueLabelUnreadable -and $parsed.QueueLabelUnreadable) { $QueueLabelUnreadable.Value = $true }
    return @($parsed.Pids)
}

function ConvertFrom-HttpServiceState {
    <#
    .SYNOPSIS
        The PIDs of the HTTP.sys request queues that register $Port, read from
        the lines 'netsh http show servicestate' prints:
        @{ Pids; Diagnostic; QueueLabelUnreadable }.
    .DESCRIPTION
        Each 'Request queue name:' line opens a queue, and a queue's process
        IDs count only when one of its URLs is on the port. netsh prints that
        label in the display language of Windows. Without it every queue's
        IDs would be read as holders of this port, and the elevated takeover
        stops every holder it is given, so a listing that names the port but
        has no such line yields no PID, a Diagnostic that says so, and
        QueueLabelUnreadable set to $true. The Diagnostic is rendered in the
        operator language, so callers tell this case apart by the flag.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Listing,
        [Parameter(Mandatory)][int]$Port
    )
    $pids           = [System.Collections.Generic.HashSet[int]]::new()
    $blockPids      = [System.Collections.Generic.List[int]]::new()
    $blockPortMatch = $false
    $queueSeen      = $false
    $portSeen       = $false
    foreach ($line in $Listing) {
        if ($line -match '^\s*Request queue name:') {
            $queueSeen = $true
            if ($blockPortMatch) { foreach ($p in $blockPids) { [void]$pids.Add($p) } }
            $blockPids.Clear(); $blockPortMatch = $false
        } elseif ($line -match '^\s*ID:\s*(\d+)\b') {
            [void]$blockPids.Add([int]$Matches[1])
        } elseif ($line -match "^\s*HTTPS?://[^\s]*:${Port}(?:[:/]|$)") {
            $blockPortMatch = $true
            $portSeen = $true
        }
    }
    if ($portSeen -and -not $queueSeen) {
        return @{ Pids = @(); Diagnostic = (Format-YurunaOperatorMessage -Key 'runner.port_netsh_queue_unrecognized' -Arguments @{ command = 'netsh http show servicestate'; port = "$Port" }); QueueLabelUnreadable = $true }
    }
    if ($blockPortMatch) { foreach ($p in $blockPids) { [void]$pids.Add($p) } }
    $diagnostic = if ($pids.Count -eq 0) { "netsh http show servicestate: no url-group block registered :$Port" } else { '' }
    return @{ Pids = @($pids); Diagnostic = $diagnostic; QueueLabelUnreadable = $false }
}

# Internal: the owning PIDs of the listening sockets on $Port, from the TCP
# table, the System process included. The cmdlet exists only on Windows, where
# netsh lists HTTP.sys request queues alone; macOS and Linux answer through
# lsof. A table that cannot be read yields nothing.
function Get-PortSocketOwnerPid {
    [CmdletBinding()]
    [OutputType([int[]], [object[]])]
    param([Parameter(Mandatory)][int]$Port)
    if (-not (Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue)) { return @() }
    try {
        return @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
            ForEach-Object { [int]$_.OwningProcess } | Select-Object -Unique)
    } catch {
        Write-Verbose "Get-PortSocketOwnerPid($Port): $($_.Exception.Message)"
        return @()
    }
}

function Test-PortListenerFree {
    <#
    .SYNOPSIS
        $true when THIS process can bind http://*:$Port/ -- the OS-agnostic
        proof that the detached status service will be able to start.
    .DESCRIPTION
        The single source of truth across host environments. HttpListener
        binds a real reservation, so a holder owned by ANOTHER USER (which
        lsof/netsh cannot reveal without elevation) still makes this return
        $false. -BudgetMs polls the bind until it succeeds or the budget
        elapses: on Windows HTTP.sys releases a URL reservation asynchronously
        after a Stop-Process'd pwsh exits, so a GC delay must not look like an
        unresolvable conflict. BudgetMs 0 is a single immediate attempt.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][int]$Port,
        [int]$BudgetMs = 0,
        [int]$PollMs = 250
    )
    # Drive off a wall-clock deadline, not an iteration count: each bind attempt itself takes
    # time, so counting iterations would let the real elapsed time overrun BudgetMs several-fold.
    $deadline = [DateTime]::UtcNow.AddMilliseconds([Math]::Max(0, $BudgetMs))
    while ($true) {
        $probe = [System.Net.HttpListener]::new()
        $probe.Prefixes.Add("http://*:$Port/")
        try {
            $probe.Start(); $probe.Stop(); $probe.Close()
            return $true
        } catch {
            try { $probe.Close() } catch { Write-Debug $_ }
        }
        # BudgetMs 0 => a single immediate attempt; otherwise stop once the next poll would
        # cross the deadline.
        if ([DateTime]::UtcNow.AddMilliseconds($PollMs) -ge $deadline) { break }
        Start-Sleep -Milliseconds $PollMs
    }
    return $false
}

function Test-PortPrivilegeBlocked {
    <#
    .SYNOPSIS
        $true when the port is FREE but this process may not reserve the wildcard
        prefix Test-PortListenerFree probes with.
    .DESCRIPTION
        A failed wildcard bind has two completely different causes, and treating
        them alike produces a confidently wrong diagnosis. `http://*:<port>/` is
        an HTTP.sys URL reservation on Windows, and reserving one needs elevation
        (or a standing `netsh http add urlacl`). So an ordinary shell is refused
        the bind whether or not anything is actually listening -- and reporting
        "the port is in use, stop the other owner" to someone whose port is empty
        sends them hunting a holder that does not exist.

        WINDOWS ONLY, and the platform gate is load-bearing rather than a
        shortcut. A URL reservation is an HTTP.sys concept: on macOS and Linux
        the managed HttpListener is an ordinary socket, and binding a port above
        1024 needs no privilege at all -- so on those platforms a refused
        wildcard bind is ALWAYS a real holder, never a privilege problem, and
        answering $true there can only produce a wrong diagnosis.

        The localhost cross-check cannot substitute for that gate, because it
        does not mean the same thing on BSD. With SO_REUSEADDR set (which the
        managed listener sets), macOS lets a bind to a SPECIFIC address succeed
        while another process holds the WILDCARD on the same port. So a
        status service left behind by a different user -- the `sudo` run whose
        root-owned listener is also invisible to an unprivileged `lsof` -- makes
        the wildcard bind fail and the localhost bind succeed: exactly the
        signature this function was reading as "free, but unprivileged". The
        caller then printed HTTP.sys and `netsh` remedies on a Mac and refused
        to start, while the true cause (another user holds the port, retry the
        diagnostic with sudo) is what the caller's NEXT branch already says.

        On Windows the two cases are separated by the HttpListenerException
        error code: 183 (ERROR_ALREADY_EXISTS, "conflicts with an existing
        registration") when a registration genuinely holds the port, and 5
        (ERROR_ACCESS_DENIED) when the caller simply may not reserve it. The
        localhost probe stays as a second signal there, where a specific-address
        bind does not coexist with a wildcard holder.

        Deliberately NOT folded into Test-PortListenerFree: that function answers
        "can the status service bind here", and the answer stays $false in this
        case -- the server binds the same wildcard prefix and fails identically.
        Only the explanation differs, so only the explanation is computed here.
    .OUTPUTS
        [bool] $true only when the port is provably free AND the wildcard
        reservation was refused for want of privilege. Always $false off Windows.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][int]$Port)

    if (-not $IsWindows) { return $false }

    $code  = 0
    $probe = [System.Net.HttpListener]::new()
    try {
        $probe.Prefixes.Add("http://*:$Port/")
        $probe.Start()
        $probe.Stop()
        return $false   # the wildcard bound: nothing to explain
    } catch [System.Net.HttpListenerException] {
        $code = $_.Exception.ErrorCode
    } catch {
        return $false
    } finally {
        try { $probe.Close() } catch { Write-Debug $_ }
    }

    # ERROR_ALREADY_EXISTS: a real registration holds the port. Not a privilege
    # problem, and the localhost probe below must not get a chance to soften it.
    if ($code -eq 183) { return $false }

    $local = [System.Net.HttpListener]::new()
    try {
        $local.Prefixes.Add("http://localhost:$Port/")
        $local.Start()
        $local.Stop()
        return $true    # port is empty; the wildcard refusal was about privilege
    } catch {
        return $false   # something holds it after all
    } finally {
        try { $local.Close() } catch { Write-Debug $_ }
    }
}

function Get-ProcessOwnerName {
    <#
    .SYNOPSIS
        Best-effort OS user that owns process $Id. Empty string when it cannot
        be determined (process gone, or the query is access-restricted).
    .DESCRIPTION
        Used only to (a) refuse to commandeer a status-port listener owned by a
        DIFFERENT user and (b) name that owner in the conflict banner. Ownership
        only ever blocks a kill, never authorizes one.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][int]$Id)
    try {
        if ($PSVersionTable.Platform -eq 'Unix') {
            # -First 1 on the COMMAND, not just on its output: a host with both
            # /usr/bin/ps and /bin/ps returns two Application matches, and
            # $psCmd.Source then stringifies to "/usr/bin/ps /bin/ps" -- a path
            # that does not exist, so every owner silently came back empty.
            $psCmd = Get-Command ps -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($psCmd) {
                $u = & $psCmd.Source -o user= -p $Id 2>$null | Select-Object -First 1
                if ($u) { return ([string]$u).Trim() }
            }
            return ''
        }
        # Windows: the owner is not exposed on Get-Process; Win32_Process
        # GetOwner is the reliable source.
        $cim = Get-CimInstance Win32_Process -Filter "ProcessId=$Id" -ErrorAction SilentlyContinue
        if ($cim) {
            $owner = Invoke-CimMethod -InputObject $cim -MethodName GetOwner -ErrorAction SilentlyContinue
            if ($owner -and $owner.User) {
                if ($owner.Domain) { return "$($owner.Domain)\$($owner.User)" }
                return [string]$owner.User
            }
        }
        return ''
    } catch {
        Write-Verbose "Get-ProcessOwnerName($Id): $($_.Exception.Message)"
        return ''
    }
}

# Internal: the OS user this process runs as. Not exported -- only the
# ownership comparison below consumes it.
function Get-CurrentUserName {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    foreach ($candidate in @($env:USER, $env:USERNAME)) {
        if (-not [string]::IsNullOrWhiteSpace($candidate)) { return $candidate }
    }
    try { return [System.Environment]::UserName } catch { return '' }
}

# Internal: $true only when $Owner is provably the current user. An unknown
# ($null/empty) owner returns $false so an unidentified holder is never treated
# as ours.
function Test-OwnedByCurrentUser {
    [CmdletBinding()]
    [OutputType([bool])]
    param([string]$Owner)
    if ([string]::IsNullOrWhiteSpace($Owner)) { return $false }
    $me   = Get-CurrentUserName
    $leaf = ($Owner -split '[\\/]')[-1]
    return ($leaf -and $me -and $leaf.Equals($me, [System.StringComparison]::OrdinalIgnoreCase))
}

function Get-PortHolderServiceInfo {
    <#
    .SYNOPSIS
        Best-effort identity of a Yuruna status service already answering on
        $Port -- the "go deeper" probe so the conflict banner can name WHICH
        host/service (and thus, usually, which user) already owns the port.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][int]$Port)
    $empty = @{ IsYuruna = $false; Hostname = ''; Host = ''; HostId = '' }
    try {
        $resp = Invoke-WebRequest -Uri "http://localhost:$Port/runtime/status.json" -TimeoutSec 2 `
                    -UseBasicParsing -ErrorAction Stop -Verbose:$false -Debug:$false
        $doc = $resp.Content | ConvertFrom-Json -ErrorAction Stop
        if ($doc) {
            $names = @($doc.PSObject.Properties.Name)
            # See https://yuruna.link/4213a0b3-00cf
            $isYurunaDoc = ($names -contains 'schemaVersion') -and
                           ($names -contains 'overallStatus')
            if ($isYurunaDoc) {
                return @{
                    IsYuruna = $true
                    Hostname = [string]$doc.hostname
                    Host     = [string]$doc.host
                    HostId   = [string]$doc.hostId
                }
            }
        }
    } catch {
        Write-Verbose "Get-PortHolderServiceInfo($Port): $($_.Exception.Message)"
    }
    return $empty
}

# Internal: PIDs of every ancestor of $ProcessId, walked through ps(1). The
# elevated takeover below must never stop the shell that launched this run --
# with root behind the kill there is nothing left to refuse it, and the symptom
# (the operator's terminal dies mid-bring-up) reads as a crash, not as a
# deliberate act. Bounded hop count: a ppid cycle is not possible on a healthy
# system, but a bounded walk cannot hang on an unhealthy one.
function Get-ProcessAncestorId {
    [CmdletBinding()]
    [OutputType([int[]], [object[]])]
    param([Parameter(Mandatory)][int]$ProcessId)
    $ids = [System.Collections.Generic.List[int]]::new()
    if ($PSVersionTable.Platform -ne 'Unix') {
        # 'ps' is an ALIAS for Get-Process on Windows, so the ps(1) argv below
        # would bind as cmdlet parameters and fail. .Parent walks the same chain.
        $current = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
        for ($hop = 0; $hop -lt 32; $hop++) {
            try { $current = $current.Parent } catch { break }
            if (-not $current) { break }
            $ids.Add([int]$current.Id)
        }
        return @($ids)
    }
    # Resolved as an Application so the Windows alias can never be reached even
    # if this branch is entered on a host that reports itself oddly, and -First 1
    # because a host carrying both /usr/bin/ps and /bin/ps returns two matches
    # whose joined .Source is not a path.
    $psCmd = Get-Command ps -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $psCmd) { return @() }
    $current = $ProcessId
    for ($hop = 0; $hop -lt 32; $hop++) {
        $parent = ''
        try { $parent = ((& $psCmd.Source -o ppid= -p $current 2>$null) | Out-String).Trim() } catch { break }
        if ($parent -notmatch '^\d+$') { break }
        $parentId = [int]$parent
        # 1 (init/launchd) is protected unconditionally by the caller, and a
        # parent of 0 means the walk ran off the top of the tree.
        if ($parentId -le 1) { break }
        $ids.Add($parentId)
        $current = $parentId
    }
    return @($ids)
}

# Internal: "PID 1234 (root pwsh)" -- who is about to be stopped, in the words
# the operator can check with ps themselves. An elevated kill the operator did
# not ask for by name is indistinguishable from the harness misbehaving, so the
# takeover names every target before it acts.
function Get-PortHolderDescription {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][int]$ProcessId)
    $detail = ''
    if ($PSVersionTable.Platform -eq 'Unix') {
        # Application, not the bare name: 'ps' is a Get-Process alias on Windows.
        # -First 1: two matches (/usr/bin/ps, /bin/ps) join into a bogus path.
        $psCmd = Get-Command ps -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($psCmd) {
            try { $detail = ((& $psCmd.Source -o user=,comm= -p $ProcessId 2>$null) | Out-String).Trim() -replace '\s+', ' ' } catch {
                Write-Verbose "Get-PortHolderDescription($ProcessId): ps failed"
            }
        }
    } else {
        $proc  = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
        $owner = Get-ProcessOwnerName -Id $ProcessId
        if ($proc) { $detail = (@($owner, $proc.ProcessName) | Where-Object { $_ }) -join ' ' }
    }
    if ($detail) { return "PID $ProcessId ($detail)" }
    return "PID $ProcessId"
}

# See https://yuruna.link/4213a0b3-00d0
function Request-PortReclaimElevation {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][int]$Port)
    # Pinned locally: a cold sudo timestamp EXITS NON-ZERO, and that exit code is
    # the answer this function returns. Under the caller's $ErrorActionPreference
    # = 'Stop' the native-command preference would turn it into a throw, so the
    # probe written to keep a bring-up moving would abort it instead.
    $PSNativeCommandUseErrorActionPreference = $false
    if (-not (Get-Command sudo -ErrorAction SilentlyContinue)) { return $false }
    & sudo -n true 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { return $true }
    if (-not (Test-YurunaCanPrompt)) { return $false }
    Write-Information ((Format-YurunaOperatorMessage -Key 'runner.operator_f3b7e0780dfb74b3' -Arguments @{ port = "$Port" })) -InformationAction Continue
    & sudo -v
    & sudo -n true 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
}

# Internal: holders of $Port as ROOT sees them. An unprivileged lsof cannot see
# sockets owned by other users, which is exactly the case that brings a caller
# here -- so the same query is re-run with the authorization already obtained.
function Get-ElevatedPortListenerPid {
    [CmdletBinding()]
    [OutputType([int[]], [object[]])]
    param(
        [Parameter(Mandatory)][int]$Port,
        [switch]$AsRoot
    )
    if (-not (Get-Command lsof -ErrorAction SilentlyContinue)) { return @() }
    $PSNativeCommandUseErrorActionPreference = $false
    foreach ($stateArgs in @(@('-sTCP:LISTEN'), @())) {
        # LISTEN first, then any TCP state: a half-closed socket still holds the
        # port and still has to go, but it must not be the first thing matched.
        $lsofArgs = @('-nP', "-iTCP:$Port") + $stateArgs + @('-Fp')
        $out = if ($AsRoot) { & lsof @lsofArgs 2>$null } else { & sudo -n lsof @lsofArgs 2>$null }
        $found = @($out | Where-Object { $_ -like 'p*' } | ForEach-Object { [int]$_.Substring(1) } | Select-Object -Unique)
        if ($found.Count) { return $found }
    }
    return @()
}

# Internal: SIGTERM/SIGKILL the given PIDs, with root behind it when this
# process is not already root.
function Stop-ProcessWithElevation {
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'The single ShouldProcess gate for the whole takeover lives in Invoke-PortTakeover, its only caller. A second gate here would ask the operator again per signal (TERM, then KILL) about a decision already made.')]
    param(
        [Parameter(Mandatory)][int[]]$ProcessId,
        [Parameter(Mandatory)][ValidateSet('TERM', 'KILL')][string]$Signal,
        [switch]$AsRoot
    )
    $PSNativeCommandUseErrorActionPreference = $false
    # `/bin/kill` path-qualified so PSScriptAnalyzer's PSAvoidUsingCmdletAliases
    # doesn't confuse it with the `kill` alias for Stop-Process, which exists on
    # Windows -- and which would be the wrong call anyway, since it cannot send
    # SIGTERM separately from SIGKILL. Windows returns before this is reached.
    if ($AsRoot) { & '/bin/kill' "-$Signal" @ProcessId 2>$null | Out-Null }
    else         { & sudo -n '/bin/kill' "-$Signal" @ProcessId 2>$null | Out-Null }
}

function Invoke-PortTakeover {
    <#
    .SYNOPSIS
        Free $Port by stopping whatever holds it -- escalating to root only for
        the holder ordinary privileges cannot reach.
    .DESCRIPTION
        The reclaim inside Resolve-PortOrphan handles exactly one shape: a
        detached pwsh THIS user owns. Everything else it can only describe --
        the stale non-pwsh listener left by some other tool (one that netsh or
        lsof names; a Windows program named only by the TCP table is not
        handed here, and Resolve-PortOrphan reports it instead), and the
        server an earlier `sudo` run of this same harness left as ROOT,
        invisible to this user's lsof and immune to this user's Stop-Process.
        Describing those hands the operator a chore the harness has
        everything it needs to finish: it knows the port, it can find the
        holder as root, and the bring-up that calls it is already asking for
        sudo. So it finishes it.

        TWO PHASES, cheapest first.
          1. Ordinary privileges: Stop-Process every visible holder. This alone
             clears the same-user cases and asks for NO elevation, which is what
             keeps a plain `Start-StatusService.ps1` from turning into a
             password prompt.
          2. Elevated: only if the port is STILL held (or nothing was visible at
             all, the signature of a root-owned listener). Re-runs the lookup as
             root -- which is the only way to see that holder -- and signals it
             with sudo. SIGTERM first, SIGKILL only if the port is still held,
             so a status service that traps the signal closes its listener and
             releases its runtime files cleanly.

        WHAT IS NEVER STOPPED: pid 1, this process, and every ancestor of this
        process. With root behind the kill there is nothing left to refuse it,
        and stopping the shell that launched the run reads as a crash. Every
        other holder is fair game and is NAMED (user and command) as it goes,
        because a kill nobody can account for afterwards is worse than the
        conflict it resolved.

        Phase 2 is Unix-only: sudo has no meaning on Windows, where the
        equivalent is an elevated shell or a standing `netsh http add urlacl`,
        which the PrivilegeRequired banner already spells out. Phase 1 runs
        everywhere.
    .PARAMETER KnownPid
        Holders the caller already resolved, unioned with what each phase finds
        -- a holder visible to the caller must not be missed because a later
        lookup raced its exit.
    .PARAMETER Enabled
        Bound from the caller's -Elevate. $false makes this a no-op returning
        Attempted=$false, so the decision to take the port lives at the call site.
    .OUTPUTS
        [hashtable] @{
            Attempted = [bool]    # a takeover was actually tried
            Freed     = [bool]    # the port is bindable now
            Stopped   = [int[]]   # PIDs signaled
            Detail    = [string]  # why it did not free the port, for the banner
        }
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][int]$Port,
        [int[]]$KnownPid = @(),
        [switch]$Enabled
    )
    $result = @{ Attempted = $false; Freed = $false; Stopped = @(); Detail = '' }
    if (-not $Enabled) { return $result }
    $result.Attempted = $true

    # pid 1, this process, and its ancestors are off limits in BOTH phases.
    $protected = @(1, $PID) + @(Get-ProcessAncestorId -ProcessId $PID)
    $stopped   = [System.Collections.Generic.List[int]]::new()

    # Chooses targets, announces them, and stops them with $StopAction. Shared by
    # both phases so the protection filter and the "who is being stopped" line
    # cannot drift between the unprivileged and the elevated path.
    $stopHolders = {
        param([int[]]$Candidate, [string]$Why, [scriptblock]$StopAction)
        $targets = @($Candidate | Select-Object -Unique | Where-Object { $protected -notcontains $_ })
        if (-not $targets.Count) { return @() }
        foreach ($target in $targets) {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_b4f8483900527385' -Arguments @{ port = "$Port"; target = "$(Get-PortHolderDescription -ProcessId $target)"; why = "$Why" }) -InformationAction Continue
        }
        if (-not $PSCmdlet.ShouldProcess("PID(s) $($targets -join ', ')", (Format-YurunaOperatorMessage -Key 'remediation.operator_6856d456910a252e' -Arguments @{ port = "$Port" }))) { return @() }
        & $StopAction $targets
        foreach ($target in $targets) { if (-not $stopped.Contains($target)) { $stopped.Add($target) } }
        return $targets
    }

    # --- REGION: Phase 1: ordinary privileges
    $visible = @($KnownPid)
    if (-not $visible.Count) { $visible = @(Get-PortListenerPid -Port $Port) }
    $phase1 = @(& $stopHolders $visible '' {
        param([int[]]$Target)
        foreach ($t in $Target) { Stop-Process -Id $t -Force -ErrorAction SilentlyContinue }
    })
    if ($phase1.Count) {
        $result.Stopped = @($stopped)
        if (Test-PortListenerFree -Port $Port -BudgetMs 5000) {
            $result.Freed = $true
            return $result
        }
    }

    # --- REGION: Phase 2: elevated
    # Reached when phase 1 saw nothing (a holder hidden
    # from this user's lsof) or could not stop what it saw (another user's).
    if ($IsWindows) {
        $result.Detail = (Format-YurunaOperatorMessage -Key 'remediation.operator_fa9d85ead9be0ad7')
        return $result
    }
    $PSNativeCommandUseErrorActionPreference = $false
    $isRoot = $false
    try { $isRoot = ("$(& '/usr/bin/id' -u 2>$null)".Trim() -eq '0') } catch {
        Write-Verbose 'Invoke-PortTakeover: id unavailable -- assuming not root.'
    }
    if (-not $isRoot -and -not (Request-PortReclaimElevation -Port $Port)) {
        $result.Detail = (Format-YurunaOperatorMessage -Key 'remediation.operator_7d87024301324c31')
        return $result
    }

    $rootVisible = @(Get-ElevatedPortListenerPid -Port $Port -AsRoot:$isRoot) + $visible
    $phase2 = @(& $stopHolders $rootVisible ' with elevation' {
        param([int[]]$Target)
        Stop-ProcessWithElevation -ProcessId $Target -Signal TERM -AsRoot:$isRoot
    })
    $result.Stopped = @($stopped)
    if (-not $phase2.Count) {
        $result.Detail = (Format-YurunaOperatorMessage -Key 'remediation.operator_20e82ed313adaba2')
        return $result
    }
    if (Test-PortListenerFree -Port $Port -BudgetMs 5000) {
        $result.Freed = $true
        return $result
    }
    Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_1eadbbca80253986' -Arguments @{ port = "$Port"; join = "$($phase2 -join ', ')" }) -InformationAction Continue
    Stop-ProcessWithElevation -ProcessId $phase2 -Signal KILL -AsRoot:$isRoot
    if (Test-PortListenerFree -Port $Port -BudgetMs 3000) {
        $result.Freed = $true
        return $result
    }
    $result.Detail = (Format-YurunaOperatorMessage -Key 'remediation.operator_992cf1faa91dc2f9' -Arguments @{ join = "$($phase2 -join ', ')" })
    return $result
}

function Resolve-PortOrphan {
    <#
    .SYNOPSIS
        Try to free $Port for THIS user's status service, distinguishing a
        reclaimable orphan (our own detached pwsh holder) from an unrecoverable
        conflict (port owned by another user, a non-pwsh process, or a holder
        this user cannot even see). Returns a structured result; never exits or
        throws -- the caller decides how to refuse.
    .DESCRIPTION
        Returns a classification rather than calling `exit`: Start-StatusService.ps1
        runs under a call-operator invocation (`& $StartScript` from the shared
        gate), and `exit` inside a `&`-invoked script only sets $LASTEXITCODE in
        the parent -- it does NOT abort it. A conflict reported that way would let
        the parent cycle run on with the live dashboard and breakpoint controls
        silently absent. Returning the classification lets the caller throw a
        tagged, propagating error that actually aborts the cycle.
    .OUTPUTS
        [hashtable] @{
            Status  = 'Free' | 'Recovered' | 'Conflict' | 'PrivilegeRequired'
            Port    = [int]
            Pids    = [int[]]
            Owner   = [string]    # owner of a foreign holder, when known
            Service = [hashtable] # Get-PortHolderServiceInfo result, when held
            Message = [string]    # operator banner; set on Conflict and PrivilegeRequired
        }
        'Free'      : the port is bindable now (nothing held it, or a transient
                      HTTP.sys reservation cleared within budget).
        'Recovered' : an orphan pwsh THIS user owns was stopped; port now free.
        'Conflict'  : the port is held by something this user could not, or
                      will not, take over -- including, when -Elevate was
                      passed, after the elevated attempt. Two holders are
                      reported without that attempt: a program the Windows
                      TCP table names, and a port whose netsh listing prints
                      its request queue under a label this module cannot
                      read. The cycle must refuse to start.
        'PrivilegeRequired' : WINDOWS ONLY -- the port is EMPTY, but this process may not reserve
                      the wildcard prefix (elevation, or a standing urlacl). The
                      cycle must still refuse -- the status service binds the same
                      prefix and would fail identically -- but there is no holder
                      to hunt, so it is reported apart from 'Conflict' rather than
                      being described as a port that is "in use".
    .PARAMETER Elevate
        Before refusing, try once to free the port WITH ELEVATION
        (Invoke-PortTakeover): find the holder as root and stop it. The
        status service passes this, because the holder it cannot reclaim
        unprivileged is nearly always a root-owned server from an earlier `sudo`
        run of this same harness -- an obstacle the harness put there itself,
        and one the operator gains nothing by clearing by hand. Off by default,
        so a caller that only wants a classification never signals anything.
        Even under -Elevate, two holders are refused without that attempt: a
        program the Windows TCP table names as listening with a socket of its
        own (netsh lists only HTTP.sys request queues), which the Conflict
        banner names and leaves to the operator; and a port whose netsh
        listing prints its request queue under a label this module cannot
        read (Windows in another display language), which ties no PID to the
        port for a takeover to stop.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions',
        '', Justification = 'Function already declares SupportsShouldProcess; PSSA may flag the inner Stop-Process call site that we wrap in $PSCmdlet.ShouldProcess.')]
    param(
        [Parameter(Mandatory)][int]$Port,
        [string]$PidFile,
        [switch]$Elevate
    )

    # HTTP.sys releases a URL reservation asynchronously after a Stop-Process'd
    # pwsh exits, so give the bind probe a 5 s budget before treating "cannot
    # bind" as a real conflict -- a GC delay must not look like a collision.
    if (Test-PortListenerFree -Port $Port -BudgetMs 5000) {
        return @{ Status = 'Free'; Port = $Port; Pids = @(); Owner = ''; Service = $null; Message = '' }
    }

    $diag            = ''
    $labelUnreadable = $false
    $holderPids      = @(Get-PortListenerPid -Port $Port -Diagnostic ([ref]$diag) -QueueLabelUnreadable ([ref]$labelUnreadable))
    $service         = Get-PortHolderServiceInfo -Port $Port

    # "Who owns it" clause, reused by every conflict message.
    $svcClause = ''
    if ($service.IsYuruna) {
        $who = @()
        if ($service.Hostname) { $who += "hostname '$($service.Hostname)'" }
        if ($service.Host)     { $who += "host '$($service.Host)'" }
        $suffix = if ($who.Count) { " ($($who -join ', '))" } else { '' }
        $svcClause = (Format-YurunaOperatorMessage -Key 'remediation.operator_5c64242438df86ec' -Arguments @{ port = "$Port"; suffix = "$suffix" })
    }

    if (-not $holderPids.Count) {
        # Before concluding "held by a user we cannot see", rule out the other
        # reason a wildcard bind fails: not being allowed to make the reservation
        # at all. Both refuse to start -- the status service binds the same prefix
        # and would fail the same way -- but they send the operator to opposite
        # places, and the port-is-empty case has no holder to go looking for.
        if (Test-PortPrivilegeBlocked -Port $Port) {
            $lines = @(
                (Format-YurunaOperatorMessage -Key 'remediation.operator_fc7632bc7d328be6' -Arguments @{ port = "$Port" }).Replace("`n", [Environment]::NewLine)
                "        netsh http add urlacl url=http://*:$Port/ user=$env:USERDOMAIN\$env:USERNAME"
                (Format-YurunaOperatorMessage -Key 'remediation.port_diagnostic' -Arguments @{ detail = $diag })
            )
            return @{ Status = 'PrivilegeRequired'; Port = $Port; Pids = @(); Owner = ''; Service = $service; Message = ($lines -join [Environment]::NewLine) }
        }

        # netsh lists only HTTP.sys request queues, so a program that listens
        # with a socket of its own (a development server, a container port
        # forward) holds the port without a PID there at any privilege. The
        # TCP table names it; PID 4, the System process, owns the socket of
        # every HTTP.sys listener and names no program. The program is named
        # only in the banner: the takeover below stops every holder it is
        # given, and a program this harness did not start is the operator's
        # to stop.
        $socketLines = @(foreach ($socketPid in @(Get-PortSocketOwnerPid -Port $Port | Where-Object { $_ -ne 4 })) {
                $socketProc = Get-Process -Id $socketPid -ErrorAction SilentlyContinue
                if (-not $socketProc) { continue }   # exited since the TCP table was read
                $socketOwner = Get-ProcessOwnerName -Id $socketPid
                if ($socketOwner) { Format-YurunaOperatorMessage -Key 'remediation.port_holder_owned' -Arguments @{ port = $Port; pid = $socketPid; process = $socketProc.ProcessName; owner = $socketOwner } }
                else { Format-YurunaOperatorMessage -Key 'remediation.port_holder' -Arguments @{ port = $Port; pid = $socketPid; process = $socketProc.ProcessName } }
            })
        if ($socketLines.Count) {
            $lines = @(
                $socketLines
                $(if ($svcClause) { "  $svcClause" } else { (Format-YurunaOperatorMessage -Key 'remediation.operator_88121b1e52c84006') })
                (Format-YurunaOperatorMessage -Key 'remediation.operator_efc4491d25c27bc3').Replace("`n", [Environment]::NewLine)
            )
            return @{ Status = 'Conflict'; Port = $Port; Pids = @(); Owner = ''; Service = $service; Message = ($lines -join [Environment]::NewLine) }
        }

        # The port is provably held (bind failed) but no PID is visible. On
        # macOS and Linux lsof without elevation cannot see sockets owned by
        # OTHER users, and on Windows HTTP.sys hides a foreign url-group -- so
        # this is the signature of a listener owned by a DIFFERENT USER, and in
        # practice most often by root, from an earlier sudo run of this harness.
        # That one is ours to clear, so take it over rather than describing it.
        # The exception is a netsh listing that names the port under a request
        # queue label this module cannot read: no PID is visible there at any
        # privilege, a takeover would read the same listing and stop nothing,
        # and Windows has no elevated phase. So none is tried, and the banner
        # names that cause instead of another user or a missing elevation.
        $takeover = if ($labelUnreadable) { @{ Attempted = $false; Freed = $false; Stopped = @(); Detail = '' } }
                    else { Invoke-PortTakeover -Port $Port -Enabled:$Elevate -Confirm:$false }
        if ($takeover.Freed) {
            if ($PidFile) { Remove-Item $PidFile -Force -ErrorAction SilentlyContinue }
            return @{ Status = 'Recovered'; Port = $Port; Pids = $takeover.Stopped; Owner = ''; Service = $null; Message = '' }
        }
        # Still held: a bind failure with no reclaimable owner means this user
        # cannot host a status service here, and proceeding would run the cycle
        # blind (no dashboard, no breakpoint controls).
        $ownerLine = if ($svcClause) { "  $svcClause" }
                     elseif (-not $labelUnreadable) { (Format-YurunaOperatorMessage -Key 'remediation.operator_17b1fce158581db3') }
        $lines = @(
            (Format-YurunaOperatorMessage -Key 'remediation.operator_e12111b50564c2b8' -Arguments @{ port = "$Port" })
            $ownerLine
            $(if ($labelUnreadable) { '  ' + (Format-YurunaOperatorMessage -Key 'runner.port_netsh_label_unreadable' -Arguments @{ command = 'netsh http show servicestate' }) })
            (Format-YurunaOperatorMessage -Key 'remediation.operator_7fb881306771c597').Replace("`n", [Environment]::NewLine)
            $(if ($takeover.Attempted) { (Format-YurunaOperatorMessage -Key 'remediation.operator_d2a8de7e95317e4a' -Arguments @{ detail = "$($takeover.Detail)" }) })
            $(if (-not $IsWindows) {
                (Format-YurunaOperatorMessage -Key 'remediation.port_root_listener').Replace("`n", [Environment]::NewLine) +
                [Environment]::NewLine +
                (Format-YurunaOperatorMessage -Key 'remediation.port_inspect_command' -Arguments @{ command = "sudo lsof -nP -iTCP:$Port -sTCP:LISTEN" }) +
                [Environment]::NewLine +
                (Format-YurunaOperatorMessage -Key 'remediation.port_stop_command' -Arguments @{ command = "sudo $([Environment]::ProcessPath) test/service/Stop-StatusService.ps1" })
            })
            (Format-YurunaOperatorMessage -Key 'remediation.operator_424dd8ef292c44da').Replace("`n", [Environment]::NewLine)
            (Format-YurunaOperatorMessage -Key 'remediation.port_diagnostic' -Arguments @{ detail = $diag })
        ) | Where-Object { $null -ne $_ }
        return @{ Status = 'Conflict'; Port = $Port; Pids = @(); Owner = ''; Service = $service; Message = ($lines -join [Environment]::NewLine) }
    }

    # We have PID(s). Reclaim ONLY orphan pwsh holders THIS user owns; never touch
    # another user's process or a non-pwsh listener. Classify EVERY holder before
    # stopping any: a single pass that killed as it went would Stop-Process an owned
    # pwsh and THEN hit a foreign holder later in the list and return Conflict,
    # leaving partial state. Two passes make the decision order-independent -- if any
    # holder is unreclaimable, nothing is stopped.
    $reclaimable = @()
    foreach ($holderPid in $holderPids) {
        $proc = Get-Process -Id $holderPid -ErrorAction SilentlyContinue
        if (-not $proc) { continue }   # exited since the OS query
        $owner     = Get-ProcessOwnerName -Id $holderPid
        $isPwsh    = $proc.ProcessName -match '^(pwsh|PowerShell|powershell)$'
        $ownedByUs = Test-OwnedByCurrentUser -Owner $owner

        if (-not $isPwsh -or ($owner -and -not $ownedByUs)) {
            # A holder this user may not stop. Under -Elevate the port is claimed
            # anyway, with the holder named on the way out: the caller asked for a
            # working service on this port, and half of that (a report naming a
            # PID the operator must go kill) is a chore, not an answer.
            $takeover = Invoke-PortTakeover -Port $Port -KnownPid $holderPids -Enabled:$Elevate -Confirm:$false
            if ($takeover.Freed) {
                if ($PidFile) { Remove-Item $PidFile -Force -ErrorAction SilentlyContinue }
                return @{ Status = 'Recovered'; Port = $Port; Pids = $takeover.Stopped; Owner = ''; Service = $null; Message = '' }
            }
            $holderLine = if ($owner) { (Format-YurunaOperatorMessage -Key 'remediation.port_holder_owned' -Arguments @{ port = $Port; pid = $holderPid; process = $proc.ProcessName; owner = $owner }) } else { (Format-YurunaOperatorMessage -Key 'remediation.port_holder' -Arguments @{ port = $Port; pid = $holderPid; process = $proc.ProcessName }) }
            $whyLine  = if ($svcClause) { "  $svcClause" }
                        else { (Format-YurunaOperatorMessage -Key 'remediation.operator_88121b1e52c84006') }
            $lines = @(
                $holderLine
                $whyLine
                $(if ($takeover.Attempted) { (Format-YurunaOperatorMessage -Key 'remediation.operator_d2a8de7e95317e4a' -Arguments @{ detail = "$($takeover.Detail)" }) })
                (Format-YurunaOperatorMessage -Key 'remediation.operator_efc4491d25c27bc3').Replace("`n", [Environment]::NewLine)
            ) | Where-Object { $null -ne $_ }
            return @{ Status = 'Conflict'; Port = $Port; Pids = $holderPids; Owner = $owner; Service = $service; Message = ($lines -join [Environment]::NewLine) }
        }
        $reclaimable += [pscustomobject]@{ HolderPid = $holderPid; Proc = $proc }
    }

    # Every visible holder is a reclaimable orphan pwsh THIS user owns -> stop them.
    foreach ($r in $reclaimable) {
        if (-not $PSCmdlet.ShouldProcess("PID $($r.HolderPid)", (Format-YurunaOperatorMessage -Key 'remediation.operator_331d83be3f8e49ab'))) { continue }
        # Verbose: stopping an orphan of this user's own is housekeeping, not an
        # outcome. Never Write-Output, which this function's single hashtable
        # result would collect alongside it.
        Write-Verbose (Format-YurunaOperatorMessage -Key 'runner.operator_dc6eed0a67b49afe' -Arguments @{ port = "$Port"; holderPid = "$($r.HolderPid)"; startTime = "$($r.Proc.StartTime)" })
        Stop-Process -Id $r.HolderPid -Force -ErrorAction SilentlyContinue
    }

    # HTTP.sys releases the reservation async after the owner exits; poll the
    # bind probe briefly before declaring success or an unresolvable conflict.
    if (Test-PortListenerFree -Port $Port -BudgetMs 3000) {
        if ($PidFile) { Remove-Item $PidFile -Force -ErrorAction SilentlyContinue }
        return @{ Status = 'Recovered'; Port = $Port; Pids = $holderPids; Owner = ''; Service = $null; Message = '' }
    }

    # Stopped what we could but the port is still held -- the holder was not ours
    # to reclaim (e.g. another user's pwsh that Stop-Process could not touch), or
    # a second holder was hidden behind the one that just exited. One elevated
    # attempt before refusing, same as the foreign-holder and hidden-owner
    # branches above.
    $takeover = Invoke-PortTakeover -Port $Port -KnownPid $holderPids -Enabled:$Elevate -Confirm:$false
    if ($takeover.Freed) {
        if ($PidFile) { Remove-Item $PidFile -Force -ErrorAction SilentlyContinue }
        return @{ Status = 'Recovered'; Port = $Port; Pids = @($holderPids + $takeover.Stopped | Select-Object -Unique); Owner = ''; Service = $null; Message = '' }
    }

    $stillLines = @(
        (Format-YurunaOperatorMessage -Key 'remediation.operator_ba08eed1519e3ec9' -Arguments @{ port = "$Port"; join = "$($holderPids -join ', ')" })
    )
    if ($svcClause) { $stillLines += "  $svcClause" }
    if ($takeover.Attempted) { $stillLines += (Format-YurunaOperatorMessage -Key 'remediation.operator_6cc507ac627ec13c' -Arguments @{ detail = "$($takeover.Detail)" }) }
    $stillLines += (Format-YurunaOperatorMessage -Key 'remediation.port_still_held_help' -Arguments @{ port = $Port }).Replace("`n", [Environment]::NewLine)
    return @{ Status = 'Conflict'; Port = $Port; Pids = $holderPids; Owner = ''; Service = $service; Message = ($stillLines -join [Environment]::NewLine) }
}

# The launcher's -File and -Serve must be separate arguments. A flattened
# process title cannot tell a path with spaces from several arguments.
function Get-YurunaConfigServeScriptPath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][int]$ProcessId)

    try {
        if ($IsLinux) {
            $arguments = [IO.File]::ReadAllText("/proc/$ProcessId/cmdline").Split([char]0)
        } else {
            if (-not ('Yuruna.ConfigServiceProcessArguments' -as [type])) {
                Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;

namespace Yuruna {
    public static class ConfigServiceProcessArguments {
        [DllImport("libSystem.B.dylib")]
        private static extern int sysctl(int[] name, uint nameLength, [Out] byte[] buffer,
            ref UIntPtr bufferLength, IntPtr newValue, UIntPtr newLength);

        [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern IntPtr CommandLineToArgvW(string commandLine, out int count);

        [DllImport("kernel32.dll")]
        private static extern IntPtr LocalFree(IntPtr memory);

        public static string[] FromMacProcess(int processId) {
            int[] name = { 1, 49, processId }; // CTL_KERN, KERN_PROCARGS2, PID
            UIntPtr length = UIntPtr.Zero;
            if (sysctl(name, 3, null, ref length, IntPtr.Zero, UIntPtr.Zero) != 0 || length.ToUInt64() <= sizeof(int)) {
                return Array.Empty<string>();
            }
            byte[] buffer = new byte[checked((int)length.ToUInt64())];
            if (sysctl(name, 3, buffer, ref length, IntPtr.Zero, UIntPtr.Zero) != 0) {
                return Array.Empty<string>();
            }

            // argc precedes the executable's path, NUL padding, then argv.
            // Reading exactly argc strings keeps environment values out of argv.
            int size = checked((int)length.ToUInt64());
            if (size <= sizeof(int)) return Array.Empty<string>();
            int count = BitConverter.ToInt32(buffer, 0);
            int offset = Array.IndexOf(buffer, (byte)0, sizeof(int), size - sizeof(int));
            if (offset < 0 || count <= 0 || count > size - offset) return Array.Empty<string>();
            while (offset < size && buffer[offset] == 0) offset++;
            string[] arguments = new string[count];
            for (int index = 0; index < count; index++) {
                int end = Array.IndexOf(buffer, (byte)0, offset, size - offset);
                if (end < 0) return Array.Empty<string>();
                arguments[index] = Encoding.UTF8.GetString(buffer, offset, end - offset);
                offset = end + 1;
            }
            return arguments;
        }

        public static string[] FromWindowsCommandLine(string commandLine) {
            if (String.IsNullOrEmpty(commandLine)) return Array.Empty<string>();
            IntPtr argv = CommandLineToArgvW(commandLine, out int count);
            if (argv == IntPtr.Zero) return Array.Empty<string>();
            try {
                string[] arguments = new string[count];
                for (int index = 0; index < count; index++) {
                    arguments[index] = Marshal.PtrToStringUni(Marshal.ReadIntPtr(argv, index * IntPtr.Size));
                }
                return arguments;
            } finally {
                LocalFree(argv);
            }
        }
    }
}
'@ -ErrorAction Stop
            }
            $arguments = if ($IsMacOS) {
                [Yuruna.ConfigServiceProcessArguments]::FromMacProcess($ProcessId)
            } elseif ($IsWindows) {
                $line = [string](Get-CimInstance Win32_Process -Filter "ProcessId=$ProcessId" -ErrorAction Stop).CommandLine
                [Yuruna.ConfigServiceProcessArguments]::FromWindowsCommandLine($line)
            }
        }
        $index = 1
        while ($index -lt $arguments.Count) {
            if ($arguments[$index] -in '-NoProfile', '-NonInteractive') { $index++; continue }
            if ($IsWindows -and $arguments[$index] -eq '-WindowStyle' -and $index + 1 -lt $arguments.Count -and $arguments[$index + 1] -eq 'Hidden') {
                $index += 2
                continue
            }
            break
        }
        if ($index + 2 -lt $arguments.Count -and $arguments[$index] -eq '-File' -and $arguments[$index + 2] -eq '-Serve') {
            $path = $arguments[$index + 1]
            if ([IO.Path]::IsPathFullyQualified($path) -and [IO.Path]::GetFileName($path) -eq 'Start-ConfigService.ps1') { return $path }
        }
    } catch {
        Write-Verbose "Could not verify the config service invocation of PID $ProcessId."
    }
    return ''
}

function Resolve-YurunaConfigPortHolder {
    <#
    .SYNOPSIS
        Free $Port of a config service this user left running, and name any
        other holder: @{ Status = Free | Recovered | Conflict; Pids; Detail }.
    .DESCRIPTION
        A config service keeps serving after its PID file is gone, for example
        when the runtime tree it started from was removed or replaced. It then
        holds the port with a certificate authority no newly seeded guest
        trusts, and a new listener cannot bind it. A holder is stopped only
        when it is provably such a service: a pwsh process this user owns,
        whose command line runs Start-ConfigService.ps1 -Serve from ScriptPath,
        and that is neither this process nor one of its ancestors. A config
        service of another checkout or worktree serves that tree's guests, so
        it is a Conflict too, as is any other holder or a held port whose
        holder cannot be identified, and then nothing is stopped. A Recovered
        result names what was stopped in Detail. It never elevates.
    .PARAMETER ScriptPath
        The Start-ConfigService.ps1 whose orphans may be stopped: the caller's
        own.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][ValidateRange(1, 65535)][int]$Port,
        [Parameter(Mandatory)][string]$ScriptPath
    )
    $accepting = {
        $client = [System.Net.Sockets.TcpClient]::new()
        try { return [bool]($client.ConnectAsync('127.0.0.1', $Port).Wait(1000) -and $client.Connected) }
        catch { return $false }
        finally { $client.Dispose() }
    }
    if (-not (& $accepting)) { return @{ Status = 'Free'; Pids = @(); Detail = '' } }
    $holderPids = @()
    if ($PSVersionTable.Platform -eq 'Unix') {
        $diag = ''
        $holderPids = @(Get-PortListenerPid -Port $Port -Diagnostic ([ref]$diag))
    } elseif (Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue) {
        # netsh lists only HTTP.sys queues, and this listener is a raw socket.
        $holderPids = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
            ForEach-Object { [int]$_.OwningProcess } | Select-Object -Unique)
    }
    $protected = @(1, $PID) + @(Get-ProcessAncestorId -ProcessId $PID)
    $pathComparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $reclaimable = [System.Collections.Generic.List[object]]::new()
    foreach ($holderPid in $holderPids) {
        $proc = Get-Process -Id $holderPid -ErrorAction SilentlyContinue
        if (-not $proc) { continue }
        $owner = Get-ProcessOwnerName -Id $holderPid
        $holderScript = if ($proc.ProcessName -match '^(pwsh|powershell)$' -and $protected -notcontains $holderPid -and
            (Test-OwnedByCurrentUser -Owner $owner)) { Get-YurunaConfigServeScriptPath -ProcessId $holderPid }
        if ($holderScript -and [string]::Equals($holderScript, $ScriptPath, $pathComparison)) { $reclaimable.Add($proc); continue }
        # A process's other arguments may hold secrets. Report the verified
        # script path for another config service and the program name otherwise.
        $detail = if ($holderScript) { "PID $holderPid, the config service of another checkout or worktree: $holderScript" }
                  else { "$(Get-PortHolderDescription -ProcessId $holderPid)" }
        return @{ Status = 'Conflict'; Pids = $holderPids; Detail = $detail }
    }
    if ($reclaimable.Count -eq 0) {
        if (-not (& $accepting)) { return @{ Status = 'Free'; Pids = @(); Detail = '' } }
        $hidden = "no process holding port $Port is visible to this user"
        if ($PSVersionTable.Platform -eq 'Unix' -and $diag) { $hidden += " ($($diag.Trim()))" }
        return @{ Status = 'Conflict'; Pids = @(); Detail = $hidden }
    }
    foreach ($proc in $reclaimable) {
        if (-not $PSCmdlet.ShouldProcess("PID $($proc.Id)", (Format-YurunaOperatorMessage -Key 'remediation.operator_331d83be3f8e49ab'))) {
            return @{ Status = 'Conflict'; Pids = $holderPids; Detail = "PID $($proc.Id) was not stopped" }
        }
        Write-Verbose (Format-YurunaOperatorMessage -Key 'runner.operator_dc6eed0a67b49afe' -Arguments @{ port = "$Port"; holderPid = "$($proc.Id)"; startTime = "$($proc.StartTime)" })
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    }
    $deadline = [DateTime]::UtcNow.AddSeconds(10)
    while ([DateTime]::UtcNow -lt $deadline) {
        if (-not @($reclaimable | Where-Object { Get-Process -Id $_.Id -ErrorAction SilentlyContinue }).Count -and -not (& $accepting)) {
            return @{ Status = 'Recovered'; Pids = $holderPids; Detail = "PID $($holderPids -join ', ')" }
        }
        Start-Sleep -Milliseconds 200
    }
    return @{ Status = 'Conflict'; Pids = $holderPids; Detail = "port $Port is still held after PID $($holderPids -join ', ') was stopped" }
}

Export-ModuleMember -Function Get-PortListenerPid, Test-PortListenerFree, Test-PortPrivilegeBlocked, Get-ProcessOwnerName, Get-PortHolderServiceInfo, Invoke-PortTakeover, Resolve-PortOrphan, `
    Resolve-YurunaConfigPortHolder
