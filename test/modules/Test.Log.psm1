<#PSScriptInfo
.VERSION 2026.12.14
.GUID 429770ab-d272-43a0-985e-672863545e2c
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

# See https://yuruna.link/4213a0b3-0099
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
    Justification = 'global:__YurunaLogFile is the cross-module log-file handle read by Yuruna.Log.psm1; global:__YurunaCycleFolder is the cycle folder path read by failure / diagnostics handlers; global:__YurunaCycleStartTimeUtc is the stable per-cycle correlation key stamped on every NDJSON event by Write-CycleNdjsonEvent; global:__YurunaRunId is the per-runner-process GUID stamped on every NDJSON event so a multi-host pool consumer can join (runID, cycleStartTimeUtc) to identify a specific cycle on a specific host. All four are intentionally process-wide.')]
param()

# Per-runner-process correlation ID. Generated once at module load and
# reused for the life of the process; a -Force re-import preserves the
# existing GUID so a mid-run `git pull` reload doesn't split one cycle's
# stream across two runIds. New outer / inner / Debug-TestSequence processes
# get their own GUIDs because each starts with a fresh global scope.
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
if (-not (Get-Variable -Name '__YurunaRunId' -Scope Global -ErrorAction SilentlyContinue) -or
    -not $global:__YurunaRunID) {
    $global:__YurunaRunID = [Guid]::NewGuid().ToString()
}

# --- REGION: Cycle-log rotation policy
# Bound the per-host cycle-log directory: at CYCLE_HISTORY_TRIGGER folders
# the oldest move to history.YYYY-MM-DD/, keeping CYCLE_HISTORY_KEEP at top
# level under a CYCLE_HISTORY_LIMIT hard ceiling. Code constants by design
# -- NOT in test.config.yml. See docs/definition.md (Cycle-folder rotation policy).
$script:CycleHistoryLimit   = 1000
$script:CycleHistoryKeep    = 30
$script:CycleHistoryTrigger = 120

function Get-CycleFolderIdentity {
    <#
    .SYNOPSIS
        Strip the lifecycle suffix from a cycle folder leaf name so the
        return value is the cycle's stable IDENTITY rather than its
        on-disk location.
    .DESCRIPTION
        A cycle folder moves through three on-disk names:

          `<base>.incomplete`        in progress (set by Start-LogFile)
          `<base>`                   clean close (set by Stop-LogFile rename)
          `<base>.aborted.<UTC>`     boot-detected crash (set by startup recovery)

        Every NDJSON event records `cycleFolder` as the bare `<base>` --
        the cycle's identity, not its transient location -- so a
        streaming consumer joins events across the rename boundary
        without seeing the suffix flip mid-cycle. Callers that need to
        FIND the on-disk artifacts try `<base>` first, then
        `<base>.incomplete`, then `<base>.aborted.*`.
    .PARAMETER Path
        Either an absolute folder path or a bare leaf name; both work.
    .OUTPUTS
        [string] The base identity (no suffix).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)
    $leaf = Split-Path -Leaf $Path
    return ($leaf -replace '\.incomplete$', '' -replace '\.aborted\.[^/\\]+$', '')
}

function Get-CycleFailureIndexIdentity {
    <#
    .SYNOPSIS
        The cycle a failure index belongs to: the runner's cycle generation, else
        this run's id, else '' (no index is kept).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
        Justification = 'global:__YurunaRunId is the per-run identity Start-LogFile stamps on events; read here only.')]
    param()
    if ($env:YURUNA_CYCLE_GENERATION) { return [string]$env:YURUNA_CYCLE_GENERATION }
    if ($global:__YurunaRunID) { return "run:$($global:__YurunaRunID)" }
    return ''
}

function Add-CycleFailureIndexRow {
    <#
    .SYNOPSIS
        Add the log root's failure record to this cycle's failure index,
        cycle_failures.json beside it, one row per failing guest or stage.
    .DESCRIPTION
        The root last_failure.json holds only the newest record and every
        sequence start clears it, so on a cycle that carries on past a failure
        the record a recovery decision reads is gone by the end of the cycle, or
        is a later guest's. The index is not cleared by a sequence start: it
        belongs to one cycle (Get-CycleFailureIndexIdentity) and starts over when
        another cycle writes to it. A row is keyed by the record's VM, else its
        stage; a newer record of the same failure replaces its row in place, so
        the rows stay in the order the failures happened. Get-LastFailureFact
        reads the first row -- the cycle's first failure -- before the root
        record, and Stop-LogFile archives the index into the cycle folder as
        failures.json. A root record written before this cycle started is an
        earlier run's and is not indexed. Best-effort, like the mirror.
    .OUTPUTS
        [bool] $true when the index was written.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
        Justification = 'global:__YurunaCycleStartTimeUtc is the cycle start Start-LogFile publishes; read here only.')]
    param([Parameter(Mandatory)][string]$LogDir)
    $identity = Get-CycleFailureIndexIdentity
    $src = Join-Path $LogDir 'last_failure.json'
    if (-not $identity -or -not (Test-Path -LiteralPath $src -PathType Leaf)) { return $false }
    try {
        if ($global:__YurunaCycleStartTimeUtc) {
            $cycleStart = [datetime]::Parse([string]$global:__YurunaCycleStartTimeUtc, [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
            if ([IO.File]::GetLastWriteTimeUtc($src) -lt $cycleStart.AddSeconds(-2)) { return $false }
        }
        $record = Get-Content -LiteralPath $src -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if ($record -isnot [System.Collections.IDictionary]) { return $false }
        $context = if ($record['context'] -is [System.Collections.IDictionary]) { $record['context'] } else { @{} }
        $key = if ($record['vmName']) { "vm:$($record['vmName'])" }
            elseif ($context['stage']) { "stage:$($context['stage'])" }
            elseif ($record['action']) { "stage:$($record['action'])" }
            else { 'cycle' }
        $path = Join-Path $LogDir 'cycle_failures.json'
        $index = $null
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            try { $index = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
            catch { Write-Verbose "Add-CycleFailureIndexRow: starting a new index over an unreadable one: $($_.Exception.Message)" }
        }
        if ($index -isnot [System.Collections.IDictionary] -or [string]$index['identity'] -cne $identity) {
            $index = [ordered]@{ schemaVersion = 1; identity = $identity; rows = @() }
        }
        $rows = [System.Collections.Generic.List[object]]::new()
        $replaced = $false
        foreach ($row in @($index['rows'])) {
            if ($row -is [System.Collections.IDictionary] -and [string]$row['key'] -ceq $key) {
                $rows.Add([ordered]@{ key = $key; record = $record }); $replaced = $true
            } elseif ($null -ne $row) { $rows.Add($row) }
        }
        if (-not $replaced) { $rows.Add([ordered]@{ key = $key; record = $record }) }
        $index['rows'] = @($rows)
        if (Get-Command Write-YurunaStateFileJson -ErrorAction SilentlyContinue) {
            return [bool](Write-YurunaStateFileJson -Path $path -InputObject $index -Depth 20 -Confirm:$false)
        }
        [IO.File]::WriteAllText($path, ($index | ConvertTo-Json -Depth 20), [Text.UTF8Encoding]::new($false))
        return $true
    } catch {
        Write-Verbose "Add-CycleFailureIndexRow: the failure index was not updated: $($_.Exception.Message)"
        return $false
    }
}

function Copy-CycleFailureRecord {
    <#
    .SYNOPSIS
        Mirror the log root's last_failure.json into the cycle folder, and into
        the failing guest's own folder inside it, so the classified record
        outlives the root copy it was written to and can never be read as
        another guest's.
    .DESCRIPTION
        last_failure.json is written to the SHARED log root ($env:YURUNA_LOG_DIR)
        while a cycle runs, and every sequence start clears it there so one
        sequence's step location can never be reported as the next one's. On a
        host that runs several guests per cycle and does not stop at the first
        failure, that clear falls between a failing guest's record and the end of
        the cycle: the schema-v2 record the notifier, the warm-resume checkpoint
        and the remediation dispatcher all route on is gone before any of them
        looks, and the cycle closes with no failure evidence at all. Copying into
        the per-cycle folder the moment the record is classified makes it survive
        both that clear and a later guest's record replacing the root copy.

        Two destinations, not one. <cycleFolder>/last_failure.json keeps the
        cycle self-describing when the failure is host-level or names no guest.
        <cycleFolder>/<vmName>/last_failure.json is the copy that cannot be
        attributed to the wrong guest: two guests failing in one cycle keep
        separate records instead of overwriting each other in one shared file,
        and a guest whose own failure produced no record at all is left with an
        empty folder rather than its predecessor's cause. It is also what the
        dashboard deep-links to -- a failure summary's relPath resolves under
        cycleFolderUrl + vmName.

        The guest identity comes from the record itself (its vmName field), not
        from the caller, so no writer has to thread it in. A record that names no
        VM -- a bootstrap, planner or host-stage failure -- gets the cycle-folder
        copy alone, exactly as it did before there was a per-guest copy.

        Every writer of the root record calls this, so the destinations hold a
        MIRROR of the record rather than a snapshot of one moment of it: an
        enrichment that rewrites the root (a host-network re-file, a guest
        execution tail) re-mirrors and every copy stays equal.

        A root copy OLDER than a mirror is not copied over it. Equal-or-newer is
        what a write or an enrichment of this cycle's record produces; older
        means the root holds a record nothing wiped -- an earlier run's -- while
        the mirror is this cycle's own, and overwriting it would hand the cycle a
        failure it never had.

        Best-effort by contract: no cycle folder, no record, or an unwritable
        destination leaves the root copy exactly as it was.
    .PARAMETER LogDir
        Directory holding the live record. Defaults to $env:YURUNA_LOG_DIR.
    .PARAMETER CycleFolder
        Destination cycle folder. Defaults to the cycle-folder handle
        Start-LogFile set.
    .OUTPUTS
        [bool] $true when at least one copy landed.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
        Justification = 'global:__YurunaCycleFolder is the cross-module cycle-folder handle set by Start-LogFile; read here as the default mirror destination.')]
    param(
        [string]$LogDir,
        [string]$CycleFolder
    )
    if (-not $LogDir)      { $LogDir      = [string]$env:YURUNA_LOG_DIR }
    if (-not $CycleFolder) { $CycleFolder = [string]$global:__YurunaCycleFolder }
    if (-not $LogDir) { return $false }
    # The index lives in the log root, so a failure before the cycle folder
    # exists (a bootstrap stage) is indexed too.
    $null = Add-CycleFailureIndexRow -LogDir $LogDir
    if (-not $CycleFolder) { return $false }
    $src = Join-Path $LogDir 'last_failure.json'
    $copied = $false
    try {
        $srcItem = Get-Item -LiteralPath $src -ErrorAction Stop
        $destinations = @((Join-Path $CycleFolder 'last_failure.json'))
        # Read the guest out of the record rather than asking the caller: the
        # infra writers know a VM name at some of their call sites and not at
        # others, and a mirror that depended on which one fired would be
        # silently missing on half of them. The name reaches a path here, so a
        # value carrying a separator or a relative-directory token is refused
        # instead of being allowed to escape the cycle folder.
        $vmName = ''
        try {
            $rawRecord = Get-Content -LiteralPath $src -Raw -ErrorAction Stop
            if ($rawRecord) {
                $parsedRecord = $rawRecord | ConvertFrom-Json -AsHashtable -ErrorAction Stop
                if ($parsedRecord -is [System.Collections.IDictionary]) { $vmName = [string]$parsedRecord['vmName'] }
            }
        } catch {
            Write-Verbose "Copy-CycleFailureRecord: could not read the guest name out of the record: $($_.Exception.Message)"
            $vmName = ''
        }
        if ($vmName -match '[\\/:]' -or $vmName -eq '.' -or $vmName -eq '..') { $vmName = '' }
        if ($vmName) {
            $guestFolder = Get-CycleGuestDataFolder -VMName $vmName -CycleFolder $CycleFolder -Confirm:$false
            if ($guestFolder) { $destinations += (Join-Path $guestFolder 'last_failure.json') }
        }
        foreach ($dst in $destinations) {
            try {
                # Bootstrap stages run before Start-LogFile and write the record
                # INTO the cycle folder already; copying a file onto itself throws.
                if ([System.IO.Path]::GetFullPath($src) -eq [System.IO.Path]::GetFullPath($dst)) { continue }
                $dstItem = Get-Item -LiteralPath $dst -ErrorAction SilentlyContinue
                if ($dstItem -and $srcItem.LastWriteTimeUtc -lt $dstItem.LastWriteTimeUtc) { continue }
                Copy-Item -LiteralPath $src -Destination $dst -Force -ErrorAction Stop
                $copied = $true
            } catch {
                Write-Verbose "Copy-CycleFailureRecord: could not mirror last_failure.json to ${dst}: $($_.Exception.Message)"
            }
        }
    } catch {
        Write-Verbose "Copy-CycleFailureRecord: could not mirror last_failure.json into the cycle folder: $($_.Exception.Message)"
    }
    return $copied
}

function Format-CycleFolderBaseName {
<#
.SYNOPSIS
    Builds the cycleFolder base name: "000001.YYYY-MM-DD.HH-mm-ss.HOSTID".
.DESCRIPTION
    Single source of truth for the format so Start-LogFile, the per-guest
    folder helper, and the dashboard JS all produce identical strings.
    The 4th segment is the stable per-host hostID (runtime/host.uuid), NOT
    the hostname: the cycleFolder name surfaces in the pool aggregator's
    cycleFolderUrl (the dashboard deep-link + /api/v1/pool-status), which
    must stay hostname-free so the unauthenticated pool view discloses no
    hostnames. CycleNumber is zero-padded to 6 digits per spec; CycleStartTimeUtc is
    parsed as an ISO-8601 UTC timestamp and split into date + time-with-
    dashes (colons can't appear in filenames on Windows/macOS volumes).
#>
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [int]$CycleNumber,
        [Parameter(Mandatory)] [string]$CycleStartTimeUtc,
        # Optional: empty/missing yields the 'unknown-host' placeholder
        # below. A Mandatory string param would REJECT an empty string,
        # which a one-shot caller with no host identity legitimately
        # produces -- and would throw mid-cycle in Start-LogFile.
        [string]$HostID = ''
    )
    $padded = '{0:D6}' -f $CycleNumber
    # CycleStartTimeUtc is "2026-05-11T16:24:39Z" -- index 0..9 is the date,
    # index 11..18 is HH:mm:ss. Defensive .Length checks so a caller
    # passing a non-ISO timestamp (Debug-TestSequence.ps1 one-shots) still
    # yields a usable folder name with whatever the substring produces.
    $cycleDate = if ($CycleStartTimeUtc.Length -ge 10) { $CycleStartTimeUtc.Substring(0,10) } else { 'unknown-date' }
    $cycleTime = if ($CycleStartTimeUtc.Length -ge 19) { ($CycleStartTimeUtc.Substring(11,8) -replace ':','-') } else { 'unknown-time' }
    # 4th segment: the opaque hostID (keeps the name hostname-free). The
    # 'unknown-host' placeholder only applies to a one-shot caller with no
    # host identity established; it preserves the 4-segment shape that the
    # rotation/recovery patterns (^\d{6}\..+\..+\..+) require.
    $hostSeg = if ([string]::IsNullOrWhiteSpace($HostID)) { 'unknown-host' } else { $HostID }
    return "$padded.$cycleDate.$cycleTime.$hostSeg"
}

function Get-LogDir {
    <#
    .SYNOPSIS
        Returns the test/status/log directory path, creating it if needed.
    #>
    param([string]$TestRoot)
    $logDir = Join-Path -Path $TestRoot -ChildPath "status" -AdditionalChildPath "log"
    if (-not (Test-Path $logDir)) {
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null
    }
    return $logDir
}

function Invoke-CycleLogRotation {
    <#
    .SYNOPSIS
        Rotate old cycle folders into a dated history.YYYY-MM-DD bucket
        once the top-level count reaches CYCLE_HISTORY_TRIGGER.
    .DESCRIPTION
        Idempotent: below the trigger, the function returns 0 after a single
        directory listing. At or above the trigger, sorts cycle folders by
        name descending (lexicographic order matches cycle-number order
        because of the 6-digit prefix), keeps the most recent
        CYCLE_HISTORY_KEEP at the top level, and moves the remainder
        into history.YYYY-MM-DD/. Trimming at the trigger (well below the
        CYCLE_HISTORY_LIMIT ceiling) bounds the steady-state count near the
        trigger rather than letting it swing KEEP..LIMIT between trims. If
        that history folder already exists from a prior rotation on the same
        date, the older cycles are merged in via per-folder Move-Item.

        Cycle-folder names match `^\d{6}\..+\..+\..+` (cycle-number,
        date, time, host). Operator-created folders or pre-existing
        history.* buckets are skipped by the filter so a manual
        bookkeeping folder isn't swept into a rotation bucket.
    .OUTPUTS
        [int] number of cycle folders moved (0 when no rotation fired).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][string]$LogDir
    )
    if (-not (Test-Path -LiteralPath $LogDir)) { return 0 }
    # Cheap pre-count: enumerate names only and bail before the Sort-Object when
    # below the trigger (the common per-cycle case), so the steady-state per-cycle
    # cost is a directory listing rather than a full sort of up to CycleHistoryTrigger
    # folders. The full listing + sort runs only when a rotation actually fires.
    $cycleCount = @(Get-ChildItem -LiteralPath $LogDir -Directory -Name -ErrorAction SilentlyContinue |
        Where-Object { $_ -match '^\d{6}\..+\..+\..+' }).Count
    if ($cycleCount -lt $script:CycleHistoryTrigger) { return 0 }
    $cycleFolders = @(Get-ChildItem -LiteralPath $LogDir -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^\d{6}\..+\..+\..+' } |
        Sort-Object Name -Descending)
    if ($cycleFolders.Count -lt $script:CycleHistoryTrigger) { return 0 }
    $keep    = @($cycleFolders | Select-Object -First $script:CycleHistoryKeep)
    $moveSet = @($cycleFolders | Select-Object -Skip $script:CycleHistoryKeep)
    if ($moveSet.Count -eq 0) { return 0 }
    $today      = (Get-Date).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    $historyDir = Join-Path $LogDir "history.$today"
    if (-not $PSCmdlet.ShouldProcess($historyDir, (Format-YurunaOperatorMessage -Key 'runner.operator_5085bed43884280d' -Arguments @{ count = "$($moveSet.Count)" }))) { return 0 }
    if (-not (Test-Path -LiteralPath $historyDir)) {
        try {
            New-Item -ItemType Directory -Path $historyDir -Force -ErrorAction Stop | Out-Null
        } catch {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_462acb4e4f822430' -Arguments @{ historyDir = "$historyDir"; message = "$($_.Exception.Message)" })
            return 0
        }
    }
    $moved = 0
    foreach ($folder in $moveSet) {
        $dest = Join-Path $historyDir $folder.Name
        try {
            Move-Item -LiteralPath $folder.FullName -Destination $dest -Force -ErrorAction Stop
            $moved++
        } catch {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_449f68b7942ea5c6' -Arguments @{ name = "$($folder.Name)"; historyDir = "$historyDir"; message = "$($_.Exception.Message)" })
        }
    }
    Send-CycleEventSafely -EventRecord @{
        timestamp     = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
        event         = 'cycle_log_rotated'
        historyFolder = "history.$today"
        moved         = [int]$moved
        kept          = [int]$keep.Count
        limit         = $script:CycleHistoryLimit
        trigger       = $script:CycleHistoryTrigger
        keepCount     = $script:CycleHistoryKeep
    }
    # Write-Information (not Write-Output) so the caller's `$n = Invoke-
    # CycleLogRotation ...` receives only the [int] return value; pipeline
    # pollution would otherwise turn the assignment into an array.
    Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_11be2539819e732c' -Arguments @{ moved = "$moved"; historyDir = "$historyDir"; count = "$($keep.Count)" }) -InformationAction Continue
    return $moved
}

function Get-YurunaLogPreamble {
    <#
    .SYNOPSIS
        Shared HTML preamble for cycle + nested transcripts.
    .DESCRIPTION
        The <pre> wraps long lines (pre-wrap) so a wide command line or URL in
        the transcript does not force horizontal scrolling. The cache-control
        meta tags MIRROR the HTTP headers the host service already sends
        (`Cache-Control: no-store, no-cache, must-revalidate`) so a bfcache
        (back/forward) restore, a mirrored copy, or a direct file:// open still
        re-fetches instead of showing a stale in-progress log. Meta tags are
        advisory but bake the directive into the file itself; keeping them equal
        to the header avoids the split-brain of a max-age meta contradicting a
        no-store header. Factored so Start-LogFile (owner cycle) and
        Start-NestedLogFile (nested sub-run) emit an identical header.
    #>
    [OutputType([string])]
    param()
    $context = Get-YurunaOperatorLocale
    $title = [System.Net.WebUtility]::HtmlEncode((Format-YurunaOperatorMessage -Key 'runner.transcript_title'))
    $html = @'
<!DOCTYPE html>
<html lang="__YURUNA_LOG_LANG__" dir="__YURUNA_LOG_DIR__"><head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta http-equiv="Cache-Control" content="no-store, no-cache, must-revalidate">
<meta http-equiv="Pragma" content="no-cache">
<meta http-equiv="Expires" content="0">
<title>__YURUNA_LOG_TITLE__</title>
<style>
/* The transcript declares light explicitly rather than inheriting whatever the
   browser decides. Every color below is measured against this white, so a
   forced-dark rendering would invalidate all of them at once. */
:root { color-scheme: light; }
body { background: #fff; color: #111827; }
h1 { font: inherit; font-weight: 700; margin: 0 0 8px; }
/* Severity rides as a CSS class on every line. Each cue is a WORD before it
   is a color: the prefix survives a monochrome display, a color-vision
   difference and a screen reader, none of which a hue reaches. The colors
   are secondary and each clears 4.5:1 on the white above. */
.log-error::before   { content: "ERROR "; }
.log-warning::before { content: "WARNING "; }
.log-debug::before   { content: "DEBUG "; }
.log-verbose::before { content: "VERBOSE "; }
.log-error   { color: #b91c1c; }
.log-warning { color: #92400e; }
.log-debug   { color: #4b5563; }
.log-verbose { color: #4b5563; }
/* The step rules are the transcript's only structure, and a reader with no
   outline has to scroll tens of kilobytes of one <pre> to find a step. They
   carry a heading ROLE rather than being wrapped in <h2>, because <pre> takes
   phrasing content: the role puts the step list in the document outline
   without putting flow content where the parser does not accept it. */
.log-step { font-weight: 700; }
</style>
</head><body>
<h1>__YURUNA_LOG_TITLE__</h1>
<pre style="white-space: pre-wrap; word-wrap: break-word; overflow-x: auto;">
'@
    return $html.Replace('__YURUNA_LOG_LANG__', $context.ResolvedTag).Replace('__YURUNA_LOG_DIR__', $context.Direction).Replace('__YURUNA_LOG_TITLE__', $title)
}

function Start-LogFile {
    <#
    .SYNOPSIS
        Creates this cycle's folder and starts logging Write-* output
        to the HTML file inside it.
    .DESCRIPTION
        Folder layout:
            test/status/log/000001.YYYY-MM-DD.HH-mm-ss.HOSTID/
                000001.YYYY-MM-DD.HH-mm-ss.HOSTID.html
                <vmName>/        <- created lazily by per-guest helper
                    <date>-<time>.system.diagnostic.<id>.txt
                    raw_*.png/raw_*.txt    (on failure)
                    failure_screenshot.png (on failure)
                    failure_ocr.txt        (on failure)
        Sets:
          $global:__YurunaLogFile      absolute path of the HTML file
          $global:__YurunaCycleFolder absolute path of the cycle folder
        so the Yuruna.Log proxy module appends to the right file and
        downstream helpers (Copy-FailureArtifactsToStatusLog,
        saveSystemDiagnostic action) can locate per-guest subfolders
        without having to plumb the path through every call site.
    .OUTPUTS
        The absolute path to the HTML log file (existing callers store
        it as $LogFile and pass it around).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [string]$TestRoot,
        [Parameter(Mandatory)] [string]$CycleStartTimeUtc,
        [Parameter(Mandatory)] [string]$Hostname,
        # Monotonic cycle counter (1, 2, 3, ...). Defaults to 0 for
        # callers without cycle context (Debug-TestSequence.ps1); the
        # resulting folder is 000000.YYYY-MM-DD.HH-mm-ss.HOSTID which
        # is still unique-per-invocation thanks to the timestamp.
        [int]$CycleNumber = 0,
        # The commits this cycle runs, in the {sha, repoUrl} shape
        # status.json publishes: framework entry first, project entry
        # second when the cycle cloned one. Untyped so the caller's
        # ordered dicts arrive unconverted; omitted by drivers that
        # have no commit context.
        [AllowNull()][AllowEmptyCollection()]$GitCommits
    )
    $logDir = Get-LogDir -TestRoot $TestRoot
    # Cap the top-level cycle folder count before allocating a new one.
    # The function is a fast no-op below CYCLE_HISTORY_TRIGGER, so the cost
    # is one Get-ChildItem per cycle even on a brand-new install.
    try {
        Invoke-CycleLogRotation -LogDir $logDir -Confirm:$false | Out-Null
    } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_e23d469e44d81f4b' -Arguments @{ message = "$($_.Exception.Message)" })
    }
    # The cycleFolder name carries the opaque hostID (hostname-free; see
    # Format-CycleFolderBaseName), resolved from the runner-set global with a
    # fresh-read fallback so one-shot drivers still produce a usable name.
    $folderHostID = if ($global:__YurunaHostID) {
        [string]$global:__YurunaHostID
    } elseif (Get-Command Get-YurunaHostID -ErrorAction SilentlyContinue) {
        [string](Get-YurunaHostID)
    } else { '' }
    $cycleBase = Format-CycleFolderBaseName -CycleNumber $CycleNumber -CycleStartTimeUtc $CycleStartTimeUtc -HostID $folderHostID
    # See https://yuruna.link/4213a0b3-009a
    $cycleFolder = Join-Path $logDir "$cycleBase.incomplete"
    $logFile = Join-Path $cycleFolder "$cycleBase.html"
    if ($PSCmdlet.ShouldProcess($logFile, (Format-YurunaOperatorMessage -Key 'runner.operator_c63cab32a51863c0'))) {
        if (-not (Test-Path $cycleFolder)) {
            New-Item -ItemType Directory -Path $cycleFolder -Force | Out-Null
        }
        # Cycle-folder lifecycle marker. A `.incomplete` sidecar file
        # inside the cycle folder carries the cycleStartTimeUtc / pid / startedAtUtc
        # for the startup recovery. Layers with the folder-name
        # suffix: the folder name signals "in progress / clean close /
        # aborted" at a glance; the marker file carries the forensic
        # detail (which pid, which cycleStartTimeUtc).
        $incompleteMarker = Join-Path $cycleFolder '.incomplete'
        $markerPayload = [ordered]@{
            cycleStartTimeUtc      = [string]$CycleStartTimeUtc
            cycleNumber  = [int]$CycleNumber
            cycleFolder  = $cycleBase
            startedAtUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
            pid          = $PID
            hostname     = [string]$Hostname
        }
        # Atomic write via the shared state-file helper. Best-effort
        # by design: if the marker can't land, the cycle still
        # proceeds -- worst case the startup recovery won't see
        # this cycle as crashed, which is the safe direction (a
        # cleanly-finished cycle that lost its marker write looks
        # the same as one that never started).
        if (Get-Command Write-YurunaStateFileJson -ErrorAction SilentlyContinue) {
            $null = Write-YurunaStateFileJson -Path $incompleteMarker -InputObject $markerPayload -Confirm:$false
        } else {
            try {
                $markerJson = $markerPayload | ConvertTo-Json -Compress
                [System.IO.File]::WriteAllText($incompleteMarker, $markerJson, [System.Text.UTF8Encoding]::new($false))
            } catch {
                Write-Verbose "Could not write $incompleteMarker (nonfatal): $($_.Exception.Message)"
            }
        }
        # HTML preamble (shared with the nested transcript, see Get-YurunaLogPreamble).
        $preamble = Get-YurunaLogPreamble
        $preamble | Microsoft.PowerShell.Utility\Out-File -FilePath $logFile -Encoding utf8 -ErrorAction SilentlyContinue
        $global:__YurunaLogFile = $logFile
        $global:__YurunaCycleFolder = $cycleFolder
        # A new cycle folder is a new stream: its ledger starts empty, and its
        # first loss warns again.
        $script:CycleEventDelivery = [ordered]@{ attempted = 0; delivered = 0; dropped = 0; lastDroppedEvent = ''; lastDropReason = ''; lastDropAtUtc = '' }
        $script:CycleEventDropWarned = $false
        # See https://yuruna.link/4213a0b3-009b
        $global:__YurunaCycleIdentity = Get-CycleFolderIdentity -Path $cycleFolder
        # See https://yuruna.link/4213a0b3-009c
        $global:__YurunaCycleStartTimeUtc = [string]$CycleStartTimeUtc
        # Fallback: import the proxy module if not already loaded
        if (-not (Get-Module Yuruna.Log)) {
            $repoRoot = Split-Path -Parent (Split-Path -Parent $TestRoot)
            $logModule = Join-Path -Path $repoRoot -ChildPath "automation" -AdditionalChildPath "Yuruna.Log.psm1"
            if (Test-Path $logModule) {
                Import-Module $logModule -Global -Force -Verbose:$false
            }
        }
        # See https://yuruna.link/42fa6f45-0030
        # Events queued while no cycle was open join this cycle's stream ahead
        # of cycle_start, oldest first: Loki refuses a line over an hour behind
        # its stream. A runner keeps the code it started with, so the faults no
        # runner queued join the queue here, ahead of the drain below.
        try {
            $null = Add-PendingRunnerAttemptFault -CycleFolder $cycleFolder
        } catch {
            Write-Verbose "Start-LogFile: runner attempt faults stay unqueued: $($_.Exception.Message)"
        }
        try {
            $null = Send-PendingCycleEvent
        } catch {
            Write-Verbose "Start-LogFile: pending cycle events stay queued: $($_.Exception.Message)"
        }
        # Emit the cycle-boundary opening event. Pairs with the cycle_end
        # emitted by Stop-LogFile. A streaming remediator can now index
        # cycles by these two events without directory-walking the
        # status/log/ tree: every cycle has exactly one cycle_start
        # whose `cycleFolder` resolves the on-disk artifacts and exactly
        # one cycle_end whose `outcome` tells it pass/fail/aborted.
        $cycleStartEvent = @{
            timestamp    = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
            event        = 'cycle_start'
            cycleStartTimeUtc      = [string]$CycleStartTimeUtc
            cycleNumber  = [int]$CycleNumber
            cycleFolder  = $cycleBase
            hostname     = [string]$Hostname
            # The runner's PowerShell can change under it (a Store or package
            # update between cycles), and nothing else in the stream says which
            # release ran a cycle.
            runnerPowerShellVersion = [string]$PSVersionTable.PSVersion
        }
        # See https://yuruna.link/4213a0b3-009d
        $commitList = @(@($GitCommits) | Where-Object { $_ })
        if ($commitList.Count -gt 0) { $cycleStartEvent['gitCommits'] = $commitList }
        Write-CycleNdjsonEvent -EventRecord $cycleStartEvent
        # Persist the cycle folder URL on the status doc so the dashboard
        # can build per-guest tile links without re-deriving the format.
        # During the cycle the on-disk folder is <base>.incomplete/; the
        # host service's directory listing serves it under that path,
        # so the URL has to include the suffix. Stop-LogFile updates
        # the URL to the bare <base>/ after the clean-close rename.
        if (Get-Command Set-CycleFolderUrl -ErrorAction SilentlyContinue) {
            Set-CycleFolderUrl -RelativeUrl "log/$cycleBase.incomplete/"
        }
    }
    return $logFile
}

function Get-CycleGuestDataFolder {
    <#
    .SYNOPSIS
        Returns the absolute path of the per-guest data folder
        ("cycleGuestDataFolder") under the current cycleFolder, creating
        it on demand.
    .DESCRIPTION
        Layout: {cycleFolder}/{VMName}/. Every file produced for a guest
        within this cycle -- failure screenshots, OCR text, system
        diagnostics, etc. -- is written under this folder so the
        dashboard tile that links here surfaces them all in one place.
        Returns $null when called before Start-LogFile (no cycle folder
        established), so callers can no-op without crashing the cycle.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string]$VMName,
        # Cycle folder to resolve under. Defaults to the handle Start-LogFile
        # set, which is what every in-cycle caller wants; named explicitly by a
        # caller that already holds a cycle folder of its own, so the folder it
        # writes into and the folder this returns cannot disagree.
        [string]$CycleFolder
    )
    if (-not $CycleFolder) { $CycleFolder = [string]$global:__YurunaCycleFolder }
    if (-not $CycleFolder) { return $null }
    $folder = Join-Path $CycleFolder $VMName
    if ($PSCmdlet.ShouldProcess($folder, (Format-YurunaOperatorMessage -Key 'runner.operator_351815477959e7b4'))) {
        if (-not (Test-Path $folder)) {
            New-Item -ItemType Directory -Path $folder -Force | Out-Null
        }
    }
    return $folder
}

function Get-CycleScreenDir {
    <#
    .SYNOPSIS
        Returns the absolute path of the per-VM Wait-ForText ring-buffer
        directory ({cycleFolder}/screens_{VMName}/), creating it on demand.
    .DESCRIPTION
        Wait-ForText captures every pre-OCR screenshot + its OCR sidecar
        into this directory so the failure path can surface the run-up
        to the bug. Nested INSIDE the cycle folder (not at the
        YURUNA_LOG_DIR root) so a cycle that hangs / restarts with no
        failure-path firing still leaves its evidence behind under the
        cycle that produced it -- the next cycle gets its own folder
        and can't overwrite earlier captures.
        Falls back to {YURUNA_LOG_DIR}/screens_{VMName}/ when no cycle
        folder is established (Debug-TestSequence.ps1 normally calls
        Start-LogFile, but defensive in case future drivers don't).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
        Justification = 'global:__YurunaCycleFolder is the cross-module cycle folder handle set by Start-LogFile.')]
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string]$VMName
    )
    if ($global:__YurunaCycleFolder) {
        $folder = Join-Path $global:__YurunaCycleFolder "screens_${VMName}"
    } else {
        if (-not $env:YURUNA_LOG_DIR) {
            Import-Module (Join-Path $PSScriptRoot 'Test.YurunaDirectory.psm1') -Global -DisableNameChecking -ErrorAction SilentlyContinue
            if (Get-Command Initialize-YurunaLogDir -ErrorAction SilentlyContinue) {
                Initialize-YurunaLogDir | Out-Null
            }
        }
        $folder = Join-Path $env:YURUNA_LOG_DIR "screens_${VMName}"
    }
    if ($PSCmdlet.ShouldProcess($folder, (Format-YurunaOperatorMessage -Key 'runner.operator_f800e4f0336cbe99'))) {
        if (-not (Test-Path $folder)) {
            New-Item -ItemType Directory -Path $folder -Force | Out-Null
        }
    }
    return $folder
}

function Save-StepFailureEvidence {
    <#
    .SYNOPSIS
        Snapshot the screen evidence a step failure just produced into a
        durable per-attempt folder under the cycle. Returns the folder's
        cycle-relative path, or $null when there was nothing to save.
    .DESCRIPTION
        The evidence a failed OCR wait leaves behind is short-lived in two
        different ways, and both erase it well before any cycle-level
        failure path runs:

          * the screens_<VM>/ ring buffer holds only the last few frames
            and is re-seeded and trimmed by every subsequent wait, so the
            next attempt overwrites the frames that show the failure;
          * failure_screenshot_<VM>.png / failure_ocr_<VM>.txt are keyed
            only by VM name at the log root, so the next timeout for the
            same guest replaces them in place.

        A failure that a later retry recovers therefore reaches the end of
        the cycle with nothing left to look at: the cycle passes, the
        artifact-gathering path never fires, and the only trace is a step
        record saying something failed without saying what was on screen.
        Copying at the moment of failure is what keeps that class of
        problem diagnosable, and it is the only point at which the frames
        still exist.

        Best-effort by contract: a missing cycle folder, an unreadable
        source, or a copy that loses a race all degrade to $null. Evidence
        capture must never be able to fail the run it is documenting.
    .PARAMETER VMName
        The guest whose evidence to collect.
    .PARAMETER Label
        Distinguishes one capture from the next within a cycle (an attempt
        ordinal, say). Non-portable characters are replaced.
    .PARAMETER DiagnosticRecord
        Optional startup observations: hostPlatform, architecture, vmState and
        consoleSecondOpinion. Saved even when no screen could be captured.
        With captureStartupSnapshot set, an available UTM control snapshot is
        collected before this call returns, while the failed startup VM still
        exists and before a retry can power it off. On a host that names its
        live serial capture (Get-VMSerialCaptureLogPath), the capture is also
        copied as serial-console.log, with the failure path's kernel reading of
        it (serial-console.kernel.json), before the restart deletes it, and
        vm-diagnostics.json records the outcome as serialCapture: copied, empty,
        no-capture-file or the error that stopped the copy.
    .PARAMETER StepStartedUtc
        When the failed step began. failure_ocr_<VM>.txt at the log root is
        rewritten only by a wait that fails after reading text, so one last
        written before this, give or take the two seconds the failure record's
        own freshness check allows, belongs to an earlier wait: failure_ocr.txt
        then holds a one-line note saying so instead of that text. Without it
        the file is copied as found.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
        Justification = 'Reads the cycle-folder anchor set by Start-LogFile in the same module.')]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [Parameter(Mandatory)][string]$Label,
        [System.Collections.IDictionary]$DiagnosticRecord,
        [Nullable[datetime]]$StepStartedUtc
    )
    try {
        if (-not $global:__YurunaCycleFolder) { return $null }
        $safeLabel = ($Label -replace '[^A-Za-z0-9._-]', '_')
        $guestDir  = Join-Path $global:__YurunaCycleFolder $VMName
        $destDir   = Join-Path $guestDir "failed_${safeLabel}"

        $srcScreens = Join-Path $global:__YurunaCycleFolder "screens_${VMName}"
        $logRoot    = $env:YURUNA_LOG_DIR
        $srcScreen  = if ($logRoot) { Join-Path $logRoot "failure_screenshot_${VMName}.png" } else { $null }
        $srcOcr     = if ($logRoot) { Join-Path $logRoot "failure_ocr_${VMName}.txt" } else { $null }

        $frames = @()
        $earliest = @()
        if (Test-Path -LiteralPath $srcScreens) {
            $frames = @(Get-ChildItem -LiteralPath $srcScreens -Filter 'raw_*' -File -ErrorAction SilentlyContinue)
            # See Add-OcrHistoryFrame: the guest's first evicted frames.
            $srcEarliest = Join-Path $srcScreens 'earliest'
            if (Test-Path -LiteralPath $srcEarliest) {
                $earliest = @(Get-ChildItem -LiteralPath $srcEarliest -Filter 'raw_*' -File -ErrorAction SilentlyContinue)
            }
        }
        $hasScreen = $srcScreen -and (Test-Path -LiteralPath $srcScreen)
        $hasOcr    = $srcOcr    -and (Test-Path -LiteralPath $srcOcr)
        $staleOcrWrittenUtc = $null
        if ($hasOcr -and $StepStartedUtc) {
            $ocrWrittenUtc = [IO.File]::GetLastWriteTimeUtc($srcOcr)
            if ($ocrWrittenUtc -lt $StepStartedUtc.ToUniversalTime().AddSeconds(-2)) { $staleOcrWrittenUtc = $ocrWrittenUtc }
        }
        if ($frames.Count -eq 0 -and $earliest.Count -eq 0 -and -not $hasScreen -and -not $hasOcr -and -not $DiagnosticRecord) { return $null }

        if (-not $PSCmdlet.ShouldProcess($destDir, (Format-YurunaOperatorMessage -Key 'runner.operator_e93a4d7fd69e4e80'))) { return $null }
        if (-not (Test-Path -LiteralPath $destDir)) {
            New-Item -ItemType Directory -Path $destDir -Force | Out-Null
        }
        foreach ($f in ($frames | Sort-Object Name)) {
            Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $destDir $f.Name) -Force -ErrorAction SilentlyContinue
        }
        if ($earliest.Count) {
            $destEarliest = Join-Path $destDir 'earliest'
            New-Item -ItemType Directory -Path $destEarliest -Force | Out-Null
            foreach ($f in ($earliest | Sort-Object Name)) {
                Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $destEarliest $f.Name) -Force -ErrorAction SilentlyContinue
            }
        }
        if ($hasScreen) {
            Copy-Item -LiteralPath $srcScreen -Destination (Join-Path $destDir 'failure_screenshot.png') -Force -ErrorAction SilentlyContinue
        }
        if ($staleOcrWrittenUtc) {
            $utcText = { param([datetime]$Instant) $Instant.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture) }
            Set-Content -LiteralPath (Join-Path $destDir 'failure_ocr.txt') -Encoding utf8NoBOM -ErrorAction SilentlyContinue -Value (
                "No OCR text from this attempt: a wait that fails saves the last text it read, and failure_ocr_${VMName}.txt " +
                "was last written at $(& $utcText $staleOcrWrittenUtc), before the failed step began at $(& $utcText $StepStartedUtc), so it holds an earlier wait's text.")
        } elseif ($hasOcr) {
            Copy-Item -LiteralPath $srcOcr -Destination (Join-Path $destDir 'failure_ocr.txt') -Force -ErrorAction SilentlyContinue
        }
        if ($DiagnosticRecord) {
            # Only the diagnostic contract belongs in this public artifact;
            # callers may carry unrelated execution context or secret arguments.
            $diagnostic = [ordered]@{
                schema = 'yuruna.vm-startup-diagnostic/v1'; observedAtUtc = [DateTime]::UtcNow.ToString('o')
                vmName = $VMName; hostPlatform = [string]$DiagnosticRecord.hostPlatform
                architecture = [string]$DiagnosticRecord.architecture; vmState = [string]$DiagnosticRecord.vmState
                consoleSecondOpinion = $null; controlSnapshot = $null; serialCapture = $null
            }
            if ($DiagnosticRecord.consoleSecondOpinion) {
                $opinion = [ordered]@{}
                foreach ($field in @('Verdict', 'Detail', 'ObservedAtUtc', 'VMName', 'VMState', 'QemuPid', 'VncPort',
                    'IntervalSeconds', 'FirstFrameSha256', 'SecondFrameSha256', 'FramesChanged', 'FirstCpuSeconds', 'SecondCpuSeconds', 'CpuPercent')) {
                    $opinion[$field] = $DiagnosticRecord.consoleSecondOpinion.$field
                }
                $diagnostic.consoleSecondOpinion = $opinion
            }
            # A host that keeps its serial capture outside the cycle folder
            # deletes it at every VM start, so the restart that follows would take
            # what the failed boot printed with it; such a host names the live
            # file. The copy keeps the capture's last write time, which dates the
            # console's last byte. Its outcome goes into the record written below,
            # so a folder without the copy says why: the guest wrote nothing to the
            # port (the live installer writes nothing there), no reader reached the
            # pipe, or the copy failed.
            if ($DiagnosticRecord.captureStartupSnapshot -and (Get-Command Get-VMSerialCaptureLogPath -ErrorAction SilentlyContinue)) {
                # The reader creates the capture file when it first reaches the pipe.
                $serialCapture = [ordered]@{ written = $false; reason = 'no-capture-file'; bytes = 0L; lastByteUtc = $null }
                try {
                    $serialSource = Get-VMSerialCaptureLogPath -VMName $VMName
                    $serialWrittenUtc = $null
                    if ($serialSource) {
                        $serialCopy = Join-Path $destDir 'serial-console.log'
                        # The reader still appends to it, and a copy that denies
                        # writers is refused while the reader holds the file.
                        $source = [IO.FileStream]::new($serialSource, [IO.FileMode]::Open, [IO.FileAccess]::Read,
                            ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
                        try {
                            if ($source.Length -gt 0) {
                                $target = [IO.FileStream]::new($serialCopy, [IO.FileMode]::Create, [IO.FileAccess]::Write)
                                try { $source.CopyTo($target); $serialCapture.bytes = $target.Length } finally { $target.Dispose() }
                                $serialCapture.written = $true
                                $serialWrittenUtc = [IO.File]::GetLastWriteTimeUtc($serialSource)
                                $serialCapture.lastByteUtc = $serialWrittenUtc.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
                            } else { $serialCapture.reason = 'empty' }
                        } finally { $source.Dispose() }
                    }
                    if ($serialWrittenUtc) {
                        [IO.File]::SetLastWriteTimeUtc($serialCopy, $serialWrittenUtc)
                        $serialCapture.reason = 'copied'
                        if (Get-Command Save-SerialConsoleKernelFault -ErrorAction SilentlyContinue) {
                            Save-SerialConsoleKernelFault -OutputDirectory $destDir
                        }
                    }
                } catch {
                    $serialCapture.reason = $_.Exception.Message
                    Write-Verbose "Save-StepFailureEvidence: the serial capture of '$VMName' was not kept: $($_.Exception.Message)"
                }
                $diagnostic.serialCapture = $serialCapture
            }
            $diagnosticPath = Join-Path $destDir 'vm-diagnostics.json'
            $encoding = [System.Text.UTF8Encoding]::new($false)
            [IO.File]::WriteAllText($diagnosticPath, (ConvertTo-Json -InputObject $diagnostic -Depth 8), $encoding)
            if ($DiagnosticRecord.captureStartupSnapshot -and $diagnostic.hostPlatform -eq 'host.macos.utm') {
                try {
                    if ((Get-Command Save-UtmControlSnapshot -ErrorAction SilentlyContinue) -and
                        (Get-Command New-YurunaDeadline -ErrorAction SilentlyContinue)) {
                        $deadline = New-YurunaDeadline -TotalMs 30000
                        # The first login wait may already exceed forty minutes;
                        # include its boot transition without extending probe time.
                        $snapshot = Save-UtmControlSnapshot -OutputDirectory $destDir -Trigger 'startup-timeout' `
                            -VMName $VMName -LogWindowMinutes 60 -LogTimeoutSeconds 10 -Deadline $deadline -SkipScreenshot -Confirm:$false
                        $diagnostic.controlSnapshot = [ordered]@{ written = [bool]$snapshot.Written; reason = [string]$snapshot.Reason; path = [string]$snapshot.Path }
                    } else {
                        $diagnostic.controlSnapshot = [ordered]@{ written = $false; reason = 'capability-unavailable'; path = '' }
                    }
                } catch {
                    $diagnostic.controlSnapshot = [ordered]@{ written = $false; reason = $_.Exception.Message; path = '' }
                }
                [IO.File]::WriteAllText($diagnosticPath, (ConvertTo-Json -InputObject $diagnostic -Depth 8), $encoding)
            }
        }
        return "$VMName/failed_${safeLabel}"
    } catch {
        Write-Verbose "Save-StepFailureEvidence skipped: $($_.Exception.Message)"
        return $null
    }
}

function Write-CycleManifest {
    <#
    .SYNOPSIS
        Write <cycleFolder>/manifest.json enumerating every artifact in
        the cycle folder.
    .DESCRIPTION
        One well-known entry point for downstream consumers (autonomous
        remediator, dashboard, CI) so they don't have to directory-walk
        and guess file roles. Each entry carries:
            path        relative to cycleFolder, forward-slash normalized
            kind        coarse classification (transcript, ndjson, screenshot,
                        ocr, diagnostic, manifest, failure, perf, other)
            sizeBytes   file size
            sha256      hex sha256 (best-effort, $null on read failure)
            modifiedUtc ISO-8601 UTC mtime
        Best-effort: a per-file read failure logs Verbose and emits the
        entry with sha256=$null; a manifest write failure logs Verbose
        and returns -- the cycle never fails because the manifest write
        failed.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
        Justification = 'Reads the cycle-folder anchor set by Start-LogFile in the same module.')]
    param([string]$CycleFolder)
    if (-not $CycleFolder) { $CycleFolder = $global:__YurunaCycleFolder }
    if (-not $CycleFolder -or -not (Test-Path -LiteralPath $CycleFolder -PathType Container)) { return }
    if (-not $PSCmdlet.ShouldProcess($CycleFolder, (Format-YurunaOperatorMessage -Key 'runner.operator_115c537f68698f1e'))) { return }
    try {
        $entries = New-Object System.Collections.Generic.List[hashtable]
        $items = Get-ChildItem -LiteralPath $CycleFolder -Recurse -File -Force -ErrorAction SilentlyContinue
        foreach ($f in $items) {
            $rel = $f.FullName.Substring($CycleFolder.Length).TrimStart('\','/') -replace '\\','/'
            if ($rel -eq 'manifest.json') { continue }
            $kind = switch -Wildcard ($rel) {
                '*.html'                 { 'transcript'; break }
                'cycle.events.ndjson'    { 'ndjson'; break }
                'cycle.events.gaps'      { 'ndjson-gaps'; break }
                'cycle.events.delivery.json' { 'ndjson-delivery'; break }
                'last_failure.json'      { 'failure'; break }
                # The failing guest's own copy of the record, written beside its
                # other per-guest artifacts. Its own kind, not 'failure': a
                # consumer asking "what failed in this cycle" must not find
                # several entries competing for that answer.
                '*/last_failure.json'    { 'failure-guest'; break }
                'last_remediation.json'  { 'remediation'; break }
                'failures.json'          { 'failures'; break }
                'telemetry_gaps.json'    { 'telemetry-gaps'; break }
                'failure_screenshot*.png'{ 'screenshot-failure'; break }
                'failure_ocr*.txt'       { 'ocr-failure'; break }
                # See https://yuruna.link/4213a0b3-009e
                '*/failed_*/raw_*.png'   { 'screenshot-raw'; break }
                '*/failed_*/raw_*.txt'   { 'ocr-raw'; break }
                '*/failed_*/failure_screenshot.png' { 'screenshot-failure'; break }
                '*/failed_*/failure_ocr.txt'        { 'ocr-failure'; break }
                'host.diagnostic.txt'    { 'diagnostic-host'; break }
                '*.system.diagnostic.*'  { 'diagnostic-guest'; break }
                'screens_*/*.png'        { 'screenshot'; break }
                'screens_*/*.txt'        { 'ocr'; break }
                'raw_*.png'              { 'screenshot-raw'; break }
                'raw_*.txt'              { 'ocr-raw'; break }
                # Leading wildcard because both land in the per-guest subfolder,
                # never at the cycle root: an anchored pattern matches neither and
                # files the wrapper's own output as 'other'.
                '*last-fetch-and-execute.log'     { 'fetch-and-execute-log'; break }
                '*fetch-and-execute-profile.log'  { 'fetch-and-execute-profile'; break }
                'perf*.tsv'              { 'perf'; break }
                'notification.delivery*' { 'notification-delivery'; break }
                default                  { 'other' }
            }
            # Skip SHA-256 for bulky-but-ephemeral artifacts (the ring-buffer
            # poll captures + their OCR sidecars). Cycle-end SHA-256 over
            # hundreds of raw_*.png frames was 0.2-2 s with no operator
            # value: nobody hashes them later. Path + size + mtime in the
            # manifest is enough for downstream consumers to locate them;
            # an integrity check on a specific frame is a one-off operator
            # action that can compute the hash on demand.
            $sha = $null
            if ($kind -notin @('screenshot', 'screenshot-raw', 'ocr', 'ocr-raw')) {
                try {
                    $h = Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256 -ErrorAction Stop
                    if ($h) { $sha = [string]$h.Hash }
                } catch {
                    Write-Verbose "Write-CycleManifest: sha256 failed for $($f.FullName): $($_.Exception.Message)"
                }
            }
            $entries.Add(@{
                path        = $rel
                kind        = $kind
                sizeBytes   = [long]$f.Length
                sha256      = $sha
                modifiedUtc = $f.LastWriteTimeUtc.ToString('o')
            }) | Out-Null
        }
        $payload = [ordered]@{
            schemaVersion = 2
            cycleFolder   = Get-CycleFolderIdentity -Path $CycleFolder
            writtenAtUtc  = (Get-Date).ToUniversalTime().ToString('o')
            artifactCount = $entries.Count
            artifacts     = @($entries | Sort-Object -Property @{Expression = { $_.path }})
        }
        $json = $payload | ConvertTo-Json -Depth 5
        $manifestPath = Join-Path $CycleFolder 'manifest.json'
        Set-Content -LiteralPath $manifestPath -Value $json -Encoding utf8NoBOM -ErrorAction Stop
    } catch {
        Write-Verbose "Write-CycleManifest: $($_.Exception.Message)"
    }
}

function Get-CycleTelemetryGap {
    <#
    .SYNOPSIS
        The records a cycle folder is missing as it is sealed, by file name: its
        event stream, and for a failed cycle any record of the failure.
    .OUTPUTS
        [string[]] the missing names; empty when the folder is complete.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$CycleFolder, [string]$Outcome = 'unknown')
    $gaps = [System.Collections.Generic.List[string]]::new()
    $events = Get-Item -LiteralPath (Join-Path $CycleFolder 'cycle.events.ndjson') -ErrorAction SilentlyContinue
    if (-not $events -or $events.Length -eq 0) { $gaps.Add('cycle.events.ndjson') }
    if ($Outcome -eq 'fail') {
        $records = @(Get-ChildItem -LiteralPath $CycleFolder -Recurse -File -Filter 'last_failure.json' -ErrorAction SilentlyContinue) +
            @(Get-ChildItem -LiteralPath $CycleFolder -File -Filter 'failures.json' -ErrorAction SilentlyContinue)
        if ($records.Count -eq 0) { $gaps.Add('last_failure.json') }
    }
    return [string[]]$gaps
}

function Stop-LogFile {
    <#
    .SYNOPSIS
        Stops file logging by clearing the log file path.
    .DESCRIPTION
        Clears $global:__YurunaLogFile so the Yuruna.Log proxy stops
        appending to the log file. The proxy module remains loaded so
        it can be reactivated by the next Start-LogFile call.

        Emits a `cycle_end` NDJSON event (pair to `cycle_start` from
        Start-LogFile) carrying the cycle outcome. Streaming consumers
        index cycle history off the cycle_start/cycle_end pair without
        directory-walking. Outcome defaults to 'unknown' so legacy
        callers that don't pass it still emit a parseable event.

        Then writes <cycleFolder>/manifest.json so downstream consumers
        (autonomous remediator, dashboard, CI) have one well-known
        entry point listing every artifact in the cycle folder with
        kind + sha256 + size + mtime. The manifest is written AFTER
        cycle_end so its sweep of the cycle folder picks up the
        completed cycle.events.ndjson tail.
    .PARAMETER Outcome
        Cycle disposition: 'pass' / 'fail' / 'aborted' / 'unknown'.
        Caller supplies what it knows; 'unknown' is the safe default
        for early-exit paths that lack cycle context.
    .PARAMETER Reason
        Short free-text reason for the outcome. Carried verbatim in
        the cycle_end event; useful when 'fail' but the failing-step
        record is in a different artifact, or when 'aborted' to name
        the trigger (cycle-restart marker, ctrl+C, watchdog).
    .PARAMETER QuarantinedGuestCount
        Planned guests skipped by the quarantine gate during this cycle.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidateSet('pass','fail','aborted','unknown')][string]$Outcome = 'unknown',
        [string]$Reason = '',
        [ValidateRange(0, [int]::MaxValue)][int]$QuarantinedGuestCount = 0
    )
    if ($PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_c2f83ae6c19216a6'), (Format-YurunaOperatorMessage -Key 'runner.operator_c0875435d41486ec'))) {
        if ($global:__YurunaCycleFolder) {
            # --- REGION: https://yuruna.link/4220a755-004a
            # See https://yuruna.link/4213a0b3-009f
            $addressChanges = -1
            # Imported rather than probed for. A Get-Command guard on a module
            # nothing else in this session state loads is a guard that is always
            # false, which is exactly how this silently recorded 0 for every
            # cycle. The beacon module imports nothing, so there is no cycle.
            if (-not (Get-Command Get-HostAddressChangeCount -ErrorAction SilentlyContinue)) {
                try {
                    Import-Module (Join-Path $PSScriptRoot 'Test.HostAddressBeacon.psm1') -Force -DisableNameChecking -ErrorAction Stop
                } catch {
                    Write-Verbose "Stop-LogFile: host address beacon module unavailable -- $($_.Exception.Message)"
                }
            }
            $runtimeDir = if ($env:YURUNA_RUNTIME_DIR) { $env:YURUNA_RUNTIME_DIR }
                          else { Join-Path (Split-Path -Parent $PSScriptRoot) 'status' -AdditionalChildPath 'runtime' }
            if ((Get-Command Get-HostAddressChangeCount -ErrorAction SilentlyContinue) -and
                $global:__YurunaCycleStartTimeUtc) {
                try {
                    $addressChanges = Get-HostAddressChangeCount -RuntimeDir $runtimeDir `
                        -StartUtc ([datetime]::Parse($global:__YurunaCycleStartTimeUtc).ToUniversalTime()) `
                        -EndUtc ([datetime]::UtcNow)
                } catch {
                    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_25e7f69aa1bb6dd3' -Arguments @{ message = "$($_.Exception.Message)" })
                }
            }
            Write-CycleNdjsonEvent -EventRecord @{
                timestamp = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                event     = 'cycle_end'
                outcome   = [string]$Outcome
                reason    = [string]$Reason
                degraded  = ($Outcome -eq 'pass' -and $QuarantinedGuestCount -gt 0)
                quarantinedGuestCount = $QuarantinedGuestCount
                hostAddressChangesDuringCycle = [int]$addressChanges
            }
            # Said out loud on a pass, because that is the case where a low count
            # quietly weakens the claim. A failing cycle has a louder problem.
            if ($addressChanges -lt 0) {
                # Naming the reason is the difference between a line an operator
                # can act on and one they learn to scroll past. The two ways to
                # get here have nothing in common: no record to read is a beacon
                # that never ran or wrote elsewhere, while no cycle-start stamp
                # is this module's own state missing.
                $why = if (-not $global:__YurunaCycleStartTimeUtc) {
                    'no cycle-start timestamp was recorded, so there is no window to count inside'
                } elseif (-not (Get-Command Get-HostAddressChangeCount -ErrorAction SilentlyContinue)) {
                    'the host address beacon module could not be loaded'
                } else {
                    "no address record exists at '$(Join-Path $runtimeDir 'hostaddress.changes.ndjson')' -- the beacon writes it, and it runs with the test runner"
                }
                Write-Warning ((Format-YurunaOperatorMessage -Key 'runner.operator_40a63b3866ac44bd' -Arguments @{ why = "$why" }))
            } elseif ($addressChanges -gt 0) {
                # A cycle that passed THROUGH churn is the evidence this count
                # exists to keep, and it is also a lab fault worth naming: every
                # address the host left behind stays allocated until its lease
                # expires, which is minutes on a short lease and days on a long
                # one. Said at warning volume on a pass because a passing cycle
                # has nothing else loud in it, and this is otherwise discoverable
                # only by reading a beacon log nobody reads.
                Write-Warning ((Format-YurunaOperatorMessage -Key 'runner.operator_a662b8bf3cc3c5ba' -Arguments @{ outcome = "$($Outcome)"; addressChanges = "$addressChanges" }))
            } elseif ($Outcome -eq 'pass') {
                Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_b21320666af1282e' -Arguments @{ addressChanges = "$addressChanges" }) -InformationAction Continue
            }
            # --- REGION: https://yuruna.link/4220a755-004a
            # See https://yuruna.link/4213a0b3-00a0
            if (Get-Command Get-HostAddressStabilityReport -ErrorAction SilentlyContinue) {
                try {
                    $footprint = Get-HostAddressStabilityReport -RuntimeDir $runtimeDir
                    Write-CycleNdjsonEvent -EventRecord @{
                        timestamp             = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                        event                 = 'host_address_footprint'
                        verdict               = [string]$footprint.verdict
                        severity              = [string]$footprint.severity
                        changes               = [int]$footprint.churn.changes
                        distinctAddresses     = [int]$footprint.churn.distinctAddresses
                        medianIntervalMinutes = [double]$footprint.churn.medianIntervalMinutes
                        lookbackHours         = [int]$footprint.churn.lookbackHours
                        identityBackend       = [string]$footprint.identity.backend
                        # Tri-state on purpose: $null is 'could not read the
                        # bridge', which is a different fact from 'not pinned'
                        # and picks a different remedy.
                        identityPinned        = $footprint.identity.pinned
                        message               = [string]$footprint.message
                        remedy                = [string]$footprint.remedy
                    }
                } catch {
                    Write-Verbose "Stop-LogFile: host address footprint unavailable -- $($_.Exception.Message)"
                }
            }
        }
        if ($global:__YurunaLogFile) {
            "</pre></body></html>" | Microsoft.PowerShell.Utility\Out-File -FilePath $global:__YurunaLogFile -Append -Encoding utf8 -ErrorAction SilentlyContinue
        }
        if ($global:__YurunaCycleFolder) {
            # See https://yuruna.link/4213a0b3-00a1
            if ($Outcome -eq 'pass') {
                Get-ChildItem -LiteralPath $global:__YurunaCycleFolder -Filter 'last_failure.json' -Recurse -File -ErrorAction SilentlyContinue |
                    Remove-Item -Force -ErrorAction SilentlyContinue
            }
            if ($Outcome -ne 'pass' -and $env:YURUNA_LOG_DIR) {
                # Refresh the mirrors from the log root, which carries any
                # enrichment written after the record first landed. A no-op when
                # the writers already mirrored it, and skipped entirely when the
                # root copy has been cleared -- the mirrors are then the only
                # copies of the failure this cycle actually had.
                $null = Copy-CycleFailureRecord
                # See https://yuruna.link/4213a0b3-00a2
                $srcRemediation = Join-Path $env:YURUNA_LOG_DIR 'last_remediation.json'
                $remediationIsThisRun = $false
                if (Test-Path -LiteralPath $srcRemediation) {
                    try {
                        $remRecord = Get-Content -LiteralPath $srcRemediation -Raw -ErrorAction Stop |
                            ConvertFrom-Json -ErrorAction Stop
                        $remediationIsThisRun = ($remRecord.runID -and $global:__YurunaRunID -and
                            ([string]$remRecord.runID -eq [string]$global:__YurunaRunID))
                    } catch {
                        Write-Verbose "Stop-LogFile: could not read last_remediation.json to check its run stamp: $($_.Exception.Message)"
                    }
                }
                if ($remediationIsThisRun) {
                    $dstRemediation = Join-Path $global:__YurunaCycleFolder 'last_remediation.json'
                    try { Copy-Item -LiteralPath $srcRemediation -Destination $dstRemediation -Force -ErrorAction Stop }
                    catch { Write-Verbose "Stop-LogFile: could not archive last_remediation.json: $($_.Exception.Message)" }
                }
                # This cycle's failure index goes with the cycle as failures.json;
                # an index another cycle left in the log root does not.
                $srcFailureIndex = Join-Path $env:YURUNA_LOG_DIR 'cycle_failures.json'
                if (Test-Path -LiteralPath $srcFailureIndex -PathType Leaf) {
                    try {
                        $failureIndex = Get-Content -LiteralPath $srcFailureIndex -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
                        $indexIdentity = Get-CycleFailureIndexIdentity
                        if ($indexIdentity -and $failureIndex -is [System.Collections.IDictionary] -and [string]$failureIndex['identity'] -ceq $indexIdentity) {
                            Copy-Item -LiteralPath $srcFailureIndex -Destination (Join-Path $global:__YurunaCycleFolder 'failures.json') -Force -ErrorAction Stop
                        }
                    } catch { Write-Verbose "Stop-LogFile: could not archive the cycle failure index: $($_.Exception.Message)" }
                }
            }
            # A cycle whose record is incomplete says so as it ends, not when a
            # reader goes looking: the event stream every consumer joins on and,
            # for a failed cycle, the record of what failed. The gap is kept in
            # the folder, so it travels with the cycle to the pool.
            $telemetryGaps = @(Get-CycleTelemetryGap -CycleFolder $global:__YurunaCycleFolder -Outcome $Outcome)
            if ($telemetryGaps.Count -gt 0) {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.cycle_telemetry_gap' -Arguments @{ missing = ($telemetryGaps -join ', ') })
                try {
                    [System.IO.File]::WriteAllText((Join-Path $global:__YurunaCycleFolder 'telemetry_gaps.json'),
                        ([ordered]@{ outcome = $Outcome; missing = $telemetryGaps } | ConvertTo-Json -Compress))
                } catch { Write-Verbose "Stop-LogFile: could not record the telemetry gaps: $($_.Exception.Message)" }
            }
            Write-CycleManifest -CycleFolder $global:__YurunaCycleFolder -Confirm:$false
            # Drop the `.incomplete` marker last, after cycle_end + manifest
            # have landed. Order matters: a crash AFTER manifest but BEFORE
            # this Remove-Item leaves the marker, which downstream consumers
            # correctly interpret as "ended in an ambiguous state" -- safer
            # than racing the marker delete with the manifest write.
            $incompleteMarker = Join-Path $global:__YurunaCycleFolder '.incomplete'
            if (Test-Path -LiteralPath $incompleteMarker) {
                Remove-Item -LiteralPath $incompleteMarker -Force -ErrorAction SilentlyContinue
            }
            # Rename <base>.incomplete/ -> <base>/ so the folder name
            # itself reflects the clean-close state. Best-effort:
            # rename failure leaves the folder as .incomplete/, and
            # the startup recovery on the next outer startup detects the
            # crash signature (.incomplete suffix with no marker
            # inside means "Stop-LogFile got past the marker delete
            # but failed the rename" -- still treated as recoverable).
            $inProgress = [string]$global:__YurunaCycleFolder
            if ($inProgress -match '\.incomplete$') {
                $final = $inProgress -replace '\.incomplete$', ''
                if (Test-Path -LiteralPath $final) {
                    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_145f1b8d7dd8a558' -Arguments @{ inProgress = "$inProgress"; final = "$final" })
                } else {
                    try {
                        Move-Item -LiteralPath $inProgress -Destination $final -Force -ErrorAction Stop
                        # Update cycleFolderUrl now that the on-disk
                        # name has changed. Soft import + soft call:
                        # Test.Status is not loaded in every caller
                        # (Debug-TestSequence.ps1 drives Stop-LogFile too).
                        if (Get-Command Set-CycleFolderUrl -ErrorAction SilentlyContinue) {
                            $finalLeaf = Split-Path -Leaf $final
                            Set-CycleFolderUrl -RelativeUrl "log/$finalLeaf/" -ErrorAction SilentlyContinue
                        }
                    } catch {
                        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_55ed12613bc9aad5' -Arguments @{ inProgress = "$inProgress"; final = "$final"; message = "$($_.Exception.Message)" })
                    }
                }
            }
        }
        $global:__YurunaLogFile = $null
        $global:__YurunaCycleFolder = $null
        $global:__YurunaCycleStartTimeUtc = $null
        $global:__YurunaCycleIdentity = $null
    }
}

function Start-NestedLogFile {
    <#
    .SYNOPSIS
        Start a NESTED run's HTML transcript under the cycle OWNER's folder,
        without consuming a top-level cycle number or touching the owner's cycle
        document.
    .DESCRIPTION
        A nested Debug-TestSequence (a host-action stage re-entering Debug-TestSequence.ps1
        in a child pwsh) writes its detailed transcript to
        <rootCycleFolder>/nested/<safeNodeId>/<safeNodeId>.html and sets the same
        $global:__YurunaLogFile / __YurunaCycleFolder / __YurunaCycleStartTimeUtc handles
        the Yuruna.Log tee + per-guest helpers read -- so the child's Write-*
        output and per-guest artifacts land under its own sub-folder. It does
        NOT rotate, allocate a cycle number, emit cycle_start, or set the
        owner's cycleFolderUrl: those are the owner's job. Pairs with
        Stop-NestedLogFile.
    .PARAMETER RootCycleFolder
        Absolute path of the owner's cycle folder (from the inherited
        cycle-context handle). Its mid-cycle `.incomplete` suffix is tolerated;
        the flipped (bare/renamed) variant is tried as a fallback.
    .PARAMETER NodeID
        The nested node id (path-derived). Sanitized into a folder-safe leaf.
    .PARAMETER CycleStartTimeUtc
        The owner's cycleStartTimeUtc, stamped on this process's NDJSON events.
    .OUTPUTS
        [pscustomobject] @{ LogFile; CycleFolder; LogRel } where LogRel is the
        transcript path RELATIVE to the cycle folder (forward-slash), for the
        nested node's dashboard deep-link.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$RootCycleFolder,
        [Parameter(Mandatory)][string]$NodeID,
        [string]$CycleStartTimeUtc = ''
    )
    # Resolve the on-disk cycle folder: the owner may already have renamed
    # <base>.incomplete -> <base>, so try the given path then the flipped suffix.
    $root = $RootCycleFolder
    if (-not (Test-Path -LiteralPath $root)) {
        $alt = if ($root -match '\.incomplete$') { $root -replace '\.incomplete$', '' } else { "$root.incomplete" }
        if (Test-Path -LiteralPath $alt) { $root = $alt }
    }
    $safe    = ($NodeID -replace '[^A-Za-z0-9._-]', '_')
    $logRel  = "nested/$safe/$safe.html"
    $nestedFolder = Join-Path $root (Join-Path 'nested' $safe)
    $logFile = Join-Path $nestedFolder "$safe.html"
    if ($PSCmdlet.ShouldProcess($logFile, (Format-YurunaOperatorMessage -Key 'runner.operator_b503328ba3bb90e8'))) {
        if (-not (Test-Path -LiteralPath $nestedFolder)) {
            New-Item -ItemType Directory -Path $nestedFolder -Force | Out-Null
        }
        Get-YurunaLogPreamble | Microsoft.PowerShell.Utility\Out-File -FilePath $logFile -Encoding utf8 -ErrorAction SilentlyContinue
        # The Yuruna.Log proxy tees Write-* to whatever these handles point at;
        # aiming them at the nested transcript is what routes this child's output
        # into its own sub-log instead of a fresh top-level cycle. The proxy is
        # already imported by the child's Debug-TestSequence entry point.
        $global:__YurunaLogFile     = $logFile
        $global:__YurunaCycleFolder = $nestedFolder
        $global:__YurunaCycleStartTimeUtc     = [string]$CycleStartTimeUtc
        # Identity stays the OWNER's. Events written from here land in the
        # nested folder, but they describe work done inside the owner's
        # cycle and must join to it -- stamping them with this sub-run's
        # leaf would strand them as a cycle no consumer ever sees start
        # or end.
        $global:__YurunaCycleIdentity = Get-CycleFolderIdentity -Path $root
    }
    return [pscustomobject]@{ LogFile = $logFile; CycleFolder = $nestedFolder; LogRel = $logRel }
}

function Stop-NestedLogFile {
    <#
    .SYNOPSIS
        Seal a nested run's HTML transcript and clear the logging handles.
    .DESCRIPTION
        Unlike Stop-LogFile it does NOT emit cycle_end, write the manifest,
        archive last_failure.json, or rename the folder -- those finalize the
        OWNER's cycle, which the nested run does not own. It only appends the
        closing </pre></body></html> to this sub-transcript and nulls the
        $global handles so no later write appends to a finished file.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
        Justification = 'Clears the cross-module log handles set by Start-NestedLogFile.')]
    param()
    if (-not $PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_46c19be7e346a6c3'), (Format-YurunaOperatorMessage -Key 'runner.operator_b7bdf71746a83de7'))) { return }
    if ($global:__YurunaLogFile) {
        "</pre></body></html>" | Microsoft.PowerShell.Utility\Out-File -FilePath $global:__YurunaLogFile -Append -Encoding utf8 -ErrorAction SilentlyContinue
    }
    $global:__YurunaLogFile     = $null
    $global:__YurunaCycleFolder = $null
    $global:__YurunaCycleStartTimeUtc     = $null
    $global:__YurunaCycleIdentity = $null
}

# --- REGION: Event delivery ledger
# See https://yuruna.link/4213a0b3-00a3
$script:CycleEventDelivery = [ordered]@{ attempted = 0; delivered = 0; dropped = 0; lastDroppedEvent = ''; lastDropReason = ''; lastDropAtUtc = '' }
$script:CycleEventDropWarned = $false

function Add-CycleEventDeliveryRecord {
    <#
    .SYNOPSIS
        Counts one emission as delivered or dropped, and persists a drop.
    .DESCRIPTION
        'no-cycle-folder' is counted but never warned about or persisted: with no
        cycle open there is no stream to be incomplete, and tools and tests emit
        in that state routinely. Every other reason names a real loss.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions',
        '', Justification = 'Append-only telemetry bookkeeping; the only file it writes is the ledger beside the cycle stream.')]
    param(
        [Parameter(Mandatory)][ValidateSet('delivered', 'dropped')][string]$Outcome,
        [string]$EventName = '',
        [string]$Reason = '',
        [string]$CycleFolder = ''
    )
    $script:CycleEventDelivery.attempted++
    if ($Outcome -eq 'delivered') { $script:CycleEventDelivery.delivered++; return }
    $script:CycleEventDelivery.dropped++
    $script:CycleEventDelivery.lastDroppedEvent = if ($EventName) { $EventName } else { '(unknown)' }
    $script:CycleEventDelivery.lastDropReason   = $Reason
    $script:CycleEventDelivery.lastDropAtUtc    = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    if ($Reason -eq 'no-cycle-folder') { return }
    if ($CycleFolder -and (Test-Path -LiteralPath $CycleFolder -PathType Container)) {
        try {
            [System.IO.File]::WriteAllText((Join-Path $CycleFolder 'cycle.events.delivery.json'),
                ($script:CycleEventDelivery | ConvertTo-Json -Compress), [System.Text.UTF8Encoding]::new($false))
        } catch {
            Write-Verbose "Add-CycleEventDeliveryRecord: ledger write failed: $($_.Exception.Message)"
        }
    }
    if (-not $script:CycleEventDropWarned) {
        $script:CycleEventDropWarned = $true
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.telemetry_event_dropped' -Arguments @{ eventName = "$($script:CycleEventDelivery.lastDroppedEvent)"; reason = "$Reason" })
    }
}

function Get-CycleEventDelivery {
    <#
    .SYNOPSIS
        How many cycle events this process has tried to emit, delivered and
        lost since the current cycle opened, and what the last loss was.
    .OUTPUTS
        [pscustomobject] attempted, delivered, dropped, lastDroppedEvent,
        lastDropReason, lastDropAtUtc.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()
    return [pscustomobject]$script:CycleEventDelivery
}

function Write-CycleNdjsonEvent {
    <#
    .SYNOPSIS
        Append one JSON-Lines record to the per-cycle event log.
    .DESCRIPTION
        File path: <cycleFolder>/cycle.events.ndjson where cycleFolder
        is $global:__YurunaCycleFolder (set by Start-LogFile) or
        $env:YURUNA_LOG_DIR as the fallback. One JSON line per event,
        UTF-8 no-BOM.

        Best-effort: an open-file race or disk-full condition is
        swallowed at Verbose level -- the cycle never fails because
        the NDJSON write failed. The dropped event count is surfaced
        via a sibling `cycle.events.gaps` file (one line per failed
        write, JSON Lines) so an autonomous remediator sees that the
        stream is incomplete instead of silently consuming truncated
        truth.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions',
        '', Justification = 'Append-only telemetry; failure is silent (Write-Verbose only); no destructive operation.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
        Justification = 'Reads the cycle-folder anchor set by Start-LogFile in the same module.')]
    param([Parameter(Mandatory)][hashtable]$EventRecord)
    $cycleFolder = $global:__YurunaCycleFolder
    if (-not $cycleFolder -and $env:YURUNA_LOG_DIR) { $cycleFolder = $env:YURUNA_LOG_DIR }
    $eventName = if ($EventRecord.Contains('event')) { [string]$EventRecord['event'] } else { '' }
    if (-not $cycleFolder) {
        Add-CycleEventDeliveryRecord -Outcome dropped -EventName $eventName -Reason 'no-cycle-folder'
        return
    }
    $path = Join-Path $cycleFolder 'cycle.events.ndjson'
    # See https://yuruna.link/4213a0b3-00a4
    if (-not $EventRecord.Contains('cycleFolder')) {
        $EventRecord['cycleFolder'] = if ($global:__YurunaCycleIdentity) {
            [string]$global:__YurunaCycleIdentity
        } else {
            Get-CycleFolderIdentity -Path $cycleFolder
        }
    }
    if (-not $EventRecord.Contains('cycleStartTimeUtc') -and $global:__YurunaCycleStartTimeUtc) {
        $EventRecord['cycleStartTimeUtc'] = [string]$global:__YurunaCycleStartTimeUtc
    }
    # runID stamps the per-runner-process GUID. With (runID, cycleStartTimeUtc)
    # a multi-host pool consumer joins events back to a specific cycle
    # on a specific host without parsing folder leaf names or relying
    # on hostname collisions across the pool.
    if (-not $EventRecord.Contains('runID') -and $global:__YurunaRunID) {
        $EventRecord['runID'] = [string]$global:__YurunaRunID
    }
    # hostID stamps the STABLE per-host identity (persisted in runtime/host.uuid;
    # distinct from hostname, which can collide/rename across a pool). With
    # (hostID, runID, cycleStartTimeUtc) a pool consumer joins events to a cycle on a
    # specific host without trusting hostname uniqueness. Set on $global at the
    # process entry point (Get-YurunaHostID), so this mirrors the runID stamp:
    # conditional, and a no-op when unset (standalone Debug-TestSequence, tests).
    if (-not $EventRecord.Contains('hostID') -and $global:__YurunaHostID) {
        $EventRecord['hostID'] = [string]$global:__YurunaHostID
    }
    try {
        $json = $EventRecord | ConvertTo-Json -Compress -Depth 12
        Add-Content -LiteralPath $path -Value $json -Encoding utf8NoBOM -ErrorAction Stop
        Add-CycleEventDeliveryRecord -Outcome delivered
    } catch {
        $errMsg = $_.Exception.Message
        Write-Verbose "Write-CycleNdjsonEvent: $errMsg"
        Add-CycleEventDeliveryRecord -Outcome dropped -EventName $eventName -Reason "write-failed: $errMsg" -CycleFolder $cycleFolder
        # Sentinel: surface the dropped event so a remediator polling
        # cycle.events.ndjson knows the stream has gaps. Best-effort
        # (a disk-full state will also defeat this) -- but on the
        # common open-handle / encoding-race case the sentinel lands.
        try {
            $gapsPath = Join-Path $cycleFolder 'cycle.events.gaps'
            $gapEvent = [ordered]@{
                timestamp      = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                event          = 'ndjson_write_gap'
                cycleFolder    = Get-CycleFolderIdentity -Path $cycleFolder
                droppedEvent   = if ($EventRecord.Contains('event')) { [string]$EventRecord['event'] } else { '(unknown)' }
                droppedAction  = if ($EventRecord.Contains('actionVerb')) { [string]$EventRecord['actionVerb'] } else { $null }
                ndjsonPath     = $path
                writeError     = $errMsg
            } | ConvertTo-Json -Compress -Depth 3
            Add-Content -LiteralPath $gapsPath -Value $gapEvent -Encoding utf8NoBOM -ErrorAction Stop
        } catch {
            Write-Verbose "Write-CycleNdjsonEvent gap sentinel write also failed: $($_.Exception.Message)"
        }
    }
}

function Send-CycleEventSafely {
    <#
    .SYNOPSIS
        Centralized guard for cycle.events.ndjson emission. Validates
        the record against the cycle-event schema, surfaces violations
        as a sibling `schema_violation` event, and writes both.
    .DESCRIPTION
        Consolidates the 4-line emit pattern
            if (Get-Command Write-CycleNdjsonEvent -ErrorAction SilentlyContinue) {
                try { Write-CycleNdjsonEvent -EventRecord @{...} } catch { $null = $_ }
            }
        used by Invoke-Sequence, Test.SequenceHandler, and Test.Status
        into one helper. A single helper has three payoffs: (a) every
        emit site is one line instead of four, easier to audit for
        missing events; (b) the inner try/catch is in one place, so a
        future change to the failure mode updates every site at once;
        (c) schema validation runs at the emit site so a typo in a
        field name surfaces immediately as a Write-Warning + an
        auxiliary `schema_violation` record on the wire.

        Schema validation is best-effort and NEVER rejects the original
        record -- a malformed event is still written so a consumer
        sees what was actually emitted next to the violation report.

        Never throws, and the cycle never fails because telemetry failed.
        A loss is not silent, though: when Write-CycleNdjsonEvent isn't
        available, throws, or finds no cycle to write into, the event is
        counted as dropped (Get-CycleEventDelivery) and, apart from the
        no-cycle case, recorded with its reason in cycle.events.delivery.json
        and warned about once per cycle.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions',
        '', Justification = 'Append-only telemetry pass-through; no destructive operation.')]
    param([Parameter(Mandatory)][hashtable]$EventRecord)
    $sendName = if ($EventRecord.Contains('event')) { [string]$EventRecord['event'] } else { '' }
    if (-not (Get-Command Write-CycleNdjsonEvent -ErrorAction SilentlyContinue)) {
        Add-CycleEventDeliveryRecord -Outcome dropped -EventName $sendName -Reason 'writer-unavailable' -CycleFolder $global:__YurunaCycleFolder
        return
    }
    # Schema validation. Soft import -- a consumer that loaded Test.Log
    # without Test.EventSchema (test fixture, unusual entry-point) still
    # gets the emit; validation just no-ops in that case.
    if (Get-Command Get-CycleEventSchemaViolation -ErrorAction SilentlyContinue) {
        $violations = @()
        try { $violations = @(Get-CycleEventSchemaViolation -Record $EventRecord) }
        catch { Write-Verbose "Send-CycleEventSafely: schema validator threw ($($_.Exception.Message)); skipping check." }
        if ($violations.Count -gt 0) {
            $badEvent = if ($EventRecord.Contains('event')) { [string]$EventRecord['event'] } else { '(missing)' }
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_d3e3305147c74610' -Arguments @{ badEvent = "$badEvent"; join = "$($violations -join '; ')" })
            # Synthetic schema_violation event, emitted FIRST so the
            # consumer reads the diagnosis on the line above the bad
            # record. Direct call to Write-CycleNdjsonEvent (not back
            # through Send-CycleEventSafely) to avoid validation
            # recursion on the marker event itself.
            try {
                Write-CycleNdjsonEvent -EventRecord @{
                    timestamp  = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                    event      = 'schema_violation'
                    badEvent   = $badEvent
                    violations = @($violations)
                }
            } catch { $null = $_ }
        }
    }
    try {
        Write-CycleNdjsonEvent -EventRecord $EventRecord
    } catch {
        Add-CycleEventDeliveryRecord -Outcome dropped -EventName $sendName -Reason "writer-threw: $($_.Exception.Message)" -CycleFolder $global:__YurunaCycleFolder
    }
}

# --- REGION: Pending cycle events
# An event raised while no cycle is open -- by the outer runner's startup recovery
# or a runner fault between cycles -- has no stream to join, and the log-root
# fallback is a file nothing collects. It waits in the runtime directory and is
# written into the next cycle's stream, which the pull and push paths deliver.
$script:PendingCycleEventFileName = 'cycle-events.pending.json'
# A host that keeps failing before any cycle opens queues one runner fault per
# attempt; these bounds hold several days of that at the failure-pause cadence.
$script:PendingCycleEventMaxCount = 200
$script:PendingCycleEventMaxBytes = 524288
# ConvertFrom-Json turns ISO-8601-looking strings into [DateTime] unless told
# not to (-DateKind String, PowerShell 7.5 and later); a queued event must come
# back with the timestamp strings it was queued with.
$script:PendingCycleEventJsonOption = @{}
if ((Get-Command -Name ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $script:PendingCycleEventJsonOption.DateKind = 'String' }

function Enter-PendingCycleEventLock {
    <#
    .SYNOPSIS
        Take the cross-process lock that serializes every change to the pending queue.
    .DESCRIPTION
        The outer runner adds events while a cycle worker may be draining them,
        and each change is a whole-document read and replace. The lock is a
        held-open file beside the queue, so the system releases it with a
        process that dies holding it. The lock and atomic-write helpers are
        loaded here when the caller's module set did not bring them.
    .OUTPUTS
        The lock record of Enter-YurunaSingleFlightLock; Held is $false with
        Reason 'lock-unavailable' when the lock module cannot be loaded.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][int]$WaitMilliseconds
    )
    foreach ($helper in @(@('Enter-YurunaSingleFlightLock', 'Test.SingleFlightLock.psm1'), @('Write-YurunaStateFileJson', 'Test.StateFile.psm1'))) {
        if (Get-Command $helper[0] -ErrorAction SilentlyContinue) { continue }
        try { Import-Module (Join-Path $PSScriptRoot $helper[1]) -DisableNameChecking -ErrorAction Stop }
        catch { Write-Verbose "Enter-PendingCycleEventLock: $($helper[1]) unavailable: $($_.Exception.Message)" }
    }
    if (-not (Get-Command Enter-YurunaSingleFlightLock -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Held = $false; Reason = 'lock-unavailable'; Handle = $null }
    }
    return (Enter-YurunaSingleFlightLock -Path "$Path.lock" -WaitMilliseconds $WaitMilliseconds -Metadata @{ purpose = 'pending-cycle-events' })
}

function Test-PendingCycleEventLockUsable {
    <#
    .SYNOPSIS
        Whether a queue change may go ahead under the lock record it got.
    .DESCRIPTION
        A holder that outlasted the wait refuses the change rather than racing it.
        A file system that cannot lock, or a lock that cannot be created, leaves
        the change unserialized, as every queue write is still an atomic replace.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][AllowNull()]$Lock)
    if ($null -eq $Lock) { return $false }
    if ($Lock.Held) { return $true }
    return ([string]$Lock.Reason -notin @('held-elsewhere', 'held-by-this-process', 'lock-order-violation'))
}

function Read-PendingCycleEventQueue {
    <#
    .SYNOPSIS
        The pending-event queue document, a new empty one when the file is
        absent (or unreadable, with -ReplaceUnreadable), or $null when it exists
        and cannot be read.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][string]$Path, [switch]$ReplaceUnreadable)
    $queue = [ordered]@{ schemaVersion = 1; droppedCount = 0; lastDroppedEvent = ''; lastDroppedTimestamp = ''; events = @() }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $queue }
    try {
        $jsonOption = $script:PendingCycleEventJsonOption
        $parsed = [IO.File]::ReadAllText($Path) | ConvertFrom-Json -AsHashtable @jsonOption -ErrorAction Stop
        # An empty file, null or an array parses without error but holds no
        # queue, so it is as unreadable as text that does not parse.
        if ($parsed -is [System.Collections.IDictionary]) {
            $queue.droppedCount = [int]$parsed['droppedCount']
            $queue.lastDroppedEvent = [string]$parsed['lastDroppedEvent']
            $queue.lastDroppedTimestamp = [string]$parsed['lastDroppedTimestamp']
            $queue.events = @(@($parsed['events']) | Where-Object { $_ -is [System.Collections.IDictionary] })
            return $queue
        }
    } catch {
        Write-Verbose "Read-PendingCycleEventQueue: $Path is unreadable: $($_.Exception.Message)"
    }
    if ($ReplaceUnreadable) { return $queue }
    return $null
}

function Add-PendingCycleEvent {
    <#
    .SYNOPSIS
        Hold an event raised while no cycle is open until the next cycle's
        stream can carry it.
    .DESCRIPTION
        The event keeps its own timestamp (one is added when it has none) and
        gains an eventId, so a consumer can discard the copy a flush interrupted
        between writing the stream and rewriting the queue delivers twice.

        The queue is bounded by event count and by serialized size. Past either
        bound the oldest events are dropped, and the number dropped is kept so
        the next cycle reports the loss (pending_cycle_events_dropped). An event
        larger than the whole size bound is the only one dropped. An unreadable
        queue file is replaced.
    .PARAMETER EventRecord
        The event, as Send-CycleEventSafely takes it. The caller's hashtable is
        not changed.
    .PARAMETER RuntimeDir
        The runtime directory holding the queue. Defaults to $env:YURUNA_RUNTIME_DIR.
    .PARAMETER InTimeOrder
        Place the event ahead of the first queued event dated after it rather
        than last, for an event dated in the past: the queue drains in order,
        and Loki refuses a line more than an hour behind the newest line of
        the host's event stream.
    .OUTPUTS
        [bool] $true when the event is queued; $false when it is not, including
        when it alone exceeds the size bound.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Telemetry bookkeeping: one bounded queue file in the runtime directory, like the delivery ledger beside a cycle stream.')]
    param(
        [Parameter(Mandatory)][hashtable]$EventRecord,
        [string]$RuntimeDir = $env:YURUNA_RUNTIME_DIR,
        [switch]$InTimeOrder
    )
    if (-not $RuntimeDir -or -not (Test-Path -LiteralPath $RuntimeDir -PathType Container)) { return $false }
    $record = [hashtable]$EventRecord.Clone()
    if (-not $record.Contains('timestamp')) {
        $record['timestamp'] = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    }
    if (-not $record.Contains('eventId')) { $record['eventId'] = [guid]::NewGuid().ToString() }
    $path = Join-Path $RuntimeDir $script:PendingCycleEventFileName
    $lock = Enter-PendingCycleEventLock -Path $path -WaitMilliseconds 5000
    if (-not (Test-PendingCycleEventLockUsable -Lock $lock)) {
        Write-Verbose "Add-PendingCycleEvent: '$($record['event'])' not queued; the queue lock is $($lock.Reason)."
        return $false
    }
    try {
        $queue = Read-PendingCycleEventQueue -Path $path -ReplaceUnreadable
        $events = [System.Collections.Generic.List[object]]::new()
        $sizes = [System.Collections.Generic.List[long]]::new()
        $bytes = [long]0
        foreach ($queued in @(@($queue.events) + @($record))) {
            $size = [long][Text.Encoding]::UTF8.GetByteCount(($queued | ConvertTo-Json -Compress -Depth 12))
            $events.Add($queued); $sizes.Add($size); $bytes += $size
        }
        $added = $events.Count - 1
        if ($InTimeOrder) {
            # Every producer stamps yyyy-MM-ddTHH:mm:ssZ, which sorts as text.
            $at = 0
            while ($at -lt $added -and [string]::CompareOrdinal([string]$events[$at]['timestamp'], [string]$record['timestamp']) -le 0) { $at++ }
            $size = $sizes[$added]
            $events.RemoveAt($added); $sizes.RemoveAt($added)
            $events.Insert($at, $record); $sizes.Insert($at, $size)
            $added = $at
        }
        # An event larger than the whole size bound can never be kept: it alone
        # is dropped, and the events already queued stay. The loss report goes
        # into the stream ahead of them, so it is dated by the first event of
        # the queue (this event when it goes first or none is queued); a later
        # date would put the stream out of time order.
        if ($sizes[$added] -gt $script:PendingCycleEventMaxBytes) {
            $queue.droppedCount = 1 + [int]$queue.droppedCount
            $queue.lastDroppedEvent = [string]$record['event']
            $queue.lastDroppedTimestamp = [string]$events[0]['timestamp']
            $bytes -= $sizes[$added]
            $events.RemoveAt($added); $sizes.RemoveAt($added)
        }
        while ($events.Count -gt 0 -and ($events.Count -gt $script:PendingCycleEventMaxCount -or $bytes -gt $script:PendingCycleEventMaxBytes)) {
            $queue.droppedCount = 1 + [int]$queue.droppedCount
            $queue.lastDroppedEvent = [string]$events[0]['event']
            $queue.lastDroppedTimestamp = [string]$events[0]['timestamp']
            $bytes -= $sizes[0]
            $events.RemoveAt(0); $sizes.RemoveAt(0)
        }
        $queue.events = @($events)
        $written = [bool](Write-YurunaStateFileJson -Path $path -InputObject $queue -Depth 16 -Confirm:$false)
        return ($written -and $events.Contains($record))
    } catch {
        Write-Verbose "Add-PendingCycleEvent: '$($record['event'])' not queued: $($_.Exception.Message)"
        return $false
    } finally {
        if ($lock.Held) { Exit-YurunaSingleFlightLock -Lock $lock }
    }
}

function Send-PendingCycleEventRecord {
    <#
    .SYNOPSIS
        Write one queued event into the open cycle's stream; $true only when the
        stream holds it.
    .DESCRIPTION
        Goes through Send-CycleEventSafely, so a queued event is validated and
        stamped with the cycle's identity like every other event. The delivery
        ledger is what says whether the line landed. A copy is written, so an
        event left queued is stamped afresh by the cycle that delivers it.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$EventRecord)
    $delivered = $script:CycleEventDelivery.delivered
    $dropped = $script:CycleEventDelivery.dropped
    $copy = @{}
    foreach ($key in $EventRecord.Keys) { $copy[$key] = $EventRecord[$key] }
    Send-CycleEventSafely -EventRecord $copy
    return ($script:CycleEventDelivery.dropped -eq $dropped -and $script:CycleEventDelivery.delivered -gt $delivered)
}

function Send-PendingCycleEvent {
    <#
    .SYNOPSIS
        Write the events queued while no cycle was open into the open cycle's
        stream, oldest first.
    .DESCRIPTION
        Start-LogFile calls this as a cycle opens. A loss the queue recorded is
        reported first, as pending_cycle_events_dropped dated by the newest
        event it dropped. Each event keeps its own timestamp.

        The queue is rewritten only after the stream holds the events it
        delivered, so a write that fails leaves that event and every later one
        queued for the next cycle, in order. A process that stops between the
        two writes delivers those events again, with the same eventId. A queue
        whose lock another process holds is left for the next cycle.
    .PARAMETER RuntimeDir
        The runtime directory holding the queue. Defaults to $env:YURUNA_RUNTIME_DIR.
    .OUTPUTS
        [hashtable] Delivered (events written), Remaining (events left queued),
        Dropped (the loss count reported).
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Moves already-recorded telemetry from the runtime queue into the open cycle stream; nothing is destroyed that the stream does not hold.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
        Justification = 'Reads the cycle-folder anchor set by Start-LogFile in the same module.')]
    param([string]$RuntimeDir = $env:YURUNA_RUNTIME_DIR)
    $summary = @{ Delivered = 0; Remaining = 0; Dropped = 0 }
    if (-not $RuntimeDir -or -not $global:__YurunaCycleFolder) { return $summary }
    $path = Join-Path $RuntimeDir $script:PendingCycleEventFileName
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $summary }
    $lock = Enter-PendingCycleEventLock -Path $path -WaitMilliseconds 2000
    if (-not (Test-PendingCycleEventLockUsable -Lock $lock)) {
        Write-Verbose "Send-PendingCycleEvent: the queue is left for the next cycle; its lock is $($lock.Reason)."
        return $summary
    }
    try {
        $queue = Read-PendingCycleEventQueue -Path $path
        if ($null -eq $queue) { return $summary }
        $events = [System.Collections.Generic.List[object]]::new()
        foreach ($queued in @($queue.events)) { $events.Add($queued) }
        $writable = $true
        if ([int]$queue.droppedCount -gt 0) {
            $stamp = if ($queue.lastDroppedTimestamp) { [string]$queue.lastDroppedTimestamp }
                     else { (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture) }
            $writable = Send-PendingCycleEventRecord -EventRecord @{
                timestamp        = $stamp
                event            = 'pending_cycle_events_dropped'
                droppedCount     = [int]$queue.droppedCount
                lastDroppedEvent = [string]$queue.lastDroppedEvent
            }
            if ($writable) {
                $summary.Dropped = [int]$queue.droppedCount
                $queue.droppedCount = 0; $queue.lastDroppedEvent = ''; $queue.lastDroppedTimestamp = ''
            }
        }
        while ($writable -and $events.Count -gt 0) {
            if (-not (Send-PendingCycleEventRecord -EventRecord $events[0])) { break }
            $events.RemoveAt(0)
            $summary.Delivered++
        }
        $summary.Remaining = $events.Count
        if ($summary.Delivered -eq 0 -and $summary.Dropped -eq 0) { return $summary }
        if ($events.Count -eq 0 -and [int]$queue.droppedCount -eq 0) {
            Remove-Item -LiteralPath $path -Force -ErrorAction Stop
        } else {
            $queue.events = @($events)
            if (-not (Write-YurunaStateFileJson -Path $path -InputObject $queue -Depth 16 -Confirm:$false)) {
                Write-Verbose "Send-PendingCycleEvent: the queue was not rewritten; its delivered events will be delivered again."
            }
        }
    } catch {
        Write-Verbose "Send-PendingCycleEvent: $($_.Exception.Message)"
    } finally {
        if ($lock.Held) { Exit-YurunaSingleFlightLock -Lock $lock }
    }
    return $summary
}

# Written beside an attempt's record once a runner_fault for it is queued, or
# found queued by the runner itself or carried by an earlier cycle. A flat
# file, so it leaves with its attempt folder when the history retires that
# attempt; nothing serves it.
$script:RunnerAttemptQueuedMarker = 'runner-fault.queued'
# A cycle carries what was queued when it opened, so a fault a cycle carried is
# in the stream of the first cycle opened after the attempt failed. Every cycle
# opened since then failed in turn, as a pass would bound the fault out, so
# that stream is among the newest few unless more cycles failed in a row; only
# those few are read.
$script:RunnerFaultStreamScanCount = 5

function ConvertFrom-RunnerAttemptTime {
    # Private: an attempt history timestamp as UTC, or $null. The index is read
    # with ISO-8601 text kept as text, and an older reader's [datetime] is
    # taken as it is.
    param([AllowNull()]$Value)
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    $parsed = [datetime]::MinValue
    if ($Value -and [datetime]::TryParse([string]$Value, [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) { return $parsed.ToUniversalTime() }
    return $null
}

function Get-EarlierCycleFolder {
    # Private: the cycle folders beside CycleFolder in its log directory, newest
    # first, each with the start its name carries to the second
    # (Format-CycleFolderBaseName; a suffix follows while the cycle is open and
    # once it is archived).
    param([Parameter(Mandatory)][string]$CycleFolder)
    $current = Split-Path -Leaf $CycleFolder
    try {
        $folders = @(Get-ChildItem -LiteralPath (Split-Path -Parent $CycleFolder) -Directory -ErrorAction Stop)
    } catch {
        Write-Verbose "Get-EarlierCycleFolder: the log directory is unreadable: $($_.Exception.Message)"
        return @()
    }
    $cycles = foreach ($folder in $folders) {
        $nameMatch = [regex]::Match($folder.Name, '^\d{6}\.(\d{4}-\d{2}-\d{2}\.\d{2}-\d{2}-\d{2})\.')
        $startUtc = [datetime]::MinValue
        if ($folder.Name -ceq $current -or -not $nameMatch.Success -or ($folder.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            -not [datetime]::TryParseExact($nameMatch.Groups[1].Value, 'yyyy-MM-dd.HH-mm-ss', [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$startUtc)) { continue }
        [pscustomobject]@{ FullName = $folder.FullName; StartUtc = $startUtc }
    }
    return @($cycles | Sort-Object -Property StartUtc, FullName -Descending)
}

function Add-PendingRunnerAttemptFault {
    <#
    .SYNOPSIS
        Queue a runner_fault event for each failed runner attempt the attempt
        history records and no runner_fault carried yet; returns the number
        queued.
    .DESCRIPTION
        Reads runtime/runner-attempts/index.json. A failure is queued only when
        it finished after the newest attempt of another generation that passed:
        a failure before that pass was the stream's to carry when the cycles
        after it opened, and its line would now be more than an hour behind the
        host's event stream, which Loki refuses. Only the attempts list is
        read. The event carries what the history keeps of the fault the runner
        published, dated when the attempt failed and placed ahead of any queued
        event dated after it, with an eventId derived from the attempt
        generation, so a copy delivered twice is one event to a consumer.

        A marker beside the attempt's record says the fault is queued. A fault
        the runner queued itself gets the marker and no second event, and so
        does one the stream of a cycle opened after the attempt failed already
        carries; the newest few earlier streams are read. An add the queue
        refuses leaves no marker, so the next cycle tries again.
    .PARAMETER CycleFolder
        The folder of the cycle that is opening. The cycle folders beside it in
        the log directory are the cycles before it.
    .PARAMETER RuntimeDir
        The runtime directory. Defaults to $env:YURUNA_RUNTIME_DIR.
    .PARAMETER CurrentAttemptGeneration
        The attempt this cycle runs under, which is neither a candidate nor the
        bound. Defaults to $env:YURUNA_CYCLE_GENERATION.
    .OUTPUTS
        [int] The number of events queued.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Telemetry bookkeeping: queues already-recorded faults and writes a marker file beside each attempt record.')]
    param(
        [Parameter(Mandatory)][string]$CycleFolder,
        [string]$RuntimeDir = $env:YURUNA_RUNTIME_DIR,
        [AllowEmptyString()][string]$CurrentAttemptGeneration = $env:YURUNA_CYCLE_GENERATION
    )
    if (-not $RuntimeDir) { return 0 }
    $attemptRoot = Join-Path $RuntimeDir 'runner-attempts'
    $indexPath = Join-Path $attemptRoot 'index.json'
    if (-not (Test-Path -LiteralPath $indexPath -PathType Leaf)) { return 0 }
    try {
        $jsonOption = $script:PendingCycleEventJsonOption
        $index = [IO.File]::ReadAllText($indexPath) | ConvertFrom-Json -AsHashtable @jsonOption -ErrorAction Stop
        $rootItem = Get-Item -LiteralPath $attemptRoot -Force -ErrorAction Stop
    } catch {
        Write-Verbose "Add-PendingRunnerAttemptFault: the attempt history is unreadable: $($_.Exception.Message)"
        return 0
    }
    if ($index -isnot [System.Collections.IDictionary] -or ($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return 0 }
    $attempts = @(@($index['attempts']) | Where-Object { $_ -is [System.Collections.IDictionary] })
    $bound = [datetime]::MinValue
    foreach ($attempt in $attempts) {
        if ($attempt['passed'] -ne $true -or [string]$attempt['attemptGeneration'] -ceq $CurrentAttemptGeneration) { continue }
        $finishedAt = ConvertFrom-RunnerAttemptTime -Value $attempt['finishedAtUtc']
        if ($finishedAt -and $finishedAt -gt $bound) { $bound = $finishedAt }
    }
    # Candidates come from attempts alone. olderFailures are failures some later
    # attempt passed after; when that pass is this attempt's own gate, which the
    # bound leaves out, the oldest failure of a streak longer than the window is
    # not queued. A pass that left the window leaves nothing to tell it from an
    # earlier pass whose cycles carried that failure (in move mode even its cycle
    # folder is gone), and a runner that queues its own faults queued it already.
    $candidates = @(foreach ($attempt in $attempts) {
        $generation = [string]$attempt['attemptGeneration']
        if ($attempt['passed'] -ne $false -or -not $generation -or $generation -ceq $CurrentAttemptGeneration) { continue }
        $recordMatch = [regex]::Match([string]$attempt['recordPath'], '^runner-attempts/([0-9a-f]{24})/(?:runner-fault|config-gate)\.json$')
        if (-not $recordMatch.Success) { continue }
        $finishedAt = ConvertFrom-RunnerAttemptTime -Value $attempt['finishedAtUtc']
        if (-not $finishedAt -or $finishedAt -le $bound) { continue }
        [pscustomobject]@{ Entry = $attempt; Generation = $generation; FolderName = $recordMatch.Groups[1].Value; FinishedAtUtc = $finishedAt }
    })
    if ($candidates.Count -eq 0) { return 0 }
    $candidates = @($candidates | Sort-Object -Property FinishedAtUtc)
    if (-not (Get-Command Write-YurunaStateFileJson -ErrorAction SilentlyContinue)) {
        try { Import-Module (Join-Path $PSScriptRoot 'Test.StateFile.psm1') -DisableNameChecking -ErrorAction Stop }
        catch {
            Write-Verbose "Add-PendingRunnerAttemptFault: Test.StateFile.psm1 unavailable: $($_.Exception.Message)"
            return 0
        }
    }
    # A runner that queues its faults put each one in the queue already; a
    # snapshot is enough, since no runner records a fault for an attempt it
    # is not running.
    $queue = Read-PendingCycleEventQueue -Path (Join-Path $RuntimeDir $script:PendingCycleEventFileName)
    [string[]]$runnerQueued = @(if ($queue) {
        @($queue.events) | Where-Object { [string]$_['event'] -ceq 'runner_fault' } | ForEach-Object { [string]$_['attemptGeneration'] }
    })
    # A fault the runner queued and a cycle older than this code carried left
    # the queue with no marker; the stream of a cycle opened after the attempt
    # failed holds it. A cycle folder name carries the start to the second.
    $firstFailure = $candidates[0].FinishedAtUtc
    $firstFailure = $firstFailure.AddTicks(-($firstFailure.Ticks % [timespan]::TicksPerSecond))
    $carried = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($cycle in @(Get-EarlierCycleFolder -CycleFolder $CycleFolder | Where-Object { $_.StartUtc -ge $firstFailure } | Select-Object -First $script:RunnerFaultStreamScanCount)) {
        $stream = Join-Path $cycle.FullName 'cycle.events.ndjson'
        if (-not (Test-Path -LiteralPath $stream -PathType Leaf)) { continue }
        try {
            foreach ($line in [IO.File]::ReadLines($stream)) {
                if (-not $line.Contains('"runner_fault"')) { continue }
                try { $streamEvent = $line | ConvertFrom-Json -AsHashtable @jsonOption -ErrorAction Stop }
                catch {
                    Write-Verbose "Add-PendingRunnerAttemptFault: a line of '$stream' is unreadable: $($_.Exception.Message)"
                    continue
                }
                if ($streamEvent -is [System.Collections.IDictionary] -and [string]$streamEvent['event'] -ceq 'runner_fault' -and $streamEvent['attemptGeneration']) {
                    $null = $carried.Add([string]$streamEvent['attemptGeneration'])
                }
            }
        } catch {
            Write-Verbose "Add-PendingRunnerAttemptFault: '$stream' is unreadable: $($_.Exception.Message)"
        }
    }
    $queued = 0
    foreach ($candidate in $candidates) {
        try {
            # The record lives in the attempt's own folder, named for its
            # generation, which must be a directory and not a link.
            $digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($candidate.Generation))).ToLowerInvariant()
            if ($digest.Substring(0, 24) -cne $candidate.FolderName) { continue }
            $folder = Get-Item -LiteralPath (Join-Path $attemptRoot $candidate.FolderName) -Force -ErrorAction Stop
            if (-not $folder.PSIsContainer -or ($folder.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
            $marker = Join-Path $folder.FullName $script:RunnerAttemptQueuedMarker
            if (Test-Path -LiteralPath $marker) { continue }
            # A fault the runner queued, or an earlier cycle carried, gets only the marker.
            if ($runnerQueued -cnotcontains $candidate.Generation -and -not $carried.Contains($candidate.Generation)) {
                $entry = $candidate.Entry
                $startedAt = ConvertFrom-RunnerAttemptTime -Value $entry['startedAtUtc']
                $eventIDBytes = [byte[]]@([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes('runner_fault:' + $candidate.Generation))[0..15])
                $faultEvent = @{
                    timestamp             = $candidate.FinishedAtUtc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                    event                 = 'runner_fault'
                    failureClass          = [string]$entry['failureClass']
                    stage                 = [string]$entry['stage']
                    errorMessage          = [string]$entry['description']
                    attemptGeneration     = $candidate.Generation
                    attemptStartedAtUtc   = if ($startedAt) { $startedAt.ToString('o') } else { '' }
                    attemptElapsedSeconds = if ($startedAt) { [math]::Max(0, [math]::Round(($candidate.FinishedAtUtc - $startedAt).TotalSeconds, 3)) } else { $null }
                    frameworkCommitSha    = [string]$entry['frameworkCommitSha']
                    recordPath            = [string]$entry['recordPath']
                    transcriptPath        = [string]$entry['transcriptPath']
                    recordedAt            = $candidate.FinishedAtUtc.ToString('o')
                    eventId               = [guid]::new($eventIDBytes).ToString()
                }
                if (-not (Add-PendingCycleEvent -EventRecord $faultEvent -RuntimeDir $RuntimeDir -InTimeOrder)) {
                    Write-Verbose "Add-PendingRunnerAttemptFault: the fault of attempt '$($candidate.Generation)' was not queued; the next cycle tries again."
                    continue
                }
                $queued++
            }
            $markerSaved = Write-YurunaStateFileJson -Path $marker -Confirm:$false -InputObject ([ordered]@{
                attemptGeneration = $candidate.Generation
                queuedAtUtc       = [DateTime]::UtcNow.ToString('o')
            })
            if (-not $markerSaved) { Write-Verbose "Add-PendingRunnerAttemptFault: no marker for attempt '$($candidate.Generation)'; its fault can be queued again." }
        } catch {
            Write-Verbose "Add-PendingRunnerAttemptFault: attempt '$($candidate.Generation)' skipped: $($_.Exception.Message)"
        }
    }
    return $queued
}

function New-YurunaDegradationRecord {
    <#
    .SYNOPSIS
        Builds the `degradation` event hashtable. Pure -- separated from the
        emitter so the field contract is unit-testable without an open cycle
        event stream.
    .OUTPUTS
        [hashtable] the event record for Send-CycleEventSafely.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Pure builder: constructs and returns the degradation record; changes no system state.')]
    param(
        [Parameter(Mandatory)][string]$Dependency,
        [Parameter(Mandatory)][string]$Primary,
        [Parameter(Mandatory)][string]$Fallback,
        [string]$Reason = '',
        [ValidateSet('soft','hard')][string]$Severity = 'soft',
        [string]$Timestamp,
        # The guest the degradation concerns, when it concerns one. Left off the
        # record when empty, so a host-wide degradation keeps its shape.
        [string]$VMName = ''
    )
    if (-not $Timestamp) { $Timestamp = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture) }
    $record = @{
        timestamp  = $Timestamp
        event      = 'degradation'
        dependency = [string]$Dependency
        primary    = [string]$Primary
        fallback   = [string]$Fallback
        reason     = [string]$Reason
        severity   = [string]$Severity
    }
    if ($VMName) { $record['vmName'] = $VMName }
    return $record
}

function Send-YurunaDegradation {
    <#
    .SYNOPSIS
        Records that the harness fell back from a primary mechanism to a lesser
        alternative and is CONTINUING in a degraded mode -- the observability
        contract for graceful degradation.
    .DESCRIPTION
        Emits a structured `degradation` event onto cycle.events.ndjson so a
        degraded-but-passing cycle is first-class and queryable, instead of a
        silent (or merely Write-Verbose) fallback that reads as a clean pass.
        Distinct from the *_failed / *_unavailable events: those report a
        capability that BROKE; a degradation reports one that was unavailable
        and was WORKED AROUND, the cycle proceeding.

        Thin wrapper over Send-CycleEventSafely (schema-validated, never throws,
        no-ops when the cycle event stream isn't open), so a degradation can
        never fail a cycle. Also writes one Write-Information breadcrumb so the
        fallback is visible in the console log without each call site repeating
        the line.
    .PARAMETER Dependency
        The subsystem/capability that degraded (e.g. 'keystroke-mechanism',
        'capture-feed', 'caching-proxy-service').
    .PARAMETER Primary
        The preferred mechanism that was unavailable (e.g. 'ssh-sequence').
    .PARAMETER Fallback
        The lesser alternative actually taken (e.g. 'gui-sequence').
    .PARAMETER Reason
        Short human reason for the fallback.
    .PARAMETER Severity
        'soft' (default) -- work continues degraded; 'hard' -- proceeding but a
        material capability is lost (degradation is soft by nature, so rarely).
    .PARAMETER VMName
        The guest the degradation concerns, recorded as vmName; omitted when
        the degradation is not about one guest.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions',
        '', Justification = 'Append-only telemetry pass-through; no destructive operation.')]
    param(
        [Parameter(Mandatory)][string]$Dependency,
        [Parameter(Mandatory)][string]$Primary,
        [Parameter(Mandatory)][string]$Fallback,
        [string]$Reason = '',
        [ValidateSet('soft','hard')][string]$Severity = 'soft',
        [string]$VMName = ''
    )
    Send-CycleEventSafely -EventRecord (New-YurunaDegradationRecord `
        -Dependency $Dependency -Primary $Primary -Fallback $Fallback `
        -Reason $Reason -Severity $Severity -VMName $VMName)
    $suffix = if ($Reason) { " ($Reason)" } else { '' }
    Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_240763f964a4eefb' -Arguments @{ dependency = "${Dependency}"; primary = "${Primary}"; fallback = "${Fallback}"; suffix = "${suffix}" })
}

function Add-OcrHistoryFrame {
    <# .SYNOPSIS
    Adds a capture to the bounded OCR ring and removes evicted image/text sidecars.
    .DESCRIPTION
    The ring keeps the frames leading up to a failure, and on a guest that
    stalled early in its run those are all the same stalled screen. So the
    first frames the ring evicts are moved to an 'earliest' folder beside it
    instead of deleted, up to KeepEarliest of them, and the failure evidence
    also shows how the guest got there. The folder lives inside the ring
    directory: the success cleanup removes it with the ring, and the ring
    repair's top-level sweep leaves it alone.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Internal bounded diagnostic ring retention; callers own capture confirmation.')]
    param(
        [Parameter(Mandatory)][Collections.Generic.Queue[string]]$Queue,
        [Parameter(Mandatory)][string]$Path,
        [int]$Limit = 20,
        # About two minutes at the usual poll interval.
        [int]$KeepEarliest = 24
    )
    $Limit = [Math]::Clamp($Limit, 1, 240)
    $KeepEarliest = [Math]::Clamp($KeepEarliest, 0, 120)
    $Queue.Enqueue($Path)
    while ($Queue.Count -gt $Limit) {
        $evict = $Queue.Dequeue()
        $sidecar = [IO.Path]::ChangeExtension($evict, '.txt')
        if ($KeepEarliest -gt 0 -and [IO.File]::Exists($evict)) {
            try {
                $earliestDir = Join-Path ([IO.Path]::GetDirectoryName($evict)) 'earliest'
                $kept = if ([IO.Directory]::Exists($earliestDir)) { [IO.Directory]::GetFiles($earliestDir, '*.png').Length } else { 0 }
                if ($kept -lt $KeepEarliest) {
                    $null = [IO.Directory]::CreateDirectory($earliestDir)
                    [IO.File]::Move($evict, (Join-Path $earliestDir ([IO.Path]::GetFileName($evict))), $true)
                    if ([IO.File]::Exists($sidecar)) {
                        [IO.File]::Move($sidecar, (Join-Path $earliestDir ([IO.Path]::GetFileName($sidecar))), $true)
                    }
                    continue
                }
            } catch {
                Write-Verbose "Add-OcrHistoryFrame: keeping an earliest frame failed: $($_.Exception.Message)"
            }
        }
        Remove-Item -LiteralPath $evict -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $sidecar -Force -ErrorAction SilentlyContinue
    }
}

Export-ModuleMember -Function Add-OcrHistoryFrame, Start-LogFile, Stop-LogFile, Get-CycleTelemetryGap, Start-NestedLogFile, Stop-NestedLogFile, Get-YurunaLogPreamble, Get-CycleGuestDataFolder, Get-CycleScreenDir, Save-StepFailureEvidence, Format-CycleFolderBaseName, Get-CycleFolderIdentity, Copy-CycleFailureRecord, Write-CycleNdjsonEvent, Get-CycleEventDelivery, Write-CycleManifest, Send-CycleEventSafely, Add-PendingCycleEvent, Send-PendingCycleEvent, New-YurunaDegradationRecord, Send-YurunaDegradation, Invoke-CycleLogRotation
