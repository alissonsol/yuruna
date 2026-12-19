<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42994da6-e051-4570-a609-afe6e87fdcf8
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

Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
$script:Doc  = $null
$script:File = $null
# Owner-side gate for nested-cycle support (see the "Nested-cycle support"
# region below). Stays $false for a run with no nested children -- then
# Write-StatusJson does not re-read the nested subtree. Publish-CycleContext
# flips it $true the moment the owner may spawn a nested child.
$script:PreserveNested = $false

# Test.StateFile owns the atomic temp-write + rename primitive (no-BOM,
# per-PID temp name). Import -Global so a -Force reimport here cannot evict it
# from the global session; the primitive is stateless, so the reimport wipes no
# per-cycle $script: state.
Import-Module (Join-Path $PSScriptRoot 'Test.StateFile.psm1') -Global -Force -DisableNameChecking
# Resolve-RoutingClass: the summary names the class a consumer routes on.
Import-Module (Join-Path $PSScriptRoot 'Test.FailureTaxonomy.psm1') -DisableNameChecking

<#
.SYNOPSIS
    Returns the current UTC time as an ISO 8601 string with Z suffix.
#>
function Get-UtcTimestamp {
    return (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
}

function Read-StatusCycleCounter {
<#
.SYNOPSIS
    The last cycle number: the larger of status.json's cycle and the counter
    kept beside it (<status file>.cycle).
.DESCRIPTION
    status.json alone was the only record of the counter, and a status.json
    that does not parse is moved aside at cycle start, so the next cycle was
    numbered 1 again and its folder sorted among the oldest. The sidecar holds
    one integer, written whenever a cycle takes a number; either file can be
    missing or unreadable and the other still answers.
#>
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][string]$StatusFilePath)
    $fromStatus = 0
    if (Test-Path -LiteralPath $StatusFilePath) {
        try {
            $prev = Get-Content -Raw -LiteralPath $StatusFilePath | ConvertFrom-Json
            if ($prev.cycle) { $fromStatus = [int]$prev.cycle }
        } catch { Write-Verbose "Read-StatusCycleCounter: $StatusFilePath unreadable: $($_.Exception.Message)" }
    }
    $fromSidecar = 0
    $sidecar = "$StatusFilePath.cycle"
    if (Test-Path -LiteralPath $sidecar) {
        $text = ''
        try { $text = ([string](Get-Content -Raw -LiteralPath $sidecar)).Trim() } catch { Write-Verbose "Read-StatusCycleCounter: $sidecar unreadable: $($_.Exception.Message)" }
        $value = 0
        if ([int]::TryParse($text, [ref]$value) -and $value -gt 0) { $fromSidecar = $value }
    }
    return [int][math]::Max($fromStatus, $fromSidecar)
}

function Save-StatusCycleCounter {
<#
.SYNOPSIS
    Record the number a cycle took in the counter beside status.json.
#>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$StatusFilePath, [Parameter(Mandatory)][int]$Cycle)
    return [bool](Write-YurunaStateFile -Path "$StatusFilePath.cycle" -Content "$Cycle" -WarnOnFailure -Confirm:$false)
}

function Get-StatusRunnerResident {
<#
.SYNOPSIS
    The outer runner's report in a status document -- the framework commit
    it loaded and when it started -- as { commitSha, startedAtUtc }, or $null
    when the document carries none.
.DESCRIPTION
    Takes the document as ConvertFrom-Json returns it, with or without
    -AsHashtable. ConvertFrom-Json reads ISO-8601 text as a [datetime], which a
    [string] cast renders in the invariant short form, so a [datetime] start
    comes back as ISO-8601 round-trip text.
#>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([AllowNull()]$Document)
    $read = {
        param($Node, [string]$Name)
        if ($Node -is [System.Collections.IDictionary]) { return $Node[$Name] }
        if ($null -ne $Node -and $Node.PSObject.Properties[$Name]) { return $Node.$Name }
        return $null
    }
    $report = & $read $Document 'runnerResident'
    if ($null -eq $report) { return $null }
    $commit = [string](& $read $report 'commitSha')
    $started = & $read $report 'startedAtUtc'
    $startedText = if ($started -is [datetime]) { $started.ToUniversalTime().ToString('o', [Globalization.CultureInfo]::InvariantCulture) } else { [string]$started }
    if (-not $commit -and -not $startedText) { return $null }
    return [ordered]@{ commitSha = $commit; startedAtUtc = $startedText }
}

function Set-StatusRunnerResident {
<#
.SYNOPSIS
    Publish the outer runner's framework commit and start time in
    status.json as runnerResident; $true when written.
.DESCRIPTION
    A runner keeps the modules it imported when it started until it exits, and
    a host pull changes only what each later cycle worker loads, so this is
    the record of which code the runner itself runs. A report, not a gate.

    A whole-document read-modify-write under the shared status-file lock, read
    with ISO-8601 text kept as text, so every other field keeps what it was
    written with. A runner on a new host finds no document and creates a
    minimal one with no verdict, which the page reads as idle, as the first
    cycle start would; a document that does not parse is left for the cycle
    start to move aside, and nothing is written.
.PARAMETER ExistingOnly
    Write into an existing document only. A runner resumed by a host repair
    runs a preflight first, and a preflight writes no new status document.
#>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$StatusPath,
        [AllowEmptyString()][string]$CommitSha,
        [Parameter(Mandatory)][datetime]$StartedAtUtc,
        [switch]$ExistingOnly
    )
    if (-not $PSCmdlet.ShouldProcess($StatusPath)) { return $false }
    $jsonOption = @{}
    if ((Get-Command -Name ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $jsonOption.DateKind = 'String' }
    $lock = Enter-StatusLock -Path $StatusPath
    try {
        if (Test-Path -LiteralPath $StatusPath -PathType Leaf) {
            try {
                $doc = [IO.File]::ReadAllText($StatusPath) | ConvertFrom-Json -AsHashtable @jsonOption -ErrorAction Stop
            } catch {
                Write-Verbose "Set-StatusRunnerResident: $StatusPath does not parse; the report waits for the next runner start: $($_.Exception.Message)"
                return $false
            }
            if ($doc -isnot [System.Collections.IDictionary]) { return $false }
        } elseif ($ExistingOnly) {
            return $false
        } else {
            $doc = [ordered]@{ schemaVersion = 1; guests = @(); gitCommits = @(); history = @(); lastFailure = $null }
        }
        $doc['runnerResident'] = [ordered]@{
            commitSha    = [string]$CommitSha
            startedAtUtc = $StartedAtUtc.ToUniversalTime().ToString('o', [Globalization.CultureInfo]::InvariantCulture)
        }
        return [bool](Write-YurunaStateFileJson -Path $StatusPath -InputObject $doc -Depth 20 -Compress:$false -Confirm:$false)
    } finally { Exit-StatusLock -Lock $lock }
}

<#
.SYNOPSIS
    Publish the stable host ID the pool reads from status.json.
.DESCRIPTION
    A service-only Syzygy host may never have run a cycle. Seed an idle
    document for that host, or update only its identity in an existing one.
#>
function Initialize-StatusHostIdentity {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$StatusPath,
        [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{32}$')][string]$HostID,
        [Parameter(Mandatory)][string]$HostPlatform
    )
    if (-not $PSCmdlet.ShouldProcess($StatusPath)) { return $false }
    $lock = Enter-StatusLock -Path $StatusPath
    try {
        if (-not $lock.Held) { return $false }
        if (Test-Path -LiteralPath $StatusPath) {
            $jsonOption = @{}
            if ((Get-Command -Name ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $jsonOption.DateKind = 'String' }
            try { $doc = [IO.File]::ReadAllText($StatusPath) | ConvertFrom-Json -AsHashtable @jsonOption -ErrorAction Stop }
            catch { return $false }
            if ($doc -isnot [System.Collections.IDictionary]) { return $false }
            if ($doc['hostID'] -ceq $HostID) { return $true }
        } else {
            $doc = [ordered]@{
                schemaVersion = 1
                host          = $HostPlatform
                hostname      = [Environment]::MachineName
                guests        = @()
                gitCommits    = @()
                history       = @()
                lastFailure   = $null
            }
        }
        $doc['hostID'] = $HostID
        return [bool](Write-YurunaStateFileJson -Path $StatusPath -InputObject $doc -Depth 100 -Compress:$false -Confirm:$false)
    } finally { Exit-StatusLock -Lock $lock }
}

<#
.SYNOPSIS
    Writes a minimal "running" status.json at the very start of a cycle so the
    dashboard stops showing the previous cycle's pass/fail + per-guest pills
    while git pull, project clone, host-service restart, module re-imports and
    cycle-plan resolution run before Initialize-StatusDocument.
.DESCRIPTION
    Preserves only the fields that genuinely span cycles -- history,
    lastGetImageAt, cycle counter, repoUrl, host, hostname, and the resident
    runner's report (runnerResident). Everything else
    (overallStatus, guests[], cycleStartTimeUtc, startedAt, finishedAt, gitCommit,
    pause flags) is cycle-specific and would otherwise leak forward. Sets
    overallStatus="running" and an interim cycleStartTimeUtc/startedAt so the banner
    flips immediately; Initialize-StatusDocument overwrites both later with
    the real values once the cycle plan has resolved.
#>
function Reset-StatusDocumentForCycleStart {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$StatusFilePath)

    if (-not $PSCmdlet.ShouldProcess($StatusFilePath, (Format-YurunaOperatorMessage -Key 'runner.operator_112839be6c0da628'))) { return }

    $history        = @()
    $lastGetImageAt = $null
    $repoUrl        = $null
    $cycle          = 0
    $hostPlatform       = $null
    $hostnameValue  = $null
    $runnerResident = $null
    if (Test-Path $StatusFilePath) {
        try {
            $prev = Get-Content -Raw $StatusFilePath | ConvertFrom-Json
            if ($prev.history)        { $history        = @($prev.history) }
            if ($prev.lastGetImageAt) { $lastGetImageAt = $prev.lastGetImageAt }
            if ($prev.repoUrl)        { $repoUrl        = $prev.repoUrl }
            if ($prev.host)           { $hostPlatform       = $prev.host }
            if ($prev.hostname)       { $hostnameValue  = $prev.hostname }
            $runnerResident = Get-StatusRunnerResident -Document $prev
        } catch {
            # See https://yuruna.link/4213a0b3-017c
            $reasonMsg = $_.Exception.Message
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_7e50599bce26a067' -Arguments @{ reasonMsg = "$reasonMsg" })
            try {
                $tsStamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH-mm-ss-fffZ', [Globalization.CultureInfo]::InvariantCulture)
                $dst = $StatusFilePath -replace '\.json$', ".corrupt.$tsStamp.json"
                Move-Item -LiteralPath $StatusFilePath -Destination $dst -Force -ErrorAction Stop
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_1ece636ce3153014' -Arguments @{ dst = "$dst" })
                # Test.Status does not import the cycle-event logger, so gate the
                # emit on command existence: in a degraded context where the
                # logger is absent, the Write-Warning above is the documented
                # fallback and this must not throw (mirrors the Get-YurunaHostID
                # guard pattern).
                if (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue) {
                    Send-CycleEventSafely -EventRecord @{
                        timestamp     = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                        event         = 'status_doc_corrupt'
                        original      = [string]$StatusFilePath
                        preservedAt   = [string]$dst
                        parseError    = [string]$reasonMsg
                    }
                }
            } catch {
                Write-Verbose "Test.Status: could not rename corrupt status doc: $($_.Exception.Message)"
            }
        }
    }

    $cycle = Read-StatusCycleCounter -StatusFilePath $StatusFilePath
    $now = Get-UtcTimestamp
    $script:File = $StatusFilePath
    # A new cycle starts with no nested children, so re-arm the preserve gate to
    # $false: the `nested = {}` wipe below is authoritative and must not be
    # un-done by a preserve-merge re-reading a prior cycle's on-disk nested map.
    # Publish-CycleContext flips it back on when this cycle actually spawns one.
    $script:PreserveNested = $false
    # hostID: the stable per-host pool identity (runtime/host.uuid; distinct from
    # hostname). Resolved via Get-YurunaHostID (reads the same file the entry
    # point seeds) so this never touches the $global directly; '' when
    # Test.YurunaDirectory is not loaded (standalone status init).
    $hostIDValue = if (Get-Command Get-YurunaHostID -ErrorAction SilentlyContinue) {
        [string](Get-YurunaHostID)
    } else { '' }
    $script:Doc  = [ordered]@{
        schemaVersion  = 1
        cycleGeneration = [string]$env:YURUNA_CYCLE_GENERATION
        host           = $hostPlatform
        hostname       = $hostnameValue
        hostID         = $hostIDValue
        # The outer runner's own report (Set-StatusRunnerResident), which
        # only a runner start writes; every cycle carries it forward.
        runnerResident = $runnerResident
        cycleStartTimeUtc        = $now
        startedAt      = $now
        finishedAt     = $null
        overallStatus  = "running"
        stepPaused     = $false
        cyclePaused    = $false
        # When each hold was armed, so a consumer can report its age. Refreshed
        # from the flag files on every status write, alongside the flags.
        stepPausedSinceUtc  = ''
        cyclePausedSinceUtc = ''
        # Machine-initiated hold, distinct from the two operator pauses above:
        # the gate raises it when a lab service the host had been reaching stops
        # answering, and clears it when the service returns. Kept separate so
        # the auto-release cannot delete a pause the operator set.
        labHold        = $false
        labHoldAreas   = @()
        # gitCommits is empty until Initialize-StatusDocument runs; the
        # dashboard renders an em-dash for the commit cell in that
        # ~seconds-long window between Reset and Initialize.
        gitCommits     = @()
        repoUrl        = $repoUrl
        lastGetImageAt = $lastGetImageAt
        cycle          = $cycle
        # Cycle-scoped; null on the interim doc so a prior cycle's cause can't
        # leak into the running banner before a guest fails (matches Initialize).
        lastFailure    = $null
        guests         = @()
        # Empty until Initialize-StatusDocument resolves the cycle plan; kept
        # here so the interim "running" doc carries the same shape the
        # dashboard expects (it falls back to the flat guest list while this
        # is empty).
        sequences      = @()
        # Nested-run subtree (nodeId -> node), authored ONLY by nested
        # Debug-TestSequence child processes via the RMW helpers below. Reset to
        # empty here (the cycle owner's authoritative wipe) BEFORE any child
        # can spawn; the owner's later flushes preserve whatever children add.
        nested         = [ordered]@{}
        history        = $history
    }
    Write-StatusJson
}

<#
.SYNOPSIS
    Initializes a fresh status document for a new run and writes status.json.

.DESCRIPTION
    Creates a new status document with the provided parameters. StepNames controls
    which steps are tracked per guest (allows the caller to add Invoke-GuestWorkloadSequence
    when extension scripts are present). Preserves history, cycle count,
    lastGetImageAt and the outer runner's report from the previous status
    file if present. Returns the cycleStartTimeUtc string.

.PARAMETER GitCommits
    Array of @{ sha = '...'; repoUrl = '...' } hashtables, one per repo
    (framework, project, ...). Persisted into the status document as
    `gitCommits` and rendered as comma-separated linked SHAs in the
    dashboard. Order is preserved; the FIRST element is treated as the
    "primary" repo by the dashboard's logFileUrl helper (used to form the
    per-cycle log filename), so the runner emits the framework entry
    first by convention.
.PARAMETER GitCommit
    DEPRECATED scalar form of GitCommits. When supplied without
    GitCommits, gets wrapped into a single-element array. Kept so older
    callers (and the email-notification path that only knows the
    framework SHA) keep working without a touch-up.
.PARAMETER RepoUrl
    DEPRECATED scalar form of GitCommits. Combined with GitCommit when
    GitCommits is empty. Also persisted into the document's top-level
    `repoUrl` field for legacy-dashboard compat and as the source for
    Start-HostService.ps1's bootstrap path.
.PARAMETER Sequences
    Get-CyclePlanSequenceList gives the top-level sequences in the order that
    data/work/project/test/test.runner.yml specifies. Each entry is an ordered
    hash table with a `name` and a `guests` array. The status document keeps the
    list in `sequences`. The dashboard shows one card for each sequence in this
    order. It uses the guest keys to find the progress of each step in `guests[]`.
    For an empty list with guestSequence, the dashboard shows only the guests.
#>
function Initialize-StatusDocument {
    param(
        [string]   $StatusFilePath,
        [string]   $HostPlatform,
        [string]   $Hostname,
        [string]   $GitCommit,
        [string]   $RepoUrl    = $null,
        [object[]] $GitCommits = @(),
        [string[]] $GuestList,
        [object[]] $Sequences  = @(),
        [string[]] $StepNames = @("New-YurunaVM", "Start-YurunaVM", "New-YurunaVM.Resource")
    )
    $script:File = $StatusFilePath

    $history = @()
    $lastGetImageAt = $null
    $repoUrl = $RepoUrl
    $cycle = 0
    $runnerResident = $null
    if (Test-Path $StatusFilePath) {
        try {
            $prev = Get-Content -Raw $StatusFilePath | ConvertFrom-Json
            if ($prev.history) { $history = @($prev.history) }
            if ($prev.lastGetImageAt) { $lastGetImageAt = $prev.lastGetImageAt }
            if (-not $repoUrl -and $prev.repoUrl) { $repoUrl = $prev.repoUrl }
            $runnerResident = Get-StatusRunnerResident -Document $prev
        } catch { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_2d58523ab00f9192' -Arguments @{ value = "$_" }) }
    }
    $cycle = Read-StatusCycleCounter -StatusFilePath $StatusFilePath
    $null = Save-StatusCycleCounter -StatusFilePath $StatusFilePath -Cycle ($cycle + 1)

    # Build the gitCommits array. Callers using the new GitCommits param
    # win; otherwise wrap the legacy GitCommit + RepoUrl scalars into a
    # one-element array so existing callers keep working seamlessly.
    if (-not $GitCommits -or $GitCommits.Count -eq 0) {
        if ($GitCommit) {
            $GitCommits = @([ordered]@{ sha = $GitCommit; repoUrl = $repoUrl })
        } else {
            $GitCommits = @()
        }
    }

    $cycleStartTimeUtc = (Get-UtcTimestamp)

    $guests = foreach ($key in $GuestList) {
        $steps = foreach ($sn in $StepNames) {
            [ordered]@{ name=$sn; status="pending"; startedAt=$null; finishedAt=$null; skipped=$false; errorMessage=$null }
        }
        # provenanceFilename / provenanceUrl are populated later via
        # Set-GuestProvenance (called by Start-TestRunner once per cycle
        # after the status doc is initialized). Both default to empty so
        # a cycle with missing sidecars still serializes cleanly -- the UI
        # falls back to `guestKey` for the card title when
        # provenanceFilename is blank.
        [ordered]@{
            guestKey           = $key
            vmName             = $null
            # Top-level workload sequence(s) this guest is being driven
            # through this cycle (planner-derived). The dashboard renders
            # this above the step pills so an operator immediately sees
            # which user-defined workload is currently in flight rather
            # than just the per-OS guest key. Empty string when no plan
            # entry covers this guest (legacy guestSequence path).
            topLevel           = ''
            status             = "pending"
            steps              = @($steps)
            provenanceFilename = ''
            provenanceUrl      = ''
            # Relative URL (from framework/runner/status/) of the debug folder created
            # by Copy-FailureArtifactsToStatusLog when this guest failed
            # mid-cycle. Empty string means no folder exists for this run
            # (guest passed, or failed before any screen capture). Wired
            # into history.guestSummary at Complete-Run so the dashboard
            # can hyperlink the per-guest pill straight to the artifacts.
            failureArtifacts   = ''
            # Circuit-breaker flag: true when this guest has been quarantined
            # after repeated same-failureClass failures and is being skipped (or
            # was quarantined on this cycle's failure). quarantinedUntilCommit
            # records the framework commit in effect when it tripped; a new commit
            # releases it. Additive fields; the dashboard renders a "quarantined"
            # pill when set, so a skipped guest stays visible, not a silent pass.
            quarantined            = $false
            quarantinedUntilCommit = ''
        }
    }

    # Fresh cycle => no nested children yet; re-arm the preserve gate (see
    # Reset-StatusDocumentForCycleStart) so the empty nested map below is clean
    # even for a caller that Initializes without a preceding Reset.
    $script:PreserveNested = $false
    $hostIDValue = if (Get-Command Get-YurunaHostID -ErrorAction SilentlyContinue) {
        [string](Get-YurunaHostID)
    } else { '' }
    $script:Doc = [ordered]@{
        schemaVersion  = 1
        cycleGeneration = [string]$env:YURUNA_CYCLE_GENERATION
        host           = $HostPlatform
        hostname       = $Hostname
        hostID         = $hostIDValue
        # Carried forward like history: only a runner start writes it.
        runnerResident = $runnerResident
        cycleStartTimeUtc        = $cycleStartTimeUtc
        startedAt      = $cycleStartTimeUtc
        finishedAt     = $null
        overallStatus  = "running"
        stepPaused     = $false
        cyclePaused    = $false
        # When each hold was armed, so a consumer can report its age. Refreshed
        # from the flag files on every status write, alongside the flags.
        stepPausedSinceUtc  = ''
        cyclePausedSinceUtc = ''
        # Machine-initiated hold, distinct from the two operator pauses above:
        # the gate raises it when a lab service the host had been reaching stops
        # answering, and clears it when the service returns. Kept separate so
        # the auto-release cannot delete a pause the operator set.
        labHold        = $false
        labHoldAreas   = @()
        # `gitCommits` is the source of truth. `repoUrl` (top-level) is
        # kept as the framework URL for legacy-dashboard compat and as the
        # source Start-HostService.ps1 reads when seeding a fresh
        # status.json. We do NOT keep the old top-level `gitCommit` -- the
        # dashboard reads gitCommits[0].sha instead.
        gitCommits     = @($GitCommits)
        repoUrl        = $repoUrl
        lastGetImageAt = $lastGetImageAt
        cycle          = $cycle + 1
        # Relative URL of this cycle's folder under framework/runner/status/. Populated
        # by Start-LogFile once it builds the cycleFolder path; empty until
        # then so a status snapshot taken between Initialize-StatusDocument
        # and Start-LogFile (rare but possible during emergency cleanup)
        # still serializes cleanly. The dashboard uses this URL as the
        # base for the cycle-log link and every per-guest pill: each pill
        # navigates to "<cycleFolderUrl><vmName>/".
        cycleFolderUrl = ''
        # Top-level classified-cause summary of the most recent failure this
        # cycle (failureClass / severity / stepNumber / sequenceName /
        # reproCommand / relPath), set by Set-LastFailureSummary at failure time;
        # null until a guest fails. relPath deep-links the dashboard to
        # last_failure.json under the per-guest folder.
        lastFailure    = $null
        guests         = @($guests)
        # Ordered top-level sequences (the test.runner.yml entries) mapped to
        # the guest(s) each drives. The dashboard renders one card per entry,
        # in this order, and joins `guests` back to the guests[] array above
        # for per-step progress. Empty on the legacy guestSequence path.
        sequences      = @($Sequences)
        # Nested-run subtree (nodeId -> node). Empty at cycle start; nested
        # child processes attach their nodes via Register-NestedRunNode and
        # the owner's flushes preserve them (see the Nested-cycle region).
        nested         = [ordered]@{}
        history        = $history
    }

    Write-StatusJson
    return $cycleStartTimeUtc
}

<#
.SYNOPSIS
    Sets the vmName field for a guest in the current document.
#>
function Set-GuestVMName {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$GuestKey, [string]$VMName)
    if ($PSCmdlet.ShouldProcess($GuestKey, (Format-YurunaOperatorMessage -Key 'runner.operator_b4afbacf3b4e2c0a' -Arguments @{ vmName = "$VMName" }))) {
        $g = $script:Doc.guests | Where-Object { $_.guestKey -eq $GuestKey }
        if ($g) { $g.vmName = $VMName }
    }
}

<#
.SYNOPSIS
    Updates the top-level status of a guest and flushes status.json.
#>
function Set-GuestStatus {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$GuestKey, [string]$Status)
    if ($PSCmdlet.ShouldProcess($GuestKey, (Format-YurunaOperatorMessage -Key 'runner.operator_83365279d47a02ab' -Arguments @{ status = "$Status" }))) {
        $g = $script:Doc.guests | Where-Object { $_.guestKey -eq $GuestKey }
        if ($g) { $g.status = $Status }
        Write-StatusJson
    }
}

<#
.SYNOPSIS
    Sets the circuit-breaker quarantine flag (+ the commit it is pinned to) on a
    guest and flushes status.json, so the dashboard renders a "quarantined" pill.
#>
function Set-GuestQuarantine {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$GuestKey,
        [bool]$Quarantined,
        [string]$UntilCommit = ''
    )
    if ($PSCmdlet.ShouldProcess($GuestKey, (Format-YurunaOperatorMessage -Key 'runner.operator_e36c8213e9fb2e41' -Arguments @{ quarantined = "$Quarantined" }))) {
        $g = $script:Doc.guests | Where-Object { $_.guestKey -eq $GuestKey }
        if ($g) {
            $g.quarantined            = $Quarantined
            $g.quarantinedUntilCommit = $UntilCommit
        }
        Write-StatusJson
    }
}

<#
.SYNOPSIS
    Updates a step inside a guest and flushes status.json.
#>
function Set-StepStatus {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string] $GuestKey,
        [string] $StepName,
        [string] $Status,
        [bool]   $Skipped      = $false,
        [string] $ErrorMessage = $null
    )
    if ($PSCmdlet.ShouldProcess("$GuestKey/$StepName", (Format-YurunaOperatorMessage -Key 'runner.operator_ae9917047647fc4d' -Arguments @{ status = "$Status" }))) {
        $g = $script:Doc.guests | Where-Object { $_.guestKey -eq $GuestKey }
        if (-not $g) { return }
        $step = $g.steps | Where-Object { $_.name -eq $StepName }
        if (-not $step) { return }

        $now = (Get-UtcTimestamp)
        if ($Status -eq "running") {
            $step.startedAt = $now
        } else {
            if (-not $step.startedAt) { $step.startedAt = $now }
            $step.finishedAt = $now
        }
        $step.status  = $Status
        $step.skipped = $Skipped
        if ($ErrorMessage) { $step.errorMessage = $ErrorMessage }
        Write-StatusJson
    }
}

<#
.SYNOPSIS
    Records the classified cause + a pointer to last_failure.json on the live
    status doc, so the dashboard (and an agent reading status.json) sees the
    failureClass / severity / repro for the running cycle without re-reading the
    per-guest cycle folder.
.DESCRIPTION
    Top-level lastFailure summary, set at failure time. relPath points to the
    per-guest cycle-folder last_failure.json (resolved by the dashboard against
    the per-guest folder URL). null until a guest fails this cycle.
#>
function Set-LastFailureSummary {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$FailureClass = 'unknown',
        [string]$Severity     = 'unknown',
        [int]   $StepNumber   = 0,
        [string]$SequenceName = '',
        [string]$ReproCommand = '',
        [string]$RelPath      = '',
        [string]$GuestKey     = '',
        [string]$StepName     = '',
        [string]$ErrorMessage = '',
        [string]$VMName       = '',
        # The cause a wrapper class hides, how the class was derived and the
        # record's reason (step, crash, infra), so the summary and the history
        # rows it feeds say what failed, not only that a retry gave up.
        [string]$InnerFailureClass    = '',
        [string]$ClassificationSource = '',
        [string]$Reason               = ''
    )
    if (-not $script:Doc) { return }
    if (-not $PSCmdlet.ShouldProcess('lastFailure', (Format-YurunaOperatorMessage -Key 'runner.operator_0074e7b362cc1375' -Arguments @{ failureClass = "$FailureClass" }))) { return }
    $script:Doc.lastFailure = [ordered]@{
        failureClass = $FailureClass
        routingClass = (Resolve-RoutingClass -FailureClass $FailureClass -InnerFailureClass $InnerFailureClass).RoutingClass
        innerFailureClass    = $InnerFailureClass
        classificationSource = $ClassificationSource
        reason               = $Reason
        severity     = $Severity
        stepNumber   = [int]$StepNumber
        sequenceName = $SequenceName
        guestKey     = $GuestKey
        stepName     = $StepName
        errorMessage = $ErrorMessage
        reproCommand = $ReproCommand
        relPath      = $RelPath
        vmName       = $VMName
        recordedAt   = (Get-UtcTimestamp)
    }
    # A later failure replaces lastFailure. Keep the guest's own operation
    # even when it failed before the first VM step (for example GetImage).
    foreach ($guest in $script:Doc.guests) {
        if ($GuestKey -and $guest.guestKey -eq $GuestKey -and $guest.status -eq 'fail') {
            $guest.failureClass = $FailureClass
            $guest.stepName = $StepName
            $guest.errorMessage = $ErrorMessage
        }
    }
    Write-StatusJson
}

# Returns integer wall-clock seconds between two ISO-8601-Z
# timestamps. Null/unparseable inputs and negative deltas (rare
# clock-skew between Set-StepStatus writes) both yield 0 so the
# serialized map never has missing or negative values that would
# complicate downstream trend analysis. All step timestamps the
# runner writes are Z-suffixed UTC, so a plain DateTime.Parse
# diff is timezone-safe.
function Get-StepDurationSeconds {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'The plural is the unit, not a collection: a duration is named <name>Seconds so a bare number cannot be read in the wrong unit (docs/design/naming.md).')]
    param($StartedAt, $FinishedAt)
    if (-not $StartedAt -or -not $FinishedAt) { return 0 }
    try {
        $styles = [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal
        $s = if ($StartedAt -is [datetime]) { $StartedAt.ToUniversalTime() } else {
            [datetime]::Parse($StartedAt, [cultureinfo]::InvariantCulture, $styles)
        }
        $f = if ($FinishedAt -is [datetime]) { $FinishedAt.ToUniversalTime() } else {
            [datetime]::Parse($FinishedAt, [cultureinfo]::InvariantCulture, $styles)
        }
        $dt = ($f - $s).TotalSeconds
        if ($dt -lt 0) { return 0 }
        return [int][math]::Round($dt)
    } catch { return 0 }
}

<#
.SYNOPSIS
    Builds one history row from a cycle status document.
.DESCRIPTION
    The single definition of a history row's shape. Two paths record a
    finished cycle and both have to produce the same row: the ordinary
    end-of-cycle path (Complete-Run, holding the live in-memory
    document), and the outer runner's watchdog path, which works from
    the document re-read off disk after the inner was killed. Building
    the row in only one of them leaves a killed cycle with no trace on
    the host page at all.

    Document is anything shaped like what Initialize-StatusDocument
    builds: the live ordered hashtable, or that same JSON parsed back
    with -AsHashtable.
.PARAMETER Document
    The cycle status document to summarize.
.PARAMETER OverallStatus
    Verdict to record on the row.
.PARAMETER CycleFolderUrl
    Results folder the row links to. The caller decides, because the two
    paths genuinely differ: a cycle that completes has its folder renamed
    out of '.incomplete/' right afterwards, while a killed cycle's folder
    keeps that suffix permanently -- nothing renames it -- so stripping it
    there would point the row at a path that does not exist.
.PARAMETER FinishedAt
    Completion stamp for the row. Defaults to the document's own, which a
    killed cycle never got to write.
.PARAMETER LastFailure
    Cause to freeze into the row, overriding the document's own. The
    watchdog path supplies one because an inner that was killed never
    reached the code that classifies a failure.
.OUTPUTS
    [System.Collections.Specialized.OrderedDictionary] -- one history row.
#>
function New-CycleHistoryEntry {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Pure builder: constructs and returns the history row; changes no system state.')]
    param(
        [Parameter(Mandatory)]$Document,
        [Parameter(Mandatory)][string]$OverallStatus,
        [Parameter(Mandatory)][AllowEmptyString()][string]$CycleFolderUrl,
        [Parameter()][AllowEmptyString()][string]$FinishedAt = '',
        [Parameter()][AllowNull()]$LastFailure
    )
    $finished = if ($FinishedAt) { $FinishedAt }
                elseif ($Document.finishedAt) { [string]$Document.finishedAt }
                else { '' }
    # Tests for the parameter, not for a truthy value: an explicit $null is a
    # caller stating this cycle has no classified cause, which must not fall
    # back to whatever the document happens to carry.
    $rowFailure = if ($PSBoundParameters.ContainsKey('LastFailure')) { $LastFailure }
                  elseif ($Document.Contains('lastFailure') -and $Document.lastFailure) { $Document.lastFailure }
                  else { $null }

    # [ordered]@{} preserves insertion order so guestSummary keys keep
    # guestSequence order in the JSON. Per-guest value shape (current
    # object form vs legacy bare-string form), stepDurationsSeconds contract,
    # and dashboard fallback: https://yuruna.link/42d38664
    $guestSummary = [ordered]@{}
    $quarantinedGuestCount = 0
    foreach ($g in $Document.guests) {
        $artifacts = if ($g.Contains('failureArtifacts')) { [string]$g.failureArtifacts } else { '' }
        $stepDurationsSeconds = [ordered]@{}
        foreach ($s in $g.steps) {
            $stepDurationsSeconds[$s.name] = (Get-StepDurationSeconds $s.startedAt $s.finishedAt)
        }
        $guestEntry = [ordered]@{
            status           = $g.status
            stepDurationsSeconds = $stepDurationsSeconds
        }
        if ($artifacts) { $guestEntry.failureArtifacts = $artifacts }
        if ($g.Contains('quarantined') -and $g.quarantined) {
            $guestEntry.quarantined = $true
            # A failure can trip quarantine for the next cycle. Only a skip
            # by the gate reduced this cycle's coverage.
            if ($g.status -eq 'skipped') { $quarantinedGuestCount++ }
        }
        # Persist the failing step's message + the classified cause into the
        # history row so a row is self-describing without re-reading
        # last_failure.json (additive; old rows simply lack these keys).
        $failStep = $g.steps | Where-Object { $_.status -eq 'fail' -and $_.errorMessage } | Select-Object -First 1
        if ($failStep) { $guestEntry.errorMessage = [string]$failStep.errorMessage }
        if ($g.status -eq 'fail' -and $g.failureClass) {
            $guestEntry.failureClass = [string]$g.failureClass
            $guestEntry.stepName = [string]$g.stepName
            if ($g.errorMessage) { $guestEntry.errorMessage = [string]$g.errorMessage }
        } elseif ($rowFailure -and $rowFailure.guestKey -eq $g.guestKey) {
            $guestEntry.failureClass = [string]$rowFailure.failureClass
        }
        $guestSummary[$g.guestKey] = $guestEntry
    }

    # See https://yuruna.link/4213a0b3-017d
    $statusRank = @{ fail = 5; running = 4; pass = 3; skipped = 2; pending = 1 }
    $sequenceSummary = @(
        foreach ($seq in $Document.sequences) {
            $seqGuests  = @($seq.guests)
            $bestStatus = 'pending'
            $bestRank   = 0
            foreach ($gk in $seqGuests) {
                $gEntry = $guestSummary[$gk]
                $st = if ($gEntry) { [string]$gEntry.status } else { 'pending' }
                $r  = if ($statusRank.ContainsKey($st)) { [int]$statusRank[$st] } else { 0 }
                if ($r -gt $bestRank) { $bestRank = $r; $bestStatus = $st }
            }
            $folderUrl = $CycleFolderUrl
            if ($seqGuests.Count -eq 1) {
                $only = $guestSummary[$seqGuests[0]]
                if ($only -and $only.Contains('failureArtifacts') -and $only.failureArtifacts) {
                    $folderUrl = [string]$only.failureArtifacts
                }
            }
            [ordered]@{ name = [string]$seq.name; status = $bestStatus; folderUrl = $folderUrl }
        }
    )

    # See https://yuruna.link/4213a0b3-017e
    return [ordered]@{
        cycleStartTimeUtc          = $Document.cycleStartTimeUtc
        startedAt        = $Document.startedAt
        finishedAt       = $finished
        totalDurationSeconds = (Get-StepDurationSeconds $Document.startedAt $finished)
        overallStatus    = $OverallStatus
        degraded         = ($OverallStatus -eq 'pass' -and $quarantinedGuestCount -gt 0)
        quarantinedGuestCount = $quarantinedGuestCount
        gitCommits       = @($Document.gitCommits)
        host             = $Document.host
        hostname         = $Document.hostname
        cycleFolderUrl   = $CycleFolderUrl
        guestSummary     = $guestSummary
        sequenceSummary  = @($sequenceSummary)
        # Freeze the cycle's classified cause into the row (like gitCommits /
        # cycleFolderUrl) so a history row is self-describing; null on a pass.
        lastFailure      = $rowFailure
    }
}

<#
.SYNOPSIS
    Marks the run as finished, appends to history, and flushes status.json.
#>
function Complete-Run {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Finalizes the runner cycle and its status history unconditionally during cleanup.')]
    [CmdletBinding()]
    param([string]$OverallStatus, [int]$MaxHistoryRuns = 30)
    if ($MaxHistoryRuns -le 0) { $MaxHistoryRuns = 30 }
    # Emergency-cleanup paths (e.g. a git-pull failure before
    # Initialize-StatusDocument runs) can reach us with no doc. Silently
    # no-op rather than crashing the catch block -- nothing to finalize.
    if (-not $script:Doc) { return }
    $script:Doc.finishedAt    = (Get-UtcTimestamp)
    $script:Doc.overallStatus = $OverallStatus

    # The live URL still carries the `.incomplete/` suffix at this
    # point (Complete-Run runs before Stop-LogFile renames the folder
    # to its bare base), so strip the lifecycle suffix to record the
    # post-rename location -- the only location history rows are
    # expected to resolve to.
    $historyCycleFolderUrl = if ($script:Doc.cycleFolderUrl) {
        $script:Doc.cycleFolderUrl `
            -replace '\.incomplete(/?)$', '$1' `
            -replace '\.aborted\.[^/]+(/?)$', '$1'
    } else { '' }

    $entry = New-CycleHistoryEntry -Document $script:Doc -OverallStatus $OverallStatus `
        -CycleFolderUrl $historyCycleFolderUrl
    $script:Doc.degraded = $entry.degraded
    $script:Doc.quarantinedGuestCount = $entry.quarantinedGuestCount
    $script:Doc.history = @(@($entry) + @($script:Doc.history) | Select-Object -First $MaxHistoryRuns)
    Write-StatusJson
}

function Get-PauseFlagStamp {
    <#
    .SYNOPSIS
        The ISO-8601 moment stamped into a pause flag file, or '' when absent.
    .DESCRIPTION
        The host service writes the request time into the flag file it creates.
        Reading it back is what lets a consumer report a hold's age instead of
        only its existence. Absent file, unreadable file and empty file all
        answer '': the flag's presence is the truth about whether a hold is on,
        and this only ever adds when it started.
    .OUTPUTS
        [string]
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path $Path)) { return '' }
    try {
        return ([string](Get-Content -LiteralPath $Path -Raw -ErrorAction Stop)).Trim()
    } catch {
        Write-Verbose "pause flag stamp unreadable ($Path): $($_.Exception.Message)"
        return ''
    }
}

<#
.SYNOPSIS
    Atomically writes the in-memory document to status.json.
.DESCRIPTION
    Before serializing, refreshes $script:Doc.stepPaused and
    $script:Doc.cyclePaused from the presence of control.step-pause and
    control.cycle-pause in $env:YURUNA_RUNTIME_DIR. Those files are the
    source of truth for the two UI Pause/Continue buttons: the host
    service creates/removes them and the runner + Invoke-Sequence poll
    them. Mirroring the flags here keeps the parent's periodic status
    writes from clobbering the server-written values. The moment each
    flag was armed is mirrored alongside it (stepPausedSinceUtc /
    cyclePausedSinceUtc), so a consumer can report how long a hold has
    run -- which for a step-pause is the reading that matters, since the
    guest keeps running underneath one.

    Reads the runtime dir directly from $env:YURUNA_RUNTIME_DIR rather
    than deriving it from the status.json path (Split-Path -Parent
    $script:File) so every consumer of the pause flags -- host
    service, runner, sequence interpreter, this module -- uses the same
    single source of truth. Deriving it from the file path is correct
    only by coincidence; a caller that ever moved status.json outside
    the runtime dir would silently desync.
#>
function Write-StatusJson {
    # No document loaded -> nothing to serialize, and $script:File is empty too,
    # so a write would target an empty path. Same tolerance the sibling mutators
    # (Set-LastFailureSummary / Complete-Run / Get-CycleNumber) already grant
    # callers that reach the status helpers before a document exists.
    if (-not $script:Doc) { return }
    # Chaos tests only (Test.FaultInjection).
    if ($env:YURUNA_FAULT_POINTS) { Import-Module (Join-Path $PSScriptRoot 'Test.FaultInjection.psm1') -DisableNameChecking; Invoke-YurunaFaultPoint -Name 'status-write' }
    $runtimeDir = $env:YURUNA_RUNTIME_DIR
    $stepPauseFlag  = Join-Path $runtimeDir 'control.step-pause'
    $cyclePauseFlag = Join-Path $runtimeDir 'control.cycle-pause'
    $script:Doc.stepPaused  = (Test-Path $stepPauseFlag)
    $script:Doc.cyclePaused = (Test-Path $cyclePauseFlag)
    # The flag files carry the moment the operator armed them, so the UI can say
    # how long a hold has run rather than only that one is on. A step-pause holds
    # the runner while the guest keeps running, which makes the age of that hold
    # the operator's most useful reading -- a guest can print, and scroll away,
    # a prompt nobody is there to answer.
    $script:Doc.stepPausedSinceUtc  = Get-PauseFlagStamp -Path $stepPauseFlag
    $script:Doc.cyclePausedSinceUtc = Get-PauseFlagStamp -Path $cyclePauseFlag
    # The lab hold mirrors the same way and for the same reason: the gate writes
    # the flag from the cycle worker while this document is flushed from both
    # the runner and the host service, so re-reading the file here is what
    # stops one writer's periodic flush from clobbering the other's value. The
    # area list comes off the flag itself (a comma-joined list the gate writes),
    # not the sidecar, so a torn sidecar read cannot blank the banner.
    $labHoldFlag = Join-Path $runtimeDir 'control.lab-hold'
    $script:Doc.labHold = (Test-Path $labHoldFlag)
    $script:Doc.labHoldAreas = @(if ($script:Doc.labHold) {
        try {
            @(([string](Get-Content -LiteralPath $labHoldFlag -Raw -ErrorAction Stop)).Split(',') |
                ForEach-Object { $_.Trim() } | Where-Object { $_ })
        } catch { @() }
    } else { @() })
    # See https://yuruna.link/4213a0b3-017f
    # Every write holds the shared status-file lock, so a read-modify-write
    # by another process (the host service's pause routes, the start-cycle
    # worker, a nested run) is never interleaved with this replace.
    $ok = $false
    $lock = Enter-StatusLock -Path $script:File
    try {
        if ($script:PreserveNested) {
            # A nested child process may have written the `nested` subtree
            # since our last flush; re-read it and carry it forward so this
            # whole-doc overwrite can't erase a sub-run's tile. Only engaged
            # once a nested child may exist.
            $disk = Read-StatusDocFromDisk -StatusPath $script:File
            if ($disk -and $disk.Contains('nested')) { $script:Doc.nested = $disk.nested }
        }
        $ok = Write-YurunaStateFileJson -Path $script:File -InputObject $script:Doc -Depth 10 -Compress:$false -Confirm:$false
    } finally { Exit-StatusLock -Lock $lock }
    if (-not $ok) {
        # Surface the write failure explicitly rather than leaving it to be inferred from a
        # frozen UI (mirrors the status_doc_corrupt event emitted on the read path).
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_fe29288706c2ad6c' -Arguments @{ file = "$script:File" })
        # Same command-existence guard as the status_doc_corrupt emit above: the
        # Write-Warning is the fallback when the cycle-event logger is absent.
        if (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue) {
            Send-CycleEventSafely -EventRecord @{
                timestamp = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                event     = 'status_doc_write_failed'
                path      = [string]$script:File
            }
        }
    }
}

<#
.SYNOPSIS
    Reads the lastGetImageAt timestamp from the status file. Returns null if not set.
#>
function Get-LastImageRefreshTime {
    param([string]$StatusFilePath)
    if ($script:Doc -and $script:Doc.lastGetImageAt) {
        return $script:Doc.lastGetImageAt
    }
    if (-not (Test-Path $StatusFilePath)) { return $null }
    try {
        $doc = Get-Content -Raw $StatusFilePath | ConvertFrom-Json
        return $doc.lastGetImageAt
    } catch { $null = $_; return $null }
}

<#
.SYNOPSIS
    Records the current time as the last Save-YurunaVMImage timestamp and flushes
    status.json. No-op when no status document is loaded.
#>
function Set-LastImageRefreshTime {
    [CmdletBinding(SupportsShouldProcess)]
    param()
    if (-not $script:Doc) { return }
    if ($PSCmdlet.ShouldProcess("lastGetImageAt", (Format-YurunaOperatorMessage -Key 'runner.operator_4acb27a6c7c52996'))) {
        $script:Doc.lastGetImageAt = (Get-UtcTimestamp)
        Write-StatusJson
    }
}

function Get-CycleNumber {
<#
.SYNOPSIS
Returns the monotonic cycle counter (1, 2, 3, ...) for the current cycle.
.DESCRIPTION
Read-after-write of $script:Doc.cycle, which Initialize-StatusDocument
incremented from the previous status.json. Used by Start-LogFile to
build the zero-padded cycleStartTimeUtc portion of the cycle-folder name
("000001.YYYY-MM-DD.HH-mm-ss.HOSTNAME"). Returns 0 when no document is
loaded (emergency-cleanup callers that reach the log helpers before
Initialize-StatusDocument has run); Start-LogFile treats 0 as the
"no cycle context" case and uses it as the padded prefix verbatim.
#>
    [CmdletBinding()]
    [OutputType([int])]
    param()
    if (-not $script:Doc) { return 0 }
    if ($script:Doc.cycle) { return [int]$script:Doc.cycle }
    return 0
}

function Set-CycleFolderUrl {
<#
.SYNOPSIS
Records the URL of this cycle's folder under framework/runner/status/ so the
dashboard can build per-guest tile URLs from it.
.DESCRIPTION
Called by Start-LogFile right after it creates the cycleFolder on disk.
$RelativeUrl is the URL the dashboard (served from framework/runner/status/) uses
to navigate -- typically "log/000001.2026-05-11.16-24-39.HOST/". The
per-guest pill URL is built as "<RelativeUrl><vmName>/". Both the live
$Doc field and the per-history snapshot read this value.
#>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$RelativeUrl
    )
    if (-not $script:Doc) { return }
    if (-not $PSCmdlet.ShouldProcess('cycleFolderUrl', (Format-YurunaOperatorMessage -Key 'runner.operator_e4bb728bf76aef72' -Arguments @{ relativeUrl = "$RelativeUrl" }))) { return }
    $script:Doc.cycleFolderUrl = $RelativeUrl
    Write-StatusJson
}

function Set-GuestFailureArtifact {
<#
.SYNOPSIS
Records the relative URL of the per-guest data folder (cycleGuestData-
Folder) where this guest's diagnostics, logs, and failure artifacts
live. Set on every guest -- success or failure -- so the dashboard
tile always navigates to the same place.
.DESCRIPTION
The folder layout is one folder per guest per cycle (independent of
pass/fail), so Invoke-InnerRunner calls this function eagerly as
soon as the per-guest folder is created -- not only on failure. The
dashboard JS uses the empty-string check to decide whether to wrap the
pill in an anchor, so an empty string clears the field for contexts
that legitimately have no per-guest folder (status reset between
cycles). The JSON field name is `failureArtifacts` for back-compat
with old history rows and the dashboard JS that reads them; only the
cmdlet name is singular per PowerShell Verb-Noun convention.
#>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$GuestKey,
        [Parameter(Mandatory)][AllowEmptyString()][string]$RelativeUrl
    )
    if (-not $script:Doc) { return }
    if (-not $PSCmdlet.ShouldProcess($GuestKey, (Format-YurunaOperatorMessage -Key 'runner.operator_6082b9fff23115bc' -Arguments @{ relativeUrl = "$RelativeUrl" }))) { return }
    $g = $script:Doc.guests | Where-Object { $_.guestKey -eq $GuestKey }
    if (-not $g) { return }
    $g.failureArtifacts = $RelativeUrl
    Write-StatusJson
}

function Set-GuestTopLevel {
<#
.SYNOPSIS
    Records the cycle plan's top-level workload(s) on a guest's status entry.
.DESCRIPTION
    Each plan entry is a (top-level, guest, chain) tuple. When the same
    guest appears in multiple top-levels in one cycle (because more than
    one workload depends on it), we join the names with " + " so the
    dashboard cell stays one line. Stored in $script:Doc.guests[].topLevel
    and rendered above the step pills.
#>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$GuestKey,
        [string]$TopLevel = ''
    )
    if (-not $script:Doc) { return }
    if (-not $PSCmdlet.ShouldProcess($GuestKey, (Format-YurunaOperatorMessage -Key 'runner.operator_962bad8a53ba9ab5' -Arguments @{ topLevel = "$TopLevel" }))) { return }
    $g = $script:Doc.guests | Where-Object { $_.guestKey -eq $GuestKey }
    if (-not $g) { return }
    $g.topLevel = $TopLevel
    Write-StatusJson
}

function Set-GuestProvenance {
<#
.SYNOPSIS
    Records the base-image provenance (filename + source URL) on a
    guest's live status entry.
.DESCRIPTION
    The dashboard swaps the guest-card title from "guest.<key>" to the
    actual base-image filename when provenanceFilename is nonempty;
    blank values fall back to the guest key. provenanceUrl is kept in
    the document for operator inspection only (not rendered today).
    Both values are read once per cycle from the Save-YurunaVMImage sidecar and
    flushed to status.json via Write-StatusJson.
.PARAMETER GuestKey
    Guest identifier as it appears in $script:Doc.guests (e.g.
    "guest.ubuntu.server.24"). Silently no-ops when the key isn't found.
.PARAMETER Filename
    Base-image filename to display in the dashboard. Empty clears it.
.PARAMETER Url
    Source URL of the base image. Empty clears it.
#>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$GuestKey,
        [string]$Filename = '',
        [string]$Url      = ''
    )
    if (-not $script:Doc) { return }
    if (-not $PSCmdlet.ShouldProcess($GuestKey, (Format-YurunaOperatorMessage -Key 'runner.operator_c94df17cd3a4e1b3' -Arguments @{ filename = "$Filename"; url = "$Url" }))) { return }
    $g = $script:Doc.guests | Where-Object { $_.guestKey -eq $GuestKey }
    if (-not $g) { return }
    $g.provenanceFilename = $Filename
    $g.provenanceUrl      = $Url
    Write-StatusJson
}

function Get-GuestProvenance {
<#
.SYNOPSIS
    Returns the recorded base-image provenance for a guest as a hashtable.
.DESCRIPTION
    Mirror of Set-GuestProvenance. Returns @{ Filename=''; Url='' } when
    the guest isn't on the document or provenance hasn't been set yet,
    so callers don't have to null-guard.
.PARAMETER GuestKey
    Guest identifier as it appears in $script:Doc.guests.
#>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$GuestKey)
    $empty = @{ Filename = ''; Url = '' }
    if (-not $script:Doc) { return $empty }
    $g = $script:Doc.guests | Where-Object { $_.guestKey -eq $GuestKey }
    if (-not $g) { return $empty }
    return @{
        Filename = [string]$g.provenanceFilename
        Url      = [string]$g.provenanceUrl
    }
}

# --- REGION: Nested-cycle support
# See https://yuruna.link/4213a0b3-0180

function Get-CycleContext {
    <#
    .SYNOPSIS
        Parse the inherited cycle-context handle ($env:YURUNA_CYCLE_CONTEXT).
        Returns $null when no ancestor established a cycle -- the ABSENCE is
        the "I am the owner" signal, so entry points branch on $null.
    .OUTPUTS
        [hashtable] { cycleStartTimeUtc; ownerPid; statusPath; rootCycleFolder;
                      cycleNumber; parentId } or $null. `parentId` is the FULL
        node id of the parent under which this run must attach (empty at the
        top). A nested run's own node id is "$parentID/$name", so the id encodes
        the whole path from the cycle root and a child's node.parentId always
        equals its parent's node.id -- that's what links the dashboard tree.
    #>
    [OutputType([hashtable])]
    param()
    $raw = $env:YURUNA_CYCLE_CONTEXT
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    $ctx = $null
    try { $ctx = $raw | ConvertFrom-Json -AsHashtable } catch { return $null }
    if ($null -eq $ctx) { return $null }
    # See https://yuruna.link/4213a0b3-0181
    if ($ctx.Contains('cycleStartTimeUtc') -and $ctx['cycleStartTimeUtc'] -is [DateTime]) {
        $dt = [DateTime]$ctx['cycleStartTimeUtc']
        # An Unspecified kind is already the UTC instant that was written;
        # only a Local/Utc value carries an offset worth converting.
        $utc = if ($dt.Kind -eq [DateTimeKind]::Unspecified) {
            [DateTime]::SpecifyKind($dt, [DateTimeKind]::Utc)
        } else { $dt.ToUniversalTime() }
        $ctx['cycleStartTimeUtc'] = $utc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    }
    return $ctx
}

function Publish-CycleContext {
    <#
    .SYNOPSIS
        Publish the cycle-context handle so THIS process's child pwsh attach as
        nested nodes under $ParentID.
    .DESCRIPTION
        Called by the owner before running a host-action step (with $ParentID =
        that step's node id), and by a nested run before it spawns its own
        descendants (with $ParentID = its OWN node id). Because the child's node
        id is "$ParentID/$childName", the chain grows one segment per level and
        nesting works to any depth. Flips $script:PreserveNested so the owner's
        subsequent flushes start preserving the `nested` section children write.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$CycleStartTimeUtc,
        [Parameter(Mandatory)][string]$StatusPath,
        [Parameter(Mandatory)][string]$RootCycleFolder,
        [Parameter(Mandatory)][string]$ParentID,
        [int]$CycleNumber = 0
    )
    if (-not $PSCmdlet.ShouldProcess('YURUNA_CYCLE_CONTEXT', (Format-YurunaOperatorMessage -Key 'runner.operator_6f6c7a543250fa4b' -Arguments @{ parentId = "$ParentID" }))) { return }
    $ctx = [ordered]@{
        cycleStartTimeUtc         = $CycleStartTimeUtc
        ownerPid        = $PID
        statusPath      = $StatusPath
        rootCycleFolder = $RootCycleFolder
        cycleNumber     = [int]$CycleNumber
        parentId        = $ParentID
    }
    $env:YURUNA_CYCLE_CONTEXT = ($ctx | ConvertTo-Json -Compress -Depth 5)
    $script:PreserveNested = $true
}

function Clear-CycleContext {
    <#
    .SYNOPSIS
        Remove the child-facing context after a host-action step returns, so a
        LATER in-process step doesn't inherit a stale parentId. $script:Preserve-
        Nested stays $true for the rest of the cycle: nodes already written must
        keep surviving the owner's flushes.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param()
    if (-not $PSCmdlet.ShouldProcess('YURUNA_CYCLE_CONTEXT', (Format-YurunaOperatorMessage -Key 'runner.operator_ecb81e2285fcca0e'))) { return }
    Remove-Item -LiteralPath Env:\YURUNA_CYCLE_CONTEXT -ErrorAction SilentlyContinue
}

function Enter-StatusLock {
    <#
    .SYNOPSIS
        Acquire the cross-process critical section for a status.json
        read-modify-write. Returns an opaque lock handle for Exit-StatusLock.
    .DESCRIPTION
        Portable lock: atomic O_EXCL create of <path>.lock (FileMode.CreateNew
        fails if it exists) -- works the same on Windows / macOS / Linux, unlike
        a named Mutex (process-local off Windows). Spins with a short backoff up
        to -TimeoutMs; breaks a lock older than -StaleMs (a crashed holder must
        not wedge the cycle). On timeout it returns an UN-held handle and the
        caller proceeds unlocked: a rare lost update beats a skipped status write
        (a frozen tile), and -StaleMs bounds how long a real crash blocks us.
    #>
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [int]$TimeoutMs = 5000,
        [int]$StaleMs   = 30000
    )
    $lockPath = "$Path.lock"
    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    while ($true) {
        try {
            $fs = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            return @{ Stream = $fs; Path = $lockPath; Held = $true }
        } catch {
            # Stale-break: a lock file older than StaleMs is from a crashed holder.
            try {
                $info = Get-Item -LiteralPath $lockPath -ErrorAction Stop
                if (([DateTime]::UtcNow - $info.LastWriteTimeUtc).TotalMilliseconds -gt $StaleMs) {
                    Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
                    continue
                }
            } catch { $null = $_ }
            if ([DateTime]::UtcNow -gt $deadline) {
                Microsoft.PowerShell.Utility\Write-Verbose "Enter-StatusLock: timed out on $lockPath; proceeding unlocked."
                return @{ Stream = $null; Path = $lockPath; Held = $false }
            }
            Start-Sleep -Milliseconds 25
        }
    }
}

function Exit-StatusLock {
    <#
    .SYNOPSIS
        Release a lock handle from Enter-StatusLock (closes the stream + removes
        the lock file). No-op on an un-held handle (timeout path) or $null.
    #>
    param($Lock)
    if (-not $Lock) { return }
    if ($Lock.Stream) { try { $Lock.Stream.Close(); $Lock.Stream.Dispose() } catch { $null = $_ } }
    if ($Lock.Held -and $Lock.Path) { Remove-Item -LiteralPath $Lock.Path -Force -ErrorAction SilentlyContinue }
}

function Read-StatusDocFromDisk {
    <#
    .SYNOPSIS
        Read status.json off disk as a mutable hashtable (-AsHashtable), or
        $null when absent/unparseable. Used by the nested RMW helpers, which
        must round-trip the WHOLE document so owner fields + sibling nested
        nodes survive their targeted change.
    #>
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$StatusPath)
    if (-not (Test-Path -LiteralPath $StatusPath)) { return $null }
    try { return (Get-Content -Raw -LiteralPath $StatusPath | ConvertFrom-Json -AsHashtable) }
    catch { return $null }
}

function Update-StatusDocumentField {
    <#
    .SYNOPSIS
        Set top-level fields of status.json in place: a whole-document
        read-modify-write under the shared status-file lock. $true when written.
    .DESCRIPTION
        For writers other than the runner that owns the document: the host
        service's pause routes and the start-cycle worker. Reading fresh and
        replacing under the lock keeps another locked writer's change from
        being overwritten by a copy read before it. Nothing is written, and
        $false returned, when status.json is absent or does not parse.
    .PARAMETER StatusPath
        The status.json path.
    .PARAMETER Field
        The top-level fields to set, by name.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$StatusPath,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Field
    )
    if (-not $PSCmdlet.ShouldProcess($StatusPath)) { return $false }
    $lock = Enter-StatusLock -Path $StatusPath
    try {
        $doc = Read-StatusDocFromDisk -StatusPath $StatusPath
        if (-not $doc) { return $false }
        foreach ($name in @($Field.Keys)) { $doc[[string]$name] = $Field[$name] }
        return [bool](Write-YurunaStateFileJson -Path $StatusPath -InputObject $doc -Depth 20 -Compress:$false -Confirm:$false)
    } finally { Exit-StatusLock -Lock $lock }
}

function Register-NestedRunNode {
    <#
    .SYNOPSIS
        Attach (or refresh) this nested run's node in the shared doc's `nested`
        map. Whole-doc read-modify-write under the lock: owner fields and
        sibling nested nodes are read and rewritten untouched. Idempotent on
        $NodeID (a re-run overwrites its own prior node). No-op when status.json
        is absent (the owner hasn't initialized the cycle yet).
    .PARAMETER LogRel
        This node's HTML transcript path RELATIVE to the cycle folder (e.g.
        "nested/<id>/<id>.html"). The dashboard prepends the LIVE cycleFolderUrl
        so the link survives the owner's `.incomplete` -> bare rename.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$StatusPath,
        [Parameter(Mandatory)][string]$NodeID,
        [string]$ParentID = '',
        [Parameter(Mandatory)][string]$Name,
        [string]$Kind = 'sequence',
        [string[]]$Steps = @(),
        [string]$LogRel = '',
        [string]$CycleStartTimeUtc = ''
    )
    if (-not $PSCmdlet.ShouldProcess($NodeID, (Format-YurunaOperatorMessage -Key 'runner.operator_4e6db46ed2d2007d'))) { return }
    $lock = Enter-StatusLock -Path $StatusPath
    try {
        $doc = Read-StatusDocFromDisk -StatusPath $StatusPath
        if (-not $doc) { return }
        if (-not $doc.Contains('nested') -or $doc.nested -isnot [System.Collections.IDictionary]) { $doc.nested = @{} }
        $stepList = @(foreach ($sn in $Steps) {
            @{ name = [string]$sn; status = 'pending'; skipped = $false; startedAt = $null; finishedAt = $null; errorMessage = $null }
        })
        $doc.nested[$NodeID] = @{
            id           = $NodeID
            parentId     = $ParentID
            name         = $Name
            kind         = $Kind
            status       = 'running'
            steps        = $stepList
            logRel       = $LogRel
            cycleStartTimeUtc      = $CycleStartTimeUtc
            startedAt    = (Get-UtcTimestamp)
            finishedAt   = $null
            errorMessage = $null
        }
        Write-YurunaStateFileJson -Path $StatusPath -InputObject $doc -Depth 10 -Compress:$false -Confirm:$false | Out-Null
    } finally { Exit-StatusLock -Lock $lock }
}

function Set-NestedRunStep {
    <#
    .SYNOPSIS
        Update one step inside this nested run's node (status/startedAt/
        finishedAt/errorMessage). Whole-doc RMW under the lock; no-op when the
        node or step isn't present.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$StatusPath,
        [Parameter(Mandatory)][string]$NodeID,
        [Parameter(Mandatory)][string]$StepName,
        [Parameter(Mandatory)][string]$Status,
        [bool]$Skipped = $false,
        [string]$ErrorMessage = $null
    )
    if (-not $PSCmdlet.ShouldProcess("$NodeID/$StepName", (Format-YurunaOperatorMessage -Key 'runner.operator_7f2be7f628b6661b' -Arguments @{ status = "$Status" }))) { return }
    $lock = Enter-StatusLock -Path $StatusPath
    try {
        $doc = Read-StatusDocFromDisk -StatusPath $StatusPath
        if (-not $doc -or -not $doc.Contains('nested') -or -not $doc.nested.Contains($NodeID)) { return }
        $node = $doc.nested[$NodeID]
        $step = @($node.steps) | Where-Object { $_.name -eq $StepName } | Select-Object -First 1
        if (-not $step) { return }
        $now = (Get-UtcTimestamp)
        if ($Status -eq 'running') { $step.startedAt = $now }
        else {
            if (-not $step.startedAt) { $step.startedAt = $now }
            $step.finishedAt = $now
        }
        $step.status  = $Status
        $step.skipped = $Skipped
        if ($ErrorMessage) { $step.errorMessage = $ErrorMessage }
        Write-YurunaStateFileJson -Path $StatusPath -InputObject $doc -Depth 10 -Compress:$false -Confirm:$false | Out-Null
    } finally { Exit-StatusLock -Lock $lock }
}

function Set-NestedRunStatus {
    <#
    .SYNOPSIS
        Set this nested run's node top-level status + finishedAt (+ optional
        errorMessage). Whole-doc RMW under the lock; no-op when the node isn't
        present.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$StatusPath,
        [Parameter(Mandatory)][string]$NodeID,
        [Parameter(Mandatory)][string]$Status,
        [string]$ErrorMessage = ''
    )
    if (-not $PSCmdlet.ShouldProcess($NodeID, (Format-YurunaOperatorMessage -Key 'runner.operator_2421d934c8fe2461' -Arguments @{ status = "$Status" }))) { return }
    $lock = Enter-StatusLock -Path $StatusPath
    try {
        $doc = Read-StatusDocFromDisk -StatusPath $StatusPath
        if (-not $doc -or -not $doc.Contains('nested') -or -not $doc.nested.Contains($NodeID)) { return }
        $node = $doc.nested[$NodeID]
        $node.status = $Status
        if ($Status -ne 'running') { $node.finishedAt = (Get-UtcTimestamp) }
        if ($ErrorMessage) { $node.errorMessage = $ErrorMessage }
        Write-YurunaStateFileJson -Path $StatusPath -InputObject $doc -Depth 10 -Compress:$false -Confirm:$false | Out-Null
    } finally { Exit-StatusLock -Lock $lock }
}

Export-ModuleMember -Function Get-PauseFlagStamp, Read-StatusCycleCounter, Save-StatusCycleCounter, Get-StatusRunnerResident, Set-StatusRunnerResident, Initialize-StatusHostIdentity, Reset-StatusDocumentForCycleStart, Initialize-StatusDocument, Set-GuestVMName, Set-GuestStatus, Set-GuestQuarantine, Set-StepStatus, Set-LastFailureSummary, Set-GuestProvenance, Get-GuestProvenance, Set-GuestTopLevel, Set-GuestFailureArtifact, Set-CycleFolderUrl, Get-CycleNumber, Complete-Run, New-CycleHistoryEntry, Write-StatusJson, Get-LastImageRefreshTime, Set-LastImageRefreshTime, Get-CycleContext, Publish-CycleContext, Clear-CycleContext, Enter-StatusLock, Exit-StatusLock, Read-StatusDocFromDisk, Update-StatusDocumentField, Register-NestedRunNode, Set-NestedRunStep, Set-NestedRunStatus
