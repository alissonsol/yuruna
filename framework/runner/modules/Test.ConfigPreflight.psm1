<#PSScriptInfo
.VERSION 2026.12.18
.GUID 426aeda1-aa39-4af4-ab2d-2e9d00f2ca45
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

# --- REGION: https://yuruna.link/42d38664-0006
# See https://yuruna.link/4213a0b3-0035

# One-release compatibility window for Test-RunnerConfig producers that predate the
# structured sidecar. Remove the stdout FAILURES-block reader in release
# 2026.11, no later than 2026-11-30. Naming both boundaries here makes the
# fallback mechanically discoverable instead of leaving an immortal "legacy"
# branch with no owner or deadline.
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Test.StateFile.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Test.RunnerAttemptHistory.psm1') -DisableNameChecking
$script:LegacyFailureBlockRemovalRelease = '2026.11'
$script:LegacyFailureBlockRemovalDate = '2026-11-30'

function Invoke-PreCycleConfigCheck {
    <#
    .SYNOPSIS
        Run Test-RunnerConfig.ps1 as a pre-cycle gate. Returns a hashtable
        with `passed` and `exitCode`. Caller decides whether to bail.
    .PARAMETER TestRoot
        Directory containing Test-RunnerConfig.ps1.
    .PARAMETER ConfigPath
        Path to test.config.yml to validate.
    .PARAMETER Skip
        If true, return passed=$true without running anything (caller
        passed -SkipPreCycleConfigCheck or similar bypass).
    .PARAMETER SkipReason
        What to name as the bypass in the SKIPPED line, so a reader can tell an
        operator's deliberate -SkipPreCycleConfigCheck from a structural bypass such as a
        nested run inheriting its owner's verdict. Ignored unless -Skip.
    .PARAMETER CallerName
        Short label used in the banner so the operator sees which entry
        point owned the gate failure ('Start-TestRunner', 'Debug-TestSequence',
        'Invoke-ProjectCycle').
    .PARAMETER ExpectStorageConfigured
        Tells the gate that shared storage was supposed to have been configured
        before it ran, so an unconfigured networkStorage pool tier is a FAILURE
        rather than the "no NAS here, that is fine" it means to an operator who
        never asked for one. Only a caller that just tried to configure storage
        knows this, so it is passed in rather than inferred.
    .OUTPUTS
        @{ passed = [bool]; exitCode = [int]; skipped = [bool]; lines = [string[]]
           failureLines = [string[]]; warningLines = [string[]]
           structuredResult = <child sidecar>; startedAtUtc = [string] }

        The sidecar is preserved verbatim, including optional per-failure cause
        and class fields. Older children may omit them; callers must not infer a
        transient classification from translated message text.

        `failureLines` is the FAILURES excerpt this function also writes to the
        console, empty on every passing or skipped path. It is returned as well
        as written because the console write goes out on the INFORMATION stream,
        and a caller that redirects stream 6 -- as a runner that files each
        step's narration into a log rather than onto the screen -- silently takes
        this with it. Such a caller re-emits these lines on a stream it keeps, so
        the operator still learns WHY the gate refused; without the field it
        would have to re-parse the transcript to find out.

        `warningLines` contains run-level advisories, without formatting, for
        callers that surface them on either a passing or failing gate.

        `lines` is the child's full transcript, on every path INCLUDING success.
        This is the one step whose whole job is to describe the machine, and a
        green verdict is not the same as nothing to say: the WARN lines naming an
        unreachable server, a missing vault credential or a skipped active
        preflight are exactly what a reader needs when the next step fails. A
        caller that wants a silent green simply ignores the field; one that keeps
        a run log should file it there.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$TestRoot,
        [Parameter(Mandatory)][string]$ConfigPath,
        [switch]$Skip,
        [string]$SkipReason = '-SkipPreCycleConfigCheck',
        [string]$CallerName = 'Test',
        [switch]$ExpectStorageConfigured
    )
    # Created before the first return so every exit path carries the same shape.
    # A key that exists on some returns and not others is a null dereference
    # waiting for the day someone puts Set-StrictMode on a caller.
    $startedAtUtc = [DateTime]::UtcNow.ToString('o')
    $capturedLines = [System.Collections.Generic.List[string]]::new()
    [string[]]$warningLines = @()
    $gateScript = Join-Path (Split-Path -Parent (Split-Path -Parent $TestRoot)) 'operate/Test-RunnerConfig.ps1'
    if (-not (Test-Path -LiteralPath $gateScript)) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_bfd82336e946d877' -Arguments @{ callerName = "$CallerName"; gateScript = "$gateScript" })
        return @{ passed = $true; exitCode = 0; skipped = $true; lines = $capturedLines.ToArray(); failureLines = @(); warningLines = $warningLines; structuredResult = $null; startedAtUtc = $startedAtUtc }
    }
    if ($Skip) {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_6c78ee15c3d85e9a' -Arguments @{ callerName = "$CallerName"; skipReason = "$SkipReason" }) -InformationAction Continue
        return @{ passed = $true; exitCode = 0; skipped = $true; lines = $capturedLines.ToArray(); failureLines = @(); warningLines = $warningLines; structuredResult = $null; startedAtUtc = $startedAtUtc }
    }
    # See https://yuruna.link/4213a0b3-0036
    if (-not (Get-Module -Name 'Test.InnerSpawn')) {
        Import-Module (Join-Path $PSScriptRoot 'Test.InnerSpawn.psm1') -Global -Force -DisableNameChecking -Verbose:$false
    }
    $pwshExe = Test.InnerSpawn\Get-PwshExePath
    # Only appended when asked for: the argument vector is a contract with
    # Test-RunnerConfig.ps1, and an unconditional flag would also have to be understood
    # by every stand-in gate script a test substitutes for it.
    $gateArgument = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $gateScript,
                      '-SkipSend', '-ConfigPath', $ConfigPath)
    if ($ExpectStorageConfigured) { $gateArgument += '-ExpectStorageConfigured' }
    # The child reports its failures as data here, and the block it prints
    # stays what it always was: text for a person. The parent used to recover
    # that block by matching the English in its header and footer, which made a
    # sentence a wire format -- reword it, or run on a host that renders it in
    # another language, and the parent finds no failures in a child that failed.
    $sidecarPath = Join-Path ([IO.Path]::GetTempPath()) ("yuruna-preflight-" + [Guid]::NewGuid().ToString('n') + '.json')
    $priorSidecar = $env:YURUNA_FAILURE_SIDECAR
    $env:YURUNA_FAILURE_SIDECAR = $sidecarPath

    # --- REGION: https://yuruna.link/42d69dfa-0018
    # The outer finally removes the sidecar on every path, a throw from the
    # gate pipeline included; the inner one restores the variable first.
    $sidecar = $null
    try {
        try {
            @() | & $pwshExe @gateArgument 2>&1 |
                ForEach-Object { [void]$capturedLines.Add("$_") }
            $gateExit = $LASTEXITCODE
        } finally {
            $env:YURUNA_FAILURE_SIDECAR = $priorSidecar
        }
        if (Test-Path -LiteralPath $sidecarPath -PathType Leaf) {
            try { $sidecar = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($sidecarPath)) }
            catch { $sidecar = $null }
        }
    } finally {
        Remove-Item -LiteralPath $sidecarPath -Force -ErrorAction SilentlyContinue
    }
    if ($sidecar -and $sidecar.PSObject.Properties['warnings']) {
        $warningLines = @($sidecar.warnings)
    }
    if ($gateExit -ne 0) {
        # See https://yuruna.link/4213a0b3-0037
        $failureLines = [System.Collections.Generic.List[string]]::new()
        $startIdx = -1
        $endIdx = -1
        # The text scan below stays as a fallback for one release: a gate
        # built before the sidecar, or a stand-in a test substitutes for it,
        # still reports through the block it prints. It is reached only when
        # the child wrote no sidecar.
        for ($i = 0; $i -lt $capturedLines.Count; $i++) {
            if ($startIdx -lt 0 -and $capturedLines[$i] -match 'FAILURES \(\d+\) -- ') {
                $startIdx = if ($i -gt 0 -and $capturedLines[$i-1] -match '^={5,}$') { $i - 1 } else { $i }
            }
            if ($capturedLines[$i] -match 'END OF FAILURES \(\d+\)') {
                $endIdx = if (($i + 1) -lt $capturedLines.Count -and $capturedLines[$i+1] -match '^={5,}$') { $i + 1 } else { $i }
                break
            }
        }
        Write-Warning ""
        Write-Warning "========"
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_ded33b7598df336a' -Arguments @{ callerName = "$CallerName"; gateExit = "$gateExit" })
        Write-Warning "========"
        if ($sidecar -and $sidecar.failures) {
            # Rendered from the child's own data. What the operator reads is
            # the same information the block carried, and what this function
            # RETURNS no longer depends on a sentence surviving unchanged.
            Write-Information "" -InformationAction Continue
            $n = 0
            $total = @($sidecar.failures).Count
            foreach ($f in @($sidecar.failures)) {
                $n++
                foreach ($line in @(
                        ("  [{0}/{1}] in section: {2}" -f $n, $total, $f.section),
                        ("        {0}" -f $f.message))) {
                    Write-Information $line -InformationAction Continue
                    [void]$failureLines.Add($line)
                }
                if ($f.fullPath) {
                    $line = "        File: $($f.fullPath)"
                    Write-Information $line -InformationAction Continue
                    [void]$failureLines.Add($line)
                }
                foreach ($w in @($f.warnings)) {
                    $line = "          [WARN] $w"
                    Write-Information $line -InformationAction Continue
                    [void]$failureLines.Add($line)
                }
            }
        } elseif ($startIdx -ge 0) {
            # If the closing footer was missed (truncated output, child
            # crash mid-print), surface from the header to the end of
            # capture rather than swallowing the partial block.
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_e24a590278d5fe10' -FormatValues ($script:LegacyFailureBlockRemovalRelease, $script:LegacyFailureBlockRemovalDate) -FormatBindings @{ legacyFailureBlockRemovalRelease = '0'; legacyFailureBlockRemovalDate = '1' })
            $blockEnd = if ($endIdx -gt $startIdx) { $endIdx } else { $capturedLines.Count - 1 }
            Write-Information "" -InformationAction Continue
            for ($i = $startIdx; $i -le $blockEnd; $i++) {
                Write-Information $capturedLines[$i] -InformationAction Continue
                [void]$failureLines.Add($capturedLines[$i])
            }
        } else {
            # Test-RunnerConfig exited non-zero without producing a FAILURES
            # block (e.g. a crash before Exit-WithSummary). Surface the
            # last few captured lines so the operator has a starting
            # point instead of an opaque "gate failed".
            $tail = $capturedLines | Select-Object -Last 20
            if ($tail.Count -gt 0) {
                Write-Information "" -InformationAction Continue
                $tailHeader = "Test-RunnerConfig did not emit a FAILURES block. Last $($tail.Count) lines of its output:"
                Write-Information $tailHeader -InformationAction Continue
                [void]$failureLines.Add($tailHeader)
                foreach ($t in $tail) {
                    Write-Information $t -InformationAction Continue
                    [void]$failureLines.Add($t)
                }
            }
        }
        Write-Warning ""
        Write-Warning "========"
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_4ebb5d5bd4b1c67b')
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_e34abeb2a0f88379')
        Write-Warning "========"
        return @{ passed = $false; exitCode = $gateExit; skipped = $false; lines = $capturedLines.ToArray(); failureLines = $failureLines.ToArray(); warningLines = $warningLines; structuredResult = $sidecar; startedAtUtc = $startedAtUtc }
    }
    # Silent on success -- the cycle/sequence flow that follows is the
    # operator's signal that the gate cleared. A "gate PASSED" line here
    # would just be noise stacked above the rest of the entry-point banner.
    # The transcript still goes back to the caller, which can file it somewhere
    # a reader will find it later without spending a line of console now.
    return @{ passed = $true; exitCode = 0; skipped = $false; lines = $capturedLines.ToArray(); failureLines = @(); warningLines = $warningLines; structuredResult = $sidecar; startedAtUtc = $startedAtUtc }
}

function Invoke-ProjectStorageGate {
    <#
    .SYNOPSIS
        Check the synchronized project's storage policy before cycle accounting starts.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$HostPlatform,
        [switch]$Skip
    )
    $gate = @{
        passed = $true; exitCode = 0; skipped = [bool]$Skip
        lines = @(); failureLines = @(); structuredResult = $null
        startedAtUtc = [DateTime]::UtcNow.ToString('o')
    }
    if ($Skip) { return $gate }
    if (-not (Get-Command Test-ProjectHostStorage -ErrorAction SilentlyContinue)) {
        Import-Module (Join-Path $PSScriptRoot 'Test.ConfigValidator.psm1') -DisableNameChecking
    }
    $storage = Test-ProjectHostStorage -ProjectRoot (Join-Path $RepoRoot 'data/work/project') -HostPlatform $HostPlatform -RepoRoot $RepoRoot
    $gate.structuredResult = @{ storageAdmission = $storage }
    if ($storage.status -eq 'not-applicable') { return $gate }
    $message = "$($storage.reason) [$($storage.path)]"
    $gate.lines = @($message)
    if (-not $storage.allowed) {
        $gate.passed = $false
        $gate.exitCode = 78
        $gate.failureLines = @($message)
    }
    return $gate
}

# --- REGION: Configuration gate artifacts
function Write-PreCycleConfigReport {
    <#
    .SYNOPSIS
        Persist the gate transcript and structured verdict for one runner attempt.
    .DESCRIPTION
        Attempt folders outlive retries; the latest pointer is published only after
        both artifacts are written. Retention bounds repeated invalid-config retries.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$RuntimeDir,
        [Parameter(Mandatory)][hashtable]$Gate,
        [string]$AttemptGeneration = '',
        [string]$FrameworkCommitSha = '',
        [switch]$PreservePrevious,
        [ValidateRange(1, 1000)][int]$MaxAttempts = 20
    )
    if (-not $PSCmdlet.ShouldProcess($RuntimeDir, 'Persist configuration gate evidence')) { return @{} }
    if (-not $AttemptGeneration) { $AttemptGeneration = [Guid]::NewGuid().ToString('n') }
    $relativeDir = Initialize-RunnerAttemptDirectory -RuntimeDir $RuntimeDir -AttemptGeneration $AttemptGeneration -Confirm:$false
    $transcriptPath = $relativeDir + '/config-gate.log'
    $recordPath = $relativeDir + '/config-gate.json'
    $record = [ordered]@{
        schemaVersion = 1
        attemptGeneration = $AttemptGeneration
        startedAtUtc = [string]$Gate.startedAtUtc
        finishedAtUtc = [DateTime]::UtcNow.ToString('o')
        frameworkCommitSha = $FrameworkCommitSha
        elapsedSeconds = [math]::Max(0, [math]::Round(([DateTime]::UtcNow - [datetime]::Parse([string]$Gate.startedAtUtc, [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()).TotalSeconds, 3))
        passed = [bool]$Gate.passed
        skipped = [bool]$Gate.skipped
        exitCode = [int]$Gate.exitCode
        failureClass = if ($Gate.passed) { '' } else { 'config_gate_failed' }
        description = if ($Gate.passed) { '' } else { @($Gate.failureLines) -join "`n" }
        failureLines = @($Gate.failureLines)
        structuredResult = $Gate.structuredResult
        recordPath = $recordPath
        transcriptPath = $transcriptPath
    }
    foreach ($artifact in @($transcriptPath, $recordPath)) {
        $item = Get-Item -LiteralPath (Join-Path $RuntimeDir $artifact) -Force -ErrorAction SilentlyContinue
        if ($item -and ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
            throw "Configuration gate artifact is not a regular file: $artifact"
        }
    }
    $transcriptLines = [string[]]@($Gate.lines)
    if ($PreservePrevious -and (Test-Path -LiteralPath (Join-Path $RuntimeDir $recordPath) -PathType Leaf)) {
        # The post-sync check belongs to the same attempt as the initial gate.
        # Keep that gate's evidence while the latest pointer names the new verdict.
        try {
            $previous = [IO.File]::ReadAllText((Join-Path $RuntimeDir $recordPath)) | ConvertFrom-Json -AsHashtable -ErrorAction Stop
            if ($previous -is [System.Collections.IDictionary] -and $previous.attemptGeneration -ceq $AttemptGeneration) {
                $record.priorConfigGate = if ($previous.priorConfigGate) { $previous.priorConfigGate } else { $previous }
                if (Test-Path -LiteralPath (Join-Path $RuntimeDir $transcriptPath) -PathType Leaf) {
                    $transcriptLines = [IO.File]::ReadAllLines((Join-Path $RuntimeDir $transcriptPath)) + $transcriptLines
                }
            }
        } catch { Write-Verbose "Prior configuration gate evidence could not be retained: $($_.Exception.Message)" }
    }
    [IO.File]::WriteAllLines((Join-Path $RuntimeDir $transcriptPath), $transcriptLines, [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText((Join-Path $RuntimeDir $recordPath), ($record | ConvertTo-Json -Depth 32), [Text.UTF8Encoding]::new($false))
    if (-not (Get-Command Write-YurunaStateFileJson -ErrorAction SilentlyContinue)) {
        Import-Module (Join-Path $PSScriptRoot 'Test.StateFile.psm1') -DisableNameChecking
    }
    $pointerSaved = Write-YurunaStateFileJson -Path (Join-Path $RuntimeDir 'runner.configGate.json') -InputObject $record -Depth 32 -Confirm:$false
    if (-not $pointerSaved) { throw 'Configuration gate latest verdict could not be saved.' }
    if ($Gate.passed) {
        $statusPath = Join-Path $RuntimeDir 'status.json'
        if (Test-Path -LiteralPath $statusPath -PathType Leaf) {
            # A whole-document read-modify-write under the shared status-file
            # lock (Test.Status), the lock the host service's pause routes and
            # the start-cycle worker hold: a stamp from either side between this
            # read and this write would otherwise be lost.
            if (-not (Get-Command Enter-StatusLock -ErrorAction SilentlyContinue)) {
                Import-Module (Join-Path $PSScriptRoot 'Test.Status.psm1') -DisableNameChecking
            }
            $lock = Enter-StatusLock -Path $statusPath
            try {
                $status = Get-Content -Raw -LiteralPath $statusPath -ErrorAction Stop | ConvertFrom-Json -AsHashtable
                if ($status -is [System.Collections.IDictionary] -and $status['runnerFault']) {
                    $status['runnerFault'] = $null
                    $status['runnerState'] = 'in-cycle'
                    $status['runnerStateReason'] = ''
                    $status['runnerStateSinceUtc'] = [DateTime]::UtcNow.ToString('o')
                    $status['runnerStalledPhase'] = ''
                    $null = Write-YurunaStateFileJson -Path $statusPath -InputObject $status -Depth 32 -Confirm:$false
                }
            } catch { Write-Verbose "Configuration gate: could not clear prior runner fault: $($_.Exception.Message)" }
            finally { Exit-StatusLock -Lock $lock }
        }
    }
    Update-RunnerAttemptHistory -RuntimeDir $RuntimeDir -MaxAttempts $MaxAttempts -Confirm:$false
    return @{ recordPath = $recordPath; transcriptPath = $transcriptPath; attemptGeneration = $AttemptGeneration }
}

Export-ModuleMember -Function Invoke-PreCycleConfigCheck, Invoke-ProjectStorageGate, Write-PreCycleConfigReport
