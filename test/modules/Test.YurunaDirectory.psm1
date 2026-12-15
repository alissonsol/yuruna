<#PSScriptInfo
.VERSION 2026.12.14
.GUID 4201fdd8-53b7-4416-b2a6-1f61d3cff3af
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

# Idempotent setup helpers for Yuruna directory env vars: default a path
# under <testRoot>/status/<sub>, create the directory if missing, return
# the resolved path. Two semantically-split exports: bulky logs
# (Initialize-YurunaLogDir) and small runtime state
# (Initialize-YurunaRuntimeDir).

function Initialize-YurunaLogDir {
    <#
    .SYNOPSIS
        Ensure $env:YURUNA_LOG_DIR points to a writable log directory,
        creating the directory if needed. Idempotent.
    .DESCRIPTION
        $env:YURUNA_LOG_DIR is the unified reference for Yuruna's log
        directory: bulky HTML transcripts, OCR debug images, failure
        screenshots, per-component debug subdirs (NewText, Screenshot).
        Separate from $env:YURUNA_RUNTIME_DIR, which holds the small
        operationally-interesting state files (pids, status.json,
        control flags). Callers should reference $env:YURUNA_LOG_DIR
        directly after invoking this initializer at least once.
    .OUTPUTS
        System.String. The resolved $env:YURUNA_LOG_DIR path, for the
        common case where a caller wants it inline.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    if (-not $env:YURUNA_LOG_DIR) {
        # Default: <testRoot>/status/log/. Co-located with the runtime dir
        # and served by the status HTTP server at /log/<name>, so bulky
        # diagnostic artifacts (HTML transcripts, OCR debug images,
        # failure screenshots) can be linked directly from the status
        # page without copying them out of %TEMP%. Override by setting
        # $env:YURUNA_LOG_DIR before import; the server maps /log/* onto
        # the overridden path.
        $testRoot = Split-Path -Parent $PSScriptRoot
        $env:YURUNA_LOG_DIR = Join-Path -Path $testRoot -ChildPath 'status' -AdditionalChildPath 'log'
    }
    if (-not (Test-Path $env:YURUNA_LOG_DIR)) {
        New-Item -ItemType Directory -Path $env:YURUNA_LOG_DIR -Force | Out-Null
    }
    return $env:YURUNA_LOG_DIR
}

function Initialize-YurunaRuntimeDir {
    <#
    .SYNOPSIS
        Ensure $env:YURUNA_RUNTIME_DIR points to a writable runtime directory,
        creating the directory if needed. Idempotent.
    .DESCRIPTION
        $env:YURUNA_RUNTIME_DIR holds the small operationally-interesting
        state files: status.json, *.pid files, control.*-pause flags,
        ipaddresses.txt, caching-proxy-service.txt, server.err, host.uuid,
        host-network.txt, host-network.json, and the detached host-service
        script. Keeping these separate from
        $env:YURUNA_LOG_DIR (which contains bulky HTML transcripts and OCR
        debug artifacts) makes investigations faster -- you don't sift
        through hundreds of log files to find the current runner.pid.

        Default location is <testRoot>/status/runtime/ so the status HTTP
        server can serve the files at /runtime/<name>. Callers can override
        by setting $env:YURUNA_RUNTIME_DIR before import; the host service
        then maps /runtime/* onto the overridden path.
    .OUTPUTS
        System.String. The resolved $env:YURUNA_RUNTIME_DIR path.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    if (-not $env:YURUNA_RUNTIME_DIR) {
        # <testRoot>/status/runtime/ -- this module lives at test/modules/
        # so two levels up is test/.
        $testRoot = Split-Path -Parent $PSScriptRoot
        $env:YURUNA_RUNTIME_DIR = Join-Path -Path $testRoot -ChildPath 'status' -AdditionalChildPath 'runtime'
    }
    if (-not (Test-Path $env:YURUNA_RUNTIME_DIR)) {
        New-Item -ItemType Directory -Path $env:YURUNA_RUNTIME_DIR -Force | Out-Null
    }
    return $env:YURUNA_RUNTIME_DIR
}

Import-Module (Join-Path $PSScriptRoot 'Test.HostIdentitySeed.psm1') -DisableNameChecking

# A claim writes its id within milliseconds of creating host.uuid; one still
# empty after this long was interrupted and is safe to clear.
$script:HostIDEmptyRepairSeconds = 60
$script:HostIDRepairing = $false

function Get-YurunaHostID {
    <#
    .SYNOPSIS
        Stable per-host identity (distinct from hostname; survives rename),
        persisted in $env:YURUNA_RUNTIME_DIR/host.uuid. 42-prefixed for visual
        filtering in unified pool logs.
    .DESCRIPTION
        The multi-host pool harness joins cross-host telemetry on
        (hostID, runID, cycleStartTimeUtc); hostname can collide and rename, so a persisted
        UUID is the durable key. Shares the one host.uuid file -- same path, same
        42-prefixed format -- with Test.Performance's Get-PerformanceHostID; the file is the
        single source of truth, created once early in the single outer-runner
        process. A host that loses the runtime dir re-derives the SAME id from
        its hardware where a stable key can be read, so a reimage or a re-clone
        does not fork its pool history; set YURUNA_HOST_ID_SEED=random to re-key
        deliberately, and see Get-SeededHostID for which keys count.
        Process entry points cache the value on
        $global:__YurunaHostID at script top (the same pattern as
        $global:__YurunaRunID) so the NDJSON hot path reads a global, not the disk.
    .OUTPUTS
        System.String -- the host UUID, or $null if the runtime dir is unwritable.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$RuntimeDir)
    if (-not $RuntimeDir) { $RuntimeDir = Initialize-YurunaRuntimeDir }
    elseif (-not (Test-Path -LiteralPath $RuntimeDir)) {
        try { [void][IO.Directory]::CreateDirectory($RuntimeDir) } catch { return $null }
    }
    if (-not $runtimeDir) { return $null }
    $uuidFile = Join-Path $runtimeDir 'host.uuid'
    if (Test-Path -LiteralPath $uuidFile) {
        try {
            $existing = ([System.IO.File]::ReadAllText($uuidFile)).Trim()
            if ($existing) { return $existing }
        } catch { Write-Verbose "Get-YurunaHostID: read failed, regenerating: $($_.Exception.Message)" }
    }
    # Derived from a stable hardware key when one can be read, so a machine that
    # lost this file comes back as the same host instead of forking its pool
    # history under a fresh identity. Random is the fallback, and the shape is
    # the same either way -- 42-prefixed (matches Get-PerformanceHostID): '42' + 30
    # hex = 32 chars.
    $id = Resolve-SeededHostID
    if (-not $id) { $id = '42' + ([Guid]::NewGuid().ToString('N')).Substring(2, 30) }
    # See https://yuruna.link/4213a0b3-0193
    $claim = $null
    try {
        $claim = [System.IO.File]::Open($uuidFile, [System.IO.FileMode]::CreateNew,
            [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
    } catch {
        Write-Verbose "Get-YurunaHostID: did not win the host.uuid claim: $($_.Exception.Message)"
    }
    if ($claim) {
        try {
            $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($id)
            $claim.Write($bytes, 0, $bytes.Length)
            $claim.Flush()
            return $id
        } catch {
            Write-Verbose "Get-YurunaHostID: host.uuid could not be written: $($_.Exception.Message)"
            return $null
        } finally { $claim.Dispose() }
    }
    # The winner owns the path from the instant it is created, so a loser reading
    # straight away can catch it before the id is flushed. Give that write a bounded
    # window to land instead of reading one empty file and calling it corrupt.
    foreach ($attempt in 1..5) {
        try {
            $winner = ([System.IO.File]::ReadAllText($uuidFile)).Trim()
            if ($winner) { return $winner }
        } catch { Write-Verbose "Get-YurunaHostID: winner re-read failed: $($_.Exception.Message)" }
        Start-Sleep -Milliseconds 20
    }
    # An empty host.uuid that stayed empty long past any winner's flush is the
    # remains of a claim that crashed between create and write: it holds no
    # identity to protect, so it is cleared and claimed once more (the seeded
    # derivation above brings the same machine back as the same host). The age
    # is read again just before the delete, so a fresh claim that appeared in
    # between is never removed. A nonempty file is never overwritten: an
    # operator removes it to deliberately re-key.
    if (-not $script:HostIDRepairing) {
        try {
            $info = [System.IO.FileInfo]::new($uuidFile)
            if ($info.Exists -and -not ([System.IO.File]::ReadAllText($uuidFile)).Trim() -and
                $info.LastWriteTimeUtc -lt [DateTime]::UtcNow.AddSeconds(-$script:HostIDEmptyRepairSeconds)) {
                $info.Refresh()
                if ($info.Length -eq 0 -and $info.LastWriteTimeUtc -lt [DateTime]::UtcNow.AddSeconds(-$script:HostIDEmptyRepairSeconds)) {
                    [System.IO.File]::Delete($uuidFile)
                    Write-Verbose "Get-YurunaHostID: cleared an empty host.uuid left by an interrupted claim."
                    $script:HostIDRepairing = $true
                    try { return (Get-YurunaHostID -RuntimeDir $runtimeDir) } finally { $script:HostIDRepairing = $false }
                }
            }
        } catch { Write-Verbose "Get-YurunaHostID: empty host.uuid repair failed: $($_.Exception.Message)" }
    }
    Write-Verbose "Get-YurunaHostID: host.uuid could not be persisted; returning null."
    return $null
}

function Format-YurunaHostID {
    <#
    .SYNOPSIS
        The GUID-dashed spelling of a host ID (8-4-4-4-12), for every surface
        that shows an operator a FULL one.
    .DESCRIPTION
        Get-YurunaHostID mints and every store keys on the undashed 32-hex form,
        so this is a rendering and nothing that goes back to a store may be built
        from it. It exists because 32 undifferentiated hex characters are not
        checkable against another screen by eye, and a lab holds a dozen ids that
        share the '42' prefix -- the dashes are what let an operator confirm they
        are looking at the same machine in two places. ConvertTo-YurunaHostID is
        the inverse and takes this spelling back to the key, which is why every
        pool-admin command accepts an id pasted off a panel.

        A value that is not 32 hex is returned untouched: a pool GUID already
        carries its dashes, and an id in some other shape is not this function's
        to reinterpret.
    .OUTPUTS
        System.String -- the id as 8-4-4-4-12, or the input unchanged.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter()][AllowNull()][string]$HostID)
    if ([string]::IsNullOrWhiteSpace($HostID)) { return [string]$HostID }
    $h = $HostID.Trim()
    if ($h -notmatch '^[0-9a-fA-F]{32}$') { return $HostID }
    return ('{0}-{1}-{2}-{3}-{4}' -f $h.Substring(0, 8), $h.Substring(8, 4), $h.Substring(12, 4), $h.Substring(16, 4), $h.Substring(20, 12))
}

function Test-PidFileIdentity {
    <#
    .SYNOPSIS
        True when $Process is plausibly the process that wrote $PidFile.
    .DESCRIPTION
        A detached service writes its pidfile just after it starts, so a
        genuine owner started at (or a hair before) the pidfile's mtime; a
        process that reused the PID after the owner died started later. This
        is the identity check that lets a kill path force-kill ONLY the real
        server: on a long-uptime host the OS recycles PIDs, so a bare
        "process exists and is a pwsh" test can kill an unrelated process --
        e.g. the freshly-launched outer runner that inherited the dead
        server's PID after a reboot. Returns $false when the process is
        null, is not a PowerShell process, started after the pidfile, or its
        StartTime / the pidfile mtime is unreadable -- a caller must never
        force-kill a PID it cannot confirm. Companion of Clear-StalePidFile
        (which clears the stale pidfile once identity is disproven).
    .PARAMETER PidFile
        Absolute path to the pidfile whose mtime dates the owner's launch.
    .PARAMETER Process
        The live process currently holding that PID (Get-Process result).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$PidFile,
        $Process
    )
    if ($null -eq $Process) { return $false }
    if ($Process.ProcessName -notmatch 'pwsh|PowerShell') { return $false }
    try {
        $mtime = (Get-Item -LiteralPath $PidFile -ErrorAction Stop).LastWriteTime
        return ($Process.StartTime -le $mtime.AddSeconds(2))
    } catch {
        Write-Verbose "Test-PidFileIdentity: cannot confirm identity for PID $($Process.Id): $($_.Exception.Message)"
        return $false
    }
}

function Stop-YurunaPidFileService {
    <#
    .SYNOPSIS
        Stops a detached service only after confirming its recorded process identity.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$PidFile, [Parameter(Mandatory)][string]$ServiceName)
    if (-not $PSCmdlet.ShouldProcess($ServiceName, 'Stop the recorded service process and remove its PID file')) { return }
    if (-not (Test-Path -LiteralPath $PidFile)) { Write-Output "No PID file found at '$PidFile'. Service may not be running."; return }
    $value = [IO.File]::ReadAllText($PidFile).Trim()
    $servicePid = 0
    if (-not [int]::TryParse($value, [ref]$servicePid) -or $servicePid -le 0) {
        Write-Output 'PID file is invalid. Removing the stale file.'
        Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
        return
    }
    $process = Get-Process -ID $servicePid -ErrorAction SilentlyContinue
    try {
        if (-not $process) { Write-Output "Process $servicePid is not running. Service was already stopped." }
        elseif (Test-PidFileIdentity -PidFile $PidFile -Process $process) {
            Stop-Process -ID $servicePid -Force -ErrorAction Stop
            Write-Output "$ServiceName stopped (PID $servicePid)."
        } else { Write-Warning "PID $servicePid is not the recorded $ServiceName process. Removing the stale PID file without killing it." }
        Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
    } finally { if ($process) { $process.Dispose() } }
}

Export-ModuleMember -Function Stop-YurunaPidFileService, Initialize-YurunaLogDir, Initialize-YurunaRuntimeDir, Get-YurunaHostID, Format-YurunaHostID, Test-PidFileIdentity
