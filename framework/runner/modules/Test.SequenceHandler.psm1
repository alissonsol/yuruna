<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4232820e-f96a-47ea-863b-f94b73f9c76f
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

# Built-in verb Handler script blocks for the sequence engine.
# Sequence-engine layering (registry / handler catalog / driver) and
# the retry/recoverFromSnapshot split: https://yuruna.link/42d38664

# Test.HostIO carries the Invoke-HostIOAction primitive that the
# Send-VMKey / Send-VMText / Send-VMClick dispatchers in Invoke-Sequence
# delegate to; Test.Action provides Register-SequenceAction
# itself. Both come in -Global so the registrations below are visible
# to the engine without Invoke-Sequence having to re-import this
# module's internals.
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Configuration.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Test.Action.psm1') -Force -DisableNameChecking -Global

# Bind the shared, cross-module sequence failure-state. sshWaitReady writes
# the installer-failure-pattern signal here; the engine (Invoke-Sequence)
# reads it from the SAME $global:-anchored store. Writing to a per-module
# $script: slot instead would leave the engine reading $null and mis-classify
# an installer crash as a plain timeout. See Test.SequenceFailureState.psm1.
Import-Module (Join-Path $PSScriptRoot 'Test.SequenceFailureState.psm1') -Force -Global
$script:Fail = Get-SequenceFailureState

# The guest wrapper and the installers show the same nonzero script exit marker.
# The fetchAndExecute action uses the exit marker as the FailurePattern for
# Wait-ForText. The host can then find the failure at the next OCR interval.
# Test.NonzeroExitSentinel compares this constant with the Bash output.
$script:NonzeroScriptExitSentinel = 'NONZERO SCRIPT EXIT:'

# See https://yuruna.link/4213a0b3-0156
$script:PayloadUnavailableReason = @(
    '(no fetch source)',
    '(fetch failed, wget exit ',
    '(could not create temp file)'
)

function Test-GuestPayloadUnavailable {
    <#
    .SYNOPSIS
        Did the guest report that no source served the script, so nothing ran?
    .OUTPUTS
        [bool] true only for a wrapper failure that never reached the payload.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][string]$Output)
    if ([string]::IsNullOrEmpty($Output)) { return $false }
    if ($Output -notmatch [regex]::Escape($script:NonzeroScriptExitSentinel)) { return $false }
    foreach ($reason in $script:PayloadUnavailableReason) {
        if ($Output.Contains($reason)) { return $true }
    }
    return $false
}

function Get-GuestDeployResult {
    <#
    .SYNOPSIS
        The deploy result a guest entry point reported on its last
        YURUNA_RESULT line, when it names a canonical failure class.
    .DESCRIPTION
        Complete-YurunaRun ends a failed deploy with that line: the manifest
        and its canonicalFailureClass. A verb that ran the entry point over ssh
        files the failure under that class instead of its registered
        script_error. The class is used only when it is a canonical value other
        than unknown; anything else is no result.
    .OUTPUTS
        [hashtable] failureClass, deployFailureClass, errorMessage; or $null.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowNull()][string]$Output)
    if ([string]::IsNullOrEmpty($Output)) { return $null }
    $found = [regex]::Matches($Output, '(?m)^YURUNA_RESULT (\{.*\})\r?$')
    if ($found.Count -lt 1) { return $null }
    try { $record = $found[$found.Count - 1].Groups[1].Value | ConvertFrom-Json -AsHashtable -ErrorAction Stop } catch { return $null }
    if ($record -isnot [System.Collections.IDictionary]) { return $null }
    $class = [string]$record['canonicalFailureClass']
    if ($class -ceq 'unknown' -or $class -cnotin @(Get-FailureClassEnum)) { return $null }
    return @{ failureClass = $class; deployFailureClass = [string]$record['failureClass']; errorMessage = [string]$record['errorMessage'] }
}

function Set-StepEffectNoneProven {
    <#
    .SYNOPSIS
        Record that the running step provably did nothing to the guest, and how
        the handler knows.
    .DESCRIPTION
        Only a handler holding evidence calls this: an ssh session that never
        opened (address-unresolved) or a fetch wrapper that reported no source
        served its script (no-source-served). The record builder reads the
        proof only for the step that published it, so an inner step's proof
        never vouches for the wrapper that ran it, and warm resume replays such
        a step where it failed. A typed command the console never took is not
        on the list: its shell may still hold the open input, so nothing ran
        but the console is not where the step left it.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Writes one slot of the in-memory failure state; nothing outside the process changes.')]
    param(
        [Parameter(Mandatory)][hashtable]$Context,
        [Parameter(Mandatory)][ValidateSet('address-unresolved', 'no-source-served')][string]$Source
    )
    $script:Fail.StepEffect = [ordered]@{ effect = 'none-proven'; source = $Source; stepInvocationId = [string]$Context.StepInvocationId }
}

function Set-StepGuestChange {
    <#
    .SYNOPSIS
        Record that the running step of an 'observe' verb changed the guest
        ('applied'), or may have ('uncertain').
    .DESCRIPTION
        The replay class of a verb says what replaying it may do, and a
        session operation derives its effect from that class. A verb that
        stays 'observe' so that replaying it in place repairs the guest still
        changes the guest when it does that repair, and this is how its
        handler says so. 'applied' is never lowered to 'uncertain' within a
        step.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Writes one slot of the in-memory failure state; nothing outside the process changes.')]
    param(
        [Parameter(Mandatory)][hashtable]$Context,
        [Parameter(Mandatory)][ValidateSet('applied', 'uncertain')][string]$Effect
    )
    if ($script:Fail.StepGuestChange -isnot [System.Collections.IDictionary]) { $script:Fail.StepGuestChange = [ordered]@{} }
    $key = [string][int]$Context.StepNum
    if ([string]$script:Fail.StepGuestChange[$key] -ceq 'applied') { return }
    $script:Fail.StepGuestChange[$key] = $Effect
}

# See https://yuruna.link/4220a755-005e
# apt's own wording for an index that disagrees with its InRelease. Through the
# caching proxy it names a cached pair the origin never published together.
$script:AptIndexMismatchPattern = 'E: Failed to fetch (?<url>\S+)\s+(?:File has unexpected size \((?<received>\d+) != (?<expected>\d+)\)\. Mirror sync in progress\?|(?<hash>Hash Sum mismatch))(?:\s*\[IP: (?<ip>[^\s\]]+) (?<port>\d+)\])?'

function Get-GuestAptIndexMismatch {
    <#
    .SYNOPSIS
        The last apt index in the guest output that disagreed with its InRelease, or $null.
    .DESCRIPTION
        Reads the apt error line and what apt_retry reported about the caching
        proxy's copy of that index: its headers and whether the purge was taken.
    .OUTPUTS
        [System.Collections.Specialized.OrderedDictionary] or $null.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([AllowNull()][string]$Output)
    if ([string]::IsNullOrEmpty($Output)) { return $null }
    $found = [regex]::Matches($Output, $script:AptIndexMismatchPattern)
    if ($found.Count -eq 0) { return $null }
    $last = $found[$found.Count - 1]
    $url = $last.Groups['url'].Value
    $server = if ($last.Groups['ip'].Success) { "$($last.Groups['ip'].Value):$($last.Groups['port'].Value)" } else { '' }
    $released = [regex]::Matches($Output, 'Release file created at: ([^\r\n]+)')
    $copy = [regex]::Matches($Output, 'apt_retry: proxy copy of ' + [regex]::Escape($url) + ': ([^\r\n]*)')
    $purge = [regex]::Matches($Output, 'apt_retry: asked the caching proxy to PURGE ' + [regex]::Escape($url) + ': HTTP (\d{3})')
    return [ordered]@{
        kind               = if ($last.Groups['hash'].Success) { 'hash-sum-mismatch' } else { 'unexpected-size' }
        url                = $url
        receivedBytes      = if ($last.Groups['received'].Success) { [long]$last.Groups['received'].Value } else { $null }
        expectedBytes      = if ($last.Groups['expected'].Success) { [long]$last.Groups['expected'].Value } else { $null }
        server             = $server
        releaseFileCreated = if ($released.Count -gt 0) { $released[$released.Count - 1].Groups[1].Value.Trim() } else { '' }
        occurrences        = $found.Count
        proxyCopy          = if ($copy.Count -gt 0) { $copy[$copy.Count - 1].Groups[1].Value.Trim() } else { '' }
        proxyPurgeStatus   = if ($purge.Count -gt 0) { [int]$purge[$purge.Count - 1].Groups[1].Value } else { $null }
    }
}

# See https://yuruna.link/4220a755-0006
function Get-GuestAptUpdateStall {
    <#
    .SYNOPSIS
        The killed attempts of an apt-get update that then failed, or $null.
    .DESCRIPTION
        The framework bounds only apt-get update, so a killed attempt is an index
        fetch that never ended. apt_retry prints nothing when an attempt
        succeeds, so a kill is read as the failure's cause only when it hit the
        call's last attempt or apt_retry's own closing line for the update
        follows it. From guest output read as bytes, apt's progress lines say
        which InRelease files the last killed attempt still waited on (last line
        Ign) and which had failed (Err), and the server apt named for a failure.
        That server is the caching proxy when the fetch went through it, so the
        reading alone cannot tell a stalled origin from a stalled proxy.
        The guest log can carry every line twice, from two writers about a second
        apart, so each attempt counts once, closes at its first stall line, and a
        line between that and the next attempt's banner is a late copy.
        -FromOcr reads console text instead and takes only the stall lines: two
        OCR engines' copies of one frame can share the text, and a damaged host
        name would read as another source. OCR drops the underscore and spaces
        and reads y as g or u, and the console wraps a long line mid-word, so
        the words are matched loosely across line breaks; the numbers must still
        read as ASCII digits, the only digits an [int] cast accepts. OCR text
        holds neither apt_retry's banners nor its closing lines, so there only a
        kill of the last attempt counts.
    .OUTPUTS
        [System.Collections.Specialized.OrderedDictionary] or $null.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [AllowNull()][string]$Output,
        [switch]$FromOcr
    )
    if ([string]::IsNullOrEmpty($Output)) { return $null }
    $stallPattern = '(?i)apt[_ ]?retr[ygu]:\s*atte[mn]pt\.?\s*(?<attempt>[0-9]{1,6})\s*/\s*(?<max>[0-9]{1,6})\s*stalled[;:,.]?\s*ki[l1I]{2}ed\s*b[ygu]\s*the\s*(?<bound>[0-9]{1,6})\s*s\s*per-?\s*atte[mn]pt\.?\s*bo[uv]nd\s*\(\s*rc\s*[=:]\s*(?<rc>[0-9]{1,6})\s*\)'
    $stalled = [System.Collections.Generic.List[int]]::new()
    $started = [System.Collections.Generic.HashSet[int]]::new()
    $current = [ordered]@{}
    $final = [ordered]@{}
    $open = $true
    $last = $null
    $server = ''
    $ended = $false
    $lines = if ($FromOcr) { @($Output -replace '\r?\n', '') } else { $Output -split "`r?`n" }
    foreach ($raw in $lines) {
        $line = $raw -replace '^\s*\[\s*\d+(?:\.\d+)?\]\s?', ''
        $stalls = [regex]::Matches($line, $stallPattern)
        if ($stalls.Count -gt 0) {
            foreach ($stall in $stalls) {
                if ($stalled.Contains([int]$stall.Groups['attempt'].Value)) { continue }
                $stalled.Add([int]$stall.Groups['attempt'].Value)
                $last = $stall
                $final = $current
                $open = $false
                $ended = $false
            }
            continue
        }
        if ($FromOcr) { continue }
        # The line must name the update: apt_retry also wraps the package
        # transactions that run after it, and their own closing lines say
        # nothing about how the update ended.
        if ($line -match '^!! apt_retry: (?:all \d{1,6} attempts exhausted|the \d{1,6}s retry window closed after \d{1,6} attempt\(s\)) for: .*\bapt(?:-get)? update\b') {
            $ended = $true
            continue
        }
        if ($line -match '^>> apt_retry: attempt ([0-9]{1,6})/[0-9]+ for:') {
            if ($started.Add([int]$Matches[1])) { $current = [ordered]@{}; $open = $true }
            continue
        }
        if (-not $open) { continue }
        if ($line -match '^(Hit|Get|Ign|Err):\d+\s+[a-z][a-z0-9+.-]*://(?:[^/@\s]*@)?(\S+)\s+(?:(\S+)\s+)?InRelease\b') {
            $current["$($Matches[2]) $($Matches[3])".TrimEnd()] = $Matches[1]
        } elseif ($line -match '\[IP:\s*([^\s\]]+)\s+(\d+)\]') {
            $server = "$($Matches[1]):$($Matches[2])"
        }
    }
    if ($stalled.Count -eq 0) { return $null }
    # A later attempt that succeeded prints nothing, so after a kill before the
    # call's last attempt only apt_retry's closing line shows the update failed.
    if ([int]$last.Groups['attempt'].Value -lt [int]$last.Groups['max'].Value -and -not $ended) { return $null }
    [string[]]$pending = @($final.Keys | Where-Object { $final[$_] -eq 'Ign' })
    [string[]]$failed = @($final.Keys | Where-Object { $final[$_] -eq 'Err' })
    $attempts = [int[]]@($stalled | Sort-Object)
    $summary = "attempt $($attempts -join ',') of $($last.Groups['max'].Value) killed at $($last.Groups['bound'].Value)s (rc=$($last.Groups['rc'].Value))"
    if ($server) { $summary += " via $server" }
    if ($pending.Count -gt 0) { $summary += "; pending $($pending -join ', ')" }
    if ($failed.Count -gt 0) { $summary += "; failed $($failed -join ', ')" }
    return [ordered]@{
        stalledAttempts = $attempts
        maxAttempts     = [int]$last.Groups['max'].Value
        boundSeconds    = [int]$last.Groups['bound'].Value
        rc              = [int]$last.Groups['rc'].Value
        server          = $server
        pendingSources  = $pending
        failedSources   = $failed
        summary         = $summary
    }
}

# See https://yuruna.link/4213a0b3-0157
$script:ShellRejectedCommandPattern = @(
    'command not found',
    'No such file or directory',
    'syntax error near unexpected token',
    'syntax error: unexpected end of file'
)

# How long after Enter the shell's refusal is still the only plausible source
# of those strings. bash answers a command line it cannot resolve immediately;
# this is sized to cover a handful of OCR polls rather than to bound the
# shell, so a frame lost to a capture glitch still leaves later frames inside
# the window. Beyond it the fetched script owns the console and the same
# strings become its ordinary output.
$script:ShellRejectionWindowSeconds = 20

# --- REGION: https://yuruna.link/428e4df6-0014
# Complete command length above which GUI fetches use verified staging.
# Include metadata, shell quoting, and assignment terminators
# in this budget; see the linked sequence authoring guidance.
$script:FetchExecuteTypedCharWarn = 400

# How far apart a GUI fetch asks the guest whether its guard ran. Three answers
# this far apart span several seconds after the guard's Enter, far longer than
# bash takes to read a line whose characters it has already echoed.
$script:GuiFetchSubmissionProbeSeconds = 3

function Get-NonzeroScriptExitSentinel {
    <#
    .SYNOPSIS
        Get the exit marker that fetchAndExecute uses to identify a failure
        in framework/automation/fetch-and-execute.sh.
    #>
    [OutputType([string])]
    param()
    return $script:NonzeroScriptExitSentinel
}

# OCR-tolerant matching: sshWaitReady's slow path scans the console for
# installer-failure patterns via Test-CombinedOcrMatch. It lives in
# Test.OcrMatch and is imported -Global here so
# the handler scope resolves it instead of an unexported engine function.
Import-Module (Join-Path $PSScriptRoot 'Test.OcrMatch.psm1') -Force -Global

# retry backs off between attempts via Get-PollDelayMs (jittered, capped). It
# lives in Test.Backoff; import it -Global so the retry Handler below resolves
# it by bare name. Test.Backoff is stateless, so a -Force reimport wipes nothing.
Import-Module (Join-Path $PSScriptRoot 'Test.Backoff.psm1') -Force -Global

# fetchAndExecute tells the guest which GitHub repo + commit to fall back to when
# the host service is unreachable. Get-YurunaGitHubSource answers that from
# the same place the New-YurunaVM seed does, so the typed and the baked coordinates can
# never name different repositories.
Import-Module (Join-Path -Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))) -ChildPath 'framework/automation' -AdditionalChildPath 'Yuruna.GitHubSource.psm1') -Force -Global

# --- REGION: Helpers shared by the pattern-bearing verbs
# (waitForText, waitForAndEnter, passwdPrompt). Kept private to this module --
# the engine never calls them.

function Resolve-CharacterDelayMs {
    <#
    .SYNOPSIS
        Select an explicit per-step delay, including zero, or the context default.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'Ms specifies the unit of one duration.')]
    [OutputType([int])]
    param([Parameter(Mandatory)][hashtable]$Context)
    if ($null -ne $Context.Step.charDelayMs) { return [int]$Context.Step.charDelayMs }
    return [int]$Context.DefaultCharDelayMs
}

function Expand-SequencePatternList {
    <#
    .SYNOPSIS
        Expands a scalar or collection into a stable nonempty pattern array.
    .PARAMETER Raw
        The unexpanded pattern value or collection.
    .PARAMETER Vars
        Variables for the current sequence step.
    .PARAMETER ExpandVariable
        The sequence variable expansion callback.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
    param($Raw, [Parameter(Mandatory)]$Vars, [Parameter(Mandatory)][scriptblock]$ExpandVariable)
    $patterns = [Collections.Generic.List[string]]::new()
    foreach ($item in @($Raw)) {
        $expanded = [string](& $ExpandVariable $item $Vars)
        if (-not [string]::IsNullOrWhiteSpace($expanded)) { $patterns.Add($expanded) }
    }
    return ,([string[]]$patterns.ToArray())
}

function Format-SequencePatternLabel {
    # Shared helper for the four pattern-bearing actions (waitForText,
    # waitForAndEnter, passwdPrompt). $Step's `pattern` may be a single
    # string or an array; arrays render as "' | '"-joined for the
    # human-readable label.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)]$Step, [Parameter(Mandatory)]$Vars, [Parameter(Mandatory)]$ExpandVariable)
    return ((Expand-SequencePatternList -Raw $Step.pattern -Vars $Vars -ExpandVariable $ExpandVariable) -join "' | '")
}

function Resolve-WaitForTextStepParam {
    # Returns @{ patterns; failurePatterns; timeout; poll; fresh; tailLines;
    # sinceStepStart; noSegmentMatch } from a $Context. Used by waitForText /
    # waitForTextWithNudge / waitForAndEnter / passwdPrompt Handlers so the
    # pattern-bearing verbs share one expansion path.
    [CmdletBinding()][OutputType([hashtable])]
    param([Parameter(Mandatory)][hashtable]$Context, [switch]$DefaultNoSegmentMatch)
    $step = $Context.Step
    $raw = $step.pattern
    [string[]]$patterns = Expand-SequencePatternList -Raw $raw -Vars $Context.Vars -ExpandVariable $Context.ExpandVariable
    $rawF = $step.failurePatterns
    [string[]]$fp = @()
    if ($null -ne $rawF) {
        $fp = Expand-SequencePatternList -Raw $rawF -Vars $Context.Vars -ExpandVariable $Context.ExpandVariable
    }
    @{
        patterns        = $patterns
        failurePatterns = $fp
        timeout         = $step.timeoutSeconds ? [int]$step.timeoutSeconds : $Context.DefaultTimeoutSeconds
        poll            = $step.pollSeconds    ? [int]$step.pollSeconds    : $Context.DefaultPollSeconds
        fresh           = $step.freshMatch -eq $true
        tailLines       = $step.freshMatchTailLines ? [int]$step.freshMatchTailLines : 12
        # Credentials require a prompt whose words occur together. Other waits
        # can opt in without changing callers that rely on reordered OCR text.
        noSegmentMatch  = $null -ne $step.noSegmentMatch ? [bool]$step.noSegmentMatch : [bool]$DefaultNoSegmentMatch
        # See https://yuruna.link/4213a0b3-0158
        sinceStepStart  = $step.sinceStepStart -eq $true
        # A wait that starts while the guest boots: blank captures are its
        # expected run-up, so the engine's no-text self-heal stays off for it.
        expectBlankConsole = $step.expectBlankConsole -eq $true
        # Set only on the copies of its steps that a retry block able to
        # cold-restart the guest hands down (see the retry handler). A splat,
        # so a wait without them binds neither switch and keeps their defaults.
        livelockExit    = & {
            $exit = @{}
            if ($step.endWaitOnGuestLivelock -eq $true) { $exit.EndOnGuestLivelock = $true }
            if ($step.endWaitOnDisplayStall -eq $true) { $exit.EndOnDisplayStall = $true }
            $exit
        }
    }
}

function Invoke-SequenceColdPowerCycle {
    <#
    .SYNOPSIS
        Cold-restart a running guest between safe retry attempts.
    .DESCRIPTION
        The caller owns the platform/architecture policy. This helper is
        deliberately fail-closed: a retry must not continue when the VM's
        stopped/running postconditions or its console transport are ambiguous.
        -BootInstallerMedia reselects the installer DVD while the guest is
        stopped. Once curtin has installed the bootloader, the target disk
        outranks the DVD, so restarting an install that never reached its
        late-commands would otherwise boot a partly installed guest.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][hashtable]$Context,
        [switch]$BootInstallerMedia
    )

    $result = [ordered]@{
        vmName = [string]$Context.VMName; hostPlatform = [string]$Context.HostPlatform
        phase = 'capability'; reasonCode = 'required-command-missing'; outcome = 'failed'
        requiredCommand = ''; initialState = 'unknown'; stoppedState = 'unknown'; runningState = 'unknown'
    }
    $Context.ColdPowerCycleResult = $result
    $requiredCommand = @('Get-VMState', 'Stop-YurunaVMForce', 'Start-YurunaVM', 'Restart-VMConsole')
    if ($BootInstallerMedia) { $requiredCommand += 'Set-VMInstallerMediaFirstBoot' }
    foreach ($commandName in $requiredCommand) {
        if (-not (Get-Command $commandName -ErrorAction SilentlyContinue)) { $result.requiredCommand = $commandName; return $false }
    }

    try {
        $result.phase = 'initial-state'; $result.reasonCode = 'vm-not-running'
        $result.initialState = [string](Get-VMState -VMName $Context.VMName)
        if ($result.initialState -ne 'running') { return $false }
        if (Get-Command Close-GuestWebSession -ErrorAction SilentlyContinue) { [void](Close-GuestWebSession -VMName $Context.VMName -Reason 'vm-power-cycle') }
        $result.phase = 'stop-request'; $result.reasonCode = 'force-stop-failed'
        if (-not (Stop-YurunaVMForce -VMName $Context.VMName -StopTimeoutSeconds 20 -Confirm:$false)) { return $false }
        $result.phase = 'stopped-state'; $result.reasonCode = 'stop-unconfirmed'
        $result.stoppedState = [string](Get-VMState -VMName $Context.VMName)
        if ($result.stoppedState -ne 'stopped') { return $false }
        $result.phase = 'installer-media'; $result.reasonCode = 'installer-media-selection-failed'
        if ($BootInstallerMedia -and -not (Set-VMInstallerMediaFirstBoot -VMName $Context.VMName -Confirm:$false)) { return $false }

        $result.phase = 'start-request'; $result.reasonCode = 'start-failed'
        $startResult = Start-YurunaVM -VMName $Context.VMName -Confirm:$false
        $startRecord = @($startResult) | Where-Object { $_ -is [System.Collections.IDictionary] } | Select-Object -Last 1
        if (-not $startRecord -or $startRecord.success -isnot [bool] -or -not $startRecord.success) { return $false }
        $result.phase = 'running-state'; $result.reasonCode = 'start-unconfirmed'
        $result.runningState = [string](Get-VMState -VMName $Context.VMName)
        if ($result.runningState -ne 'running') { return $false }

        # Refresh the provider console transport after a new boot; fail if the
        # provider cannot acknowledge the refresh.
        $result.phase = 'console'; $result.reasonCode = 'console-reconnect-failed'
        if (-not (Restart-VMConsole -VMName $Context.VMName -Confirm:$false)) { return $false }
        if (Get-Command Repair-ScreenshotRing -ErrorAction SilentlyContinue) {
            [void](Repair-ScreenshotRing -VMName $Context.VMName -Confirm:$false)
        }
        $result.phase = 'complete'; $result.reasonCode = ''; $result.outcome = 'succeeded'
        return $true
    } catch {
        if (($_.Exception.Data -and $_.Exception.Data['YurunaCycleRestart']) -or
            $_.Exception.Message -like 'YurunaCycleRestart:*') { throw }
        $result.reasonCode = 'lifecycle-exception'
        $result.exceptionType = $_.Exception.GetType().Name
        Write-Verbose "cold-power-cycle-failed vmName=$($Context.VMName) phase=$($result.phase) exceptionType=$($result.exceptionType)"
        return $false
    }
}

function Invoke-Arm64HyperVColdPowerCycle {
    # Retain the legacy helper while sharing the provider-neutral lifecycle checks.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][hashtable]$Context, [switch]$BootInstallerMedia)
    return Invoke-SequenceColdPowerCycle -Context $Context -BootInstallerMedia:$BootInstallerMedia
}

function Test-SequenceColdPowerCyclePolicy {
    <# .SYNOPSIS
        Restrict cold recovery to first login and its uncommitted password prompts.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Step)
    $steps = @($Step.steps)
    if (@($steps | Where-Object action -EQ 'passwdPrompt').Count) {
        # PAM commits the password only after the final confirming entry. A
        # stalled wait before that entry can replay this exact flow from login;
        # a later action or any failure while typing cannot use this recovery.
        if ($steps.Count -lt 6) { return $false }
        $passwordSteps = @($steps[-5..-1])
        if (@($passwordSteps | Where-Object action -NE 'passwdPrompt').Count -or
            @($passwordSteps[0].pattern).Count -ne 1 -or [string]$passwordSteps[0].pattern -notmatch '\blogin:\s*$' -or
            [string]$passwordSteps[1].pattern -cne 'Password:' -or
            (@($passwordSteps[2].pattern) -join '|') -cne 'Current password|urrent password:' -or
            [string]$passwordSteps[3].pattern -cne 'New password' -or
            (@($passwordSteps[4].pattern) -join '|') -cne 'Retype new password|etype new password:' -or
            [string]::IsNullOrEmpty([string]$passwordSteps[0].text) -or
            [string]::IsNullOrEmpty([string]$passwordSteps[1].text) -or
            [string]::IsNullOrEmpty([string]$passwordSteps[3].text) -or
            [string]$passwordSteps[1].text -cne [string]$passwordSteps[2].text -or
            [string]$passwordSteps[3].text -cne [string]$passwordSteps[4].text) { return $false }
        $steps = @($steps[0..($steps.Count - 6)])
    }
    if ($steps.Count -eq 0 -or [string]$steps[-1].action -ne 'waitForTextWithNudge') { return $false }
    $loginWaits = 0
    foreach ($item in $steps) {
        if ($item.sensitive) { return $false }
        switch ([string]$item.action) {
            'pressKey' { if ([string]$item.name -cne 'Enter') { return $false } }
            'waitForSeconds' { if ([double]$item.seconds -lt 0 -or [double]$item.seconds -gt 60) { return $false } }
            'waitForTextWithNudge' {
                $loginWaits++
                if (@($item.pattern).Count -ne 1 -or [string]$item.pattern -notmatch '\blogin:\s*$' -or
                    [string]$item.nudgeKey -cne 'Enter' -or [int]$item.nudgeIntervalSeconds -lt 1) { return $false }
            }
            default { return $false }
        }
    }
    if ($loginWaits -ne 1) { return $false }
    foreach ($item in @($Step.stepsAfterVMRestart | Where-Object { $_ })) {
        if ($item.sensitive) { return $false }
        if ([string]$item.action -eq 'waitForSeconds') {
            if ([double]$item.seconds -lt 0 -or [double]$item.seconds -gt 60) { return $false }
            continue
        }
        if ([string]$item.action -ne 'waitForAndEnter' -or [string]$item.text -cne 'yes' -or -not $item.noSegmentMatch -or
            @($item.pattern) -cnotcontains 'Continue with autoinstall?') { return $false }
        $loginPatterns = @($item.pattern | Where-Object { $_ -match '\blogin:\s*$' })
        if (@($item.pattern).Count -ne 4 -or $loginPatterns.Count -ne 1) { return $false }
        foreach ($stage in @('subiquity/Install/install/configure_apt', 'subiquity/Install/install/curtin_install')) {
            if (@($item.pattern) -cnotcontains $stage -or @($item.blindSkipPattern) -cnotcontains $stage) { return $false }
        }
        if (@($item.blindSkipPattern) -cnotcontains 'Bahasa Indonesia') { return $false }
        foreach ($pattern in @($item.pattern)) {
            if ($pattern -ceq 'Continue with autoinstall?') { continue }
            if ($pattern -notmatch '\blogin:\s*$' -and $pattern -cnotin @('subiquity/Install/install/configure_apt', 'subiquity/Install/install/curtin_install')) { return $false }
            if (@($item.skipInputPattern) -cnotcontains $pattern) { return $false }
        }
        foreach ($pattern in @($item.skipInputPattern)) {
            if (@($item.pattern) -cnotcontains $pattern -or $pattern -ceq 'Continue with autoinstall?') { return $false }
        }
    }
    return $true
}

function Test-Arm64HyperVColdPowerCycleMode {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowEmptyString()][string]$Mode,
        [AllowEmptyString()][string]$HostPlatform,
        [System.Runtime.InteropServices.Architecture]$Architecture = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture
    )
    return (
        $Mode -in @('arm64HyperVColdPowerCycle', 'arm64HyperVInstallerBoot') -and
        $HostPlatform -eq 'host.windows.hyper-v' -and
        $Architecture -eq [System.Runtime.InteropServices.Architecture]::Arm64
    )
}

# --- REGION: Verb registrations
# Each Register-SequenceAction binds (Name -> Handler). Handlers
# communicate with the engine via the $Context hashtable (Step, Vars,
# VMName/GuestKey/HostPlatform, per-cycle paths, engine defaults and
# callbacks). Full field table: See docs/test-sequences.md, "Handler contract".

# Send the optional Tab-navigation prefix a keyboard-input verb uses to reach the
# target field before typing: read $Context.Step.tabCount, press Tab that many times
# (300ms between presses so the guest UI keeps up), then a 500ms settle. Shared by
# waitForAndEnter and passwdPrompt so the Tab cadence cannot drift between them.
function Send-TabNavigation {
    param([Parameter(Mandatory)][hashtable]$Context)
    $tabCount = $Context.Step.tabCount ? [int]$Context.Step.tabCount : 0
    if ($tabCount -gt 0) {
        Write-Debug "      Sending $tabCount Tab(s) to reach the target element"
        for ($t = 0; $t -lt $tabCount; $t++) {
            Test.SequenceEngine\Send-VMKey -HostPlatform $Context.HostPlatform -VMName $Context.VMName -KeyName 'Tab' | Out-Null
            Start-Sleep -Milliseconds 300
        }
        Start-Sleep -Milliseconds 500
    }
}

# See https://yuruna.link/4213a0b3-0159
function Invoke-TypeDrainEnter {
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][hashtable]$Context,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][double]$DelaySeconds,
        [Parameter(Mandatory)][int]$CharDelayMs,
        [Parameter(Mandatory)][string]$Activity,
        [switch]$ShellEscape
    )
    $ok = Test.SequenceEngine\Send-VMText -HostPlatform $Context.HostPlatform -VMName $Context.VMName -Text $Text -CharDelayMs $CharDelayMs -ShellEscape:$ShellEscape
    if ($ok -eq $false) { return $false }
    $delaySecsInt = [int][math]::Ceiling($DelaySeconds)
    for ($r = $delaySecsInt; $r -gt 0; $r--) {
        $pct = [math]::Round((($delaySecsInt - $r) / [math]::Max($delaySecsInt, 1)) * 100)
        Write-ProgressTick -Activity $Activity -Status "drain ${r}s" -PercentComplete $pct
        Start-Sleep -Seconds 1
    }
    Write-ProgressTick -Activity $Activity -Completed
    Start-Sleep -Milliseconds 800
    return [bool](Test.SequenceEngine\Send-VMKey -HostPlatform $Context.HostPlatform -VMName $Context.VMName -KeyName 'Enter')
}

function Invoke-BlindAnswer {
    <#
    .SYNOPSIS
        Send a waitForAndEnter step's answer to a console its pattern could not
        be read off, when the screen says the guest is parked rather than busy.
    .DESCRIPTION
        A prompt printed once and never reprinted is a consumable: the guest goes
        on waiting for input long after the question has scrolled out of the
        visible surface, and no amount of further waiting brings it back. The
        wait that just failed cannot tell that guest from one still working, but
        its verdict can -- a parked guest prints nothing, so its console CONTENT
        stops moving while a working one keeps changing.

        Sending the answer is bounded by that evidence and by proof it landed:
        the console content moving again IS the answer being consumed. Where a
        step names `confirmPattern`, that is used instead, for guests whose next
        screen is known. Without either, the step is left to fail exactly as it
        would have.
    .OUTPUTS
        [bool] $true when the answer was sent AND confirmed; $false otherwise,
        including when the screen gave no reason to send it.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][hashtable]$Context,
        [Parameter(Mandatory)][string[]]$Patterns
    )
    $verdict = Get-LastWaitVerdict
    $patternDisplay = $Patterns -join "' | '"
    # A wait that confined its match to the console tail (freshMatch) publishes no
    # console text and no static reading, because it runs neither tracker. Those
    # are the same empty values a dead capture feed produces, and the no-text
    # message below would report a screen state nothing observed. Say which it is
    # before saying anything about the guest. Explicit $false only: a verdict
    # without the flag -- one from a caller, or from a wait that never ran -- is
    # left to the checks below rather than being refused on a missing key.
    if ($false -eq $verdict.ConsoleSignalsMeasured) {
        Write-Debug "      Blind answer skipped for '$patternDisplay': the wait confined its match to the console tail, so nothing measured the screen and there is no evidence to answer from."
        return $false
    }
    # A screen with no text is a capture problem, not a parked guest, and typing
    # at one proves nothing. Wait-ForText's own no-text self-heal owns that case.
    if (-not $verdict.ConsoleText) {
        Write-Debug "      Blind answer skipped for '$patternDisplay': no text on screen."
        return $false
    }
    # See https://yuruna.link/4213a0b3-015a
    $rawSkip = $Context.Step.blindSkipPattern
    if ($null -ne $rawSkip) {
        $skipPatterns = Expand-SequencePatternList -Raw $rawSkip -Vars $Context.Vars -ExpandVariable $Context.ExpandVariable
        foreach ($skip in $skipPatterns) {
            if (-not $skip) { continue }
            if (Test-OcrMatch -Text ([string]$verdict.ConsoleText) -Pattern $skip -NoSegmentMatch) {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_6b60cfa8b09732e1' -Arguments @{ patternDisplay = "$patternDisplay"; skip = "$skip" })
                return $false
            }
        }
    }
    # "Parked" means the content did not move for most of the window just spent.
    # A guest still printing -- an install running, a service looping -- fails
    # this and is left alone, which is what keeps the answer away from a console
    # whose reader is no longer the prompt this step was written for.
    $staticSecs = [int]$verdict.ConsoleStaticSeconds
    $elapsed    = [int]$verdict.ElapsedSeconds
    if ($staticSecs -le 0 -or ($staticSecs * 2) -lt $elapsed) {
        Write-Debug "      Blind answer skipped for '$patternDisplay': console still moving (static ${staticSecs}s of ${elapsed}s)."
        return $false
    }
    $text   = & $Context.ExpandVariable $Context.Step.text $Context.Vars
    $masked = ($Context.Step.sensitive -and -not $Context.ShowSensitive) ? '***' : $text
    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_e14f9f746130d056' -Arguments @{ patternDisplay = "$patternDisplay"; staticSecs = "${staticSecs}"; elapsed = "${elapsed}"; masked = "$masked" })
    $baselineText = [string]$verdict.ConsoleText
    Send-TabNavigation -Context $Context
    $delaySeconds = ($null -ne $Context.Step.delaySeconds) ? [double]$Context.Step.delaySeconds : 2
    $charDelay    = (Resolve-CharacterDelayMs -Context $Context)
    if (-not (Invoke-TypeDrainEnter -Context $Context -Text $text -DelaySeconds $delaySeconds -CharDelayMs $charDelay -Activity 'waitForAndEnter' -ShellEscape)) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_99bfd6c66d50c714')
        return $false
    }
    $confirmSeconds = $Context.Step.confirmSeconds ? [int]$Context.Step.confirmSeconds : 90
    $rawConfirm = $Context.Step.confirmPattern
    [string[]]$confirmPatterns = @()
    if ($null -ne $rawConfirm) {
        $confirmPatterns = Expand-SequencePatternList -Raw $rawConfirm -Vars $Context.Vars -ExpandVariable $Context.ExpandVariable
    }
    $confirmed = if ($confirmPatterns.Count -gt 0) {
        [bool](Wait-ForText -HostPlatform $Context.HostPlatform -VMName $Context.VMName -Pattern $confirmPatterns `
            -NoSegmentMatch:($Context.Step.noSegmentMatch -eq $true) `
            -TimeoutSeconds $confirmSeconds -PollSeconds ($Context.Step.pollSeconds ? [int]$Context.Step.pollSeconds : $Context.DefaultPollSeconds))
    } else {
        [bool](Wait-ForConsoleChange -HostPlatform $Context.HostPlatform -VMName $Context.VMName `
            -BaselineText $baselineText -TimeoutSeconds $confirmSeconds)
    }
    if ($confirmed) {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_e5f3311fb1c7efe3')
        return $true
    }
    # "Nothing changed" is a claim about the guest, and the confirmation can only
    # make it when it could read the console at all. A reader that came back
    # empty on every frame observed nothing, and saying the answer was wrong
    # there sends the reader of this log after the guest instead of after the
    # capture path that actually failed. Guarded because the engine that
    # publishes the verdict is imported alongside this module, not by it.
    $changeVerdict = $null
    if ($confirmPatterns.Count -eq 0 -and (Get-Command Get-LastConsoleChangeVerdict -ErrorAction SilentlyContinue)) {
        $changeVerdict = Get-LastConsoleChangeVerdict
    }
    if ($changeVerdict -and $changeVerdict.Captures -gt 0 -and -not $changeVerdict.Readable) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_55df2212959dcc27' -Arguments @{ confirmSeconds = "${confirmSeconds}" })
        return $false
    }
    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_50a7bf951f965871' -Arguments @{ confirmSeconds = "${confirmSeconds}" })
    return $false
}

Register-SequenceAction -Name 'waitForSeconds' -ReplaySafety 'observe' -HostIORequirement @() -OcrRequired $false `
    -FailureClass 'wait_timeout' -Severity 'soft' -SuggestedRecoveries @('retry_immediately') `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_30c3357c36a22f3f') `
    -Handler {
        param([hashtable]$c)
        $secs = [int]$c.Step.seconds
        Write-Debug "      Waiting $secs seconds..."
        for ($r = $secs; $r -gt 0; $r--) {
            $pct = [math]::Round((($secs - $r) / [math]::Max($secs,1)) * 100)
            Write-ProgressTick -Activity 'waitForSeconds' -Status "${r}s remaining" -PercentComplete $pct
            Start-Sleep -Seconds 1
        }
        Write-ProgressTick -Activity 'waitForSeconds' -Completed
        return $true
    }

Register-SequenceAction -Name 'pressKey' -ReplaySafety 'input' -HostIORequirement @('Send-VMKey') -OcrRequired $false `
    -FailureClass 'host_io_blocked' -Severity 'soft' -SuggestedRecoveries @('retry_immediately') `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_9adf9c3e3080cfe9') `
    -FailureLabel { param($c) "pressKey: $($c.Step.name)" } `
    -Handler {
        param([hashtable]$c)
        $keyName = $c.Step.name
        Write-Debug "      Sending key '$keyName'..."
        return [bool](Test.SequenceEngine\Send-VMKey -HostPlatform $c.HostPlatform -VMName $c.VMName -KeyName $keyName)
    }

# --- REGION: Test-SequenceCpuClockApplicable
function Test-SequenceCpuClockApplicable {
    <#
    .SYNOPSIS
        Limits restart accounting evidence to the native ARM64 Hyper-V Linux policy.
    #>
    [OutputType([bool])]
    param([Parameter(Mandatory)][hashtable]$Context)
    return ($Context.HostPlatform -eq 'host.windows.hyper-v' -and $Context.GuestKey -match '^guest\.(ubuntu|amazon|debian|fedora|alpine)' -and
        [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq [Runtime.InteropServices.Architecture]::Arm64)
}

# --- REGION: Save-SequenceCpuRestartEvidence
function Save-SequenceCpuRestartEvidence {
    <#
    .SYNOPSIS
        Records advisory evidence without adding recovery; after the restart, the
        sample's bounded SSH wait resolves and proves the guest address.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Context,
        [Parameter(Mandatory)][ValidateSet('before-cpu-restart','after-cpu-restart','offline-before-resize','offline-after-resize')][string]$Phase)
    if (-not (Test-SequenceCpuClockApplicable -Context $Context)) { return }
    try {
        if (-not (Get-Command Get-CycleGuestDataFolder -ErrorAction SilentlyContinue)) {
            Import-Module (Join-Path $PSScriptRoot 'Test.Log.psm1') -Global -ErrorAction Stop
        }
        if (-not (Get-Command Save-GuestCpuRestartEvidence -ErrorAction SilentlyContinue)) {
            Import-Module (Join-Path $PSScriptRoot 'Test.Diagnostic.psm1') -Global -ErrorAction Stop
        }
        $folder = Get-CycleGuestDataFolder -VMName $Context.VMName
        if (-not $folder) { return }
        if ($Phase.StartsWith('offline-')) {
            $null = Save-HyperVCpuRestartHostContext -VMName $Context.VMName -OutputFolder $folder -Phase $Phase
        } else {
            $capture = Save-GuestCpuRestartEvidence -VMName $Context.VMName -GuestKey $Context.GuestKey -OutputFolder $folder -Phase $Phase `
                -StepInvocationID $Context.StepInvocationId -SequenceInvocationID $Context.SequenceInvocationId
            $Context.DiagnosticOutcome = [string]$capture.diagnosticOutcome
            if (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue) {
                $clockEvent = @{
                    timestamp=[DateTime]::UtcNow.ToString('o'); event='guest_clock_accounting'; phase=$Phase
                    guestKey=$Context.GuestKey; vmName=$Context.VMName; stepInvocationId=$Context.StepInvocationId
                    sequenceInvocationId=$Context.SequenceInvocationId; diagnosticOutcome=$capture.diagnosticOutcome
                    advisoryOnly=$true; analysis=$capture.analysis; outPath=$capture.outPath
                }
                # Why a sample is missing, and what the SSH wait before it saw,
                # read without opening the capture file.
                if ($capture.reason) { $clockEvent.reason = [string]$capture.reason }
                if ($capture.sshReadiness) { $clockEvent.sshReadiness = $capture.sshReadiness }
                Send-CycleEventSafely -EventRecord $clockEvent
            }
        }
    } catch { Write-Verbose "CPU restart evidence unavailable: $($_.Exception.Message)" }
}

# --- REGION: Guest silence and stopped-wait evidence
# See https://yuruna.link/42e220c4-0007
# Record the earliest moment the guest stopped answering, once per sequence.
# Every mechanism that can notice silence calls this: a dropped SSH transport,
# typed input the console never acknowledged, a diagnostic no rung could reach,
# and a shutdown request the guest ignored. The first caller wins, so the
# failure record names the first symptom rather than the last.
function Set-GuestSilenceMarker {
    [CmdletBinding()]
    [OutputType([bool])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Records an observation in the in-memory failure state and the event stream; it changes no system state.')]
    param(
        [Parameter(Mandatory)][hashtable]$Context,
        [Parameter(Mandatory)][string]$Source
    )
    if ($script:Fail.FirstGuestSilenceUtc) { return $false }
    $now = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    $script:Fail.FirstGuestSilenceUtc = $now
    $script:Fail.FirstGuestSilenceSource = $Source
    Write-Information (Format-YurunaOperatorMessage -Key 'runner.mf99bdf2253' -Arguments @{ vmName = "$($Context.VMName)"; sinceUtc = "$now"; source = "$Source" }) -InformationAction Continue
    if (Get-Command Send-YurunaDegradation -ErrorAction SilentlyContinue) {
        Send-YurunaDegradation -Dependency 'guest-responsiveness' -Primary $Source -Fallback 'evidence-only' `
            -Reason "guest '$($Context.VMName)' stopped answering ($Source)" -Severity soft
    }
    return $true
}
# Capture one console frame with its OCR sidecar into the cycle's screens
# folder, the same files and names Wait-ForText writes, so a step that polls
# no text still leaves a dated picture of the console. Returns the frame path,
# the recognized text, and a content hash, or $null when the host cannot
# capture. Evidence gathering never fails the step it serves.
function Save-GuestConsoleFrame {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][hashtable]$Context,
        [string]$Label = 'frame'
    )
    try {
        if (-not (Get-Command Get-VMScreenshot -ErrorAction SilentlyContinue)) { return $null }
        $screensDir = if (Get-Command Get-CycleScreenDir -ErrorAction SilentlyContinue) {
            Get-CycleScreenDir -VMName $Context.VMName -WhatIf:$false
        } else { $Context.ScreenshotDir }
        if (-not $screensDir) { return $null }
        if (-not (Test-Path -LiteralPath $screensDir)) { New-Item -ItemType Directory -Force -Path $screensDir | Out-Null }
        $stamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ')
        $framePath = Join-Path $screensDir "raw_${stamp}.png"
        $captured = Get-VMScreenshot -VMName $Context.VMName -OutFile $framePath
        if (-not $captured -or -not (Test-Path -LiteralPath $framePath)) { return $null }
        $text = ''
        $sections = [Collections.Generic.List[string]]::new()
        if (Get-Command Invoke-AllEnabledOcr -ErrorAction SilentlyContinue) {
            $results = Invoke-AllEnabledOcr -ImagePath $framePath
            foreach ($provider in @($results.Keys)) {
                $providerText = [string]$results[$provider]
                $sections.Add("== $provider ($Label) ==")
                $sections.Add($providerText)
                if ($providerText.Trim() -and -not $text) { $text = $providerText }
            }
        }
        if ($sections.Count -eq 0) { $sections.Add("== none ($Label) ==") }
        Set-Content -LiteralPath ([IO.Path]::ChangeExtension($framePath, '.txt')) -Value ($sections -join "`n") -Encoding utf8 -ErrorAction SilentlyContinue
        $hash = (Get-FileHash -LiteralPath $framePath -Algorithm SHA256).Hash
        return @{ Path = $framePath; Text = $text; AllText = ($sections -join "`n"); Hash = $hash }
    } catch {
        Write-Verbose "      console frame unavailable for '$($Context.VMName)': $($_.Exception.Message)"
        return $null
    }
}
function Test-GuestConsoleFrameChanged {
    <#
    .SYNOPSIS
        Whether a console frame shows something new since an earlier one.
    .DESCRIPTION
        A cursor blink changes the raw frame and not what it says, so when both
        frames were read their text decides, compared with whitespace collapsed;
        the raw hash decides only for a console the OCR could not read.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)]$Before, [Parameter(Mandatory)]$After)
    $beforeText = ([string]$Before.Text -replace '\s+', ' ').Trim()
    $afterText = ([string]$After.Text -replace '\s+', ' ').Trim()
    if ($beforeText -and $afterText) { return ($beforeText -cne $afterText) }
    return ([string]$Before.Hash -ne [string]$After.Hash)
}

# Poll the host for the VM to report stopped, capturing a console frame every
# -FrameIntervalSeconds so a guest that ignores the request leaves a dated
# record of what its console showed meanwhile. Returns @{ Stopped;
# ObservedState; WaitedSeconds }.
function Wait-VMStopped {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][hashtable]$Context,
        [Parameter(Mandatory)][int]$TimeoutSeconds,
        [int]$FrameIntervalSeconds = 30,
        # Text on a saved frame that ends the wait: the VM will not stop on its
        # own after it, so the rest of the deadline could only be wasted.
        [string[]]$FailurePattern = @()
    )
    $started = [DateTime]::UtcNow
    $deadline = $started.AddSeconds($TimeoutSeconds)
    $nextFrame = if ($FrameIntervalSeconds -gt 0) { $started.AddSeconds($FrameIntervalSeconds) } else { [DateTime]::MaxValue }
    $state = 'unknown'
    # Each finished probe moves the step heartbeat, so the watchdog's bound
    # measures a probe that stuck rather than this bounded wait.
    $beat = Get-Command Write-RunnerStepHeartbeat -ErrorAction SilentlyContinue
    do {
        try { $state = [string](Get-VMState -VMName $Context.VMName) } catch { $state = 'unknown' }
        if ($beat) { & $beat }
        $waited = [int]([DateTime]::UtcNow - $started).TotalSeconds
        if ($state -eq 'stopped') { return @{ Stopped = $true; ObservedState = $state; WaitedSeconds = $waited } }
        if ($state -eq 'absent' -or [DateTime]::UtcNow -ge $deadline) {
            return @{ Stopped = $false; ObservedState = $state; WaitedSeconds = $waited }
        }
        if ([DateTime]::UtcNow -ge $nextFrame) {
            $frame = Save-GuestConsoleFrame -Context $Context -Label 'waiting for stopped'
            $screenText = if ($frame) { [string]$frame.AllText } else { '' }
            foreach ($candidate in $FailurePattern) {
                if ($screenText -and $screenText -imatch [regex]::Escape($candidate)) {
                    return @{ Stopped = $false; ObservedState = $state; WaitedSeconds = $waited; MatchedFailurePattern = $candidate; Frame = $frame }
                }
            }
            $nextFrame = [DateTime]::UtcNow.AddSeconds($FrameIntervalSeconds)
        }
        Start-Sleep -Seconds 1
    } while ($true)
}
# What a stopped-wait leaves behind when it gives up: the frame and OCR text
# of the console at that moment, the host sampler's livelock verdict, the
# observed state and the time waited, all on the failure record, plus the
# first-silence marker. Called by stopVM and startVM. A wait for an install's
# own power-off says so on the record and sets no silence marker: an installer
# still drawing its own screen has not stopped answering.
function Save-VMNotStoppedEvidence {
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][hashtable]$Context,
        [Parameter(Mandatory)][hashtable]$Wait,
        [Parameter(Mandatory)][string]$Action,
        [Parameter(Mandatory)][string]$RequestedAtUtc,
        [switch]$InstallPowerOff
    )
    $frame = Save-GuestConsoleFrame -Context $Context -Label "$Action gave up"
    $verdict = if (Get-Command Get-GuestLivelockVerdict -ErrorAction SilentlyContinue) {
        Get-GuestLivelockVerdict -VMName $Context.VMName -Since ([DateTime]::UtcNow.AddSeconds(-1 * [Math]::Max(60, $Wait.WaitedSeconds)))
    } else { $null }
    # The frame is evidence only when it was read: an unread capture is not
    # what the guest showed when the wait gave up.
    $readFrame = $frame -and $frame.Text
    Save-WaitFailureEvidence -State $script:Fail -LogDir $Context.LogDir -VMName $Context.VMName `
        -CapturePath $(if ($readFrame) { [string]$frame.Path } else { '' }) -OcrText $(if ($readFrame) { [string]$frame.Text } else { '' }) -LivelockVerdict $verdict
    $script:Fail.StepVmNotStopped = @{
        observedState  = [string]$Wait.ObservedState
        waitedSeconds  = [int]$Wait.WaitedSeconds
        requestedAtUtc = $RequestedAtUtc
        action         = $Action
    }
    if ($InstallPowerOff) { $script:Fail.StepVmNotStopped.installPowerOff = $true }
    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.m1ff7f8f2d1' -Arguments @{ action = "$Action"; vmName = "$($Context.VMName)"; observedState = "$($Wait.ObservedState)"; waitedSeconds = "$($Wait.WaitedSeconds)" })
    if (-not $InstallPowerOff) {
        [void](Set-GuestSilenceMarker -Context $Context -Source "${Action}: shutdown request ignored")
    }
}
# Request a guest shutdown from the host and observe it, instead of typing a
# power-off command into a console that may no longer be listening. A guest
# that ignores the request leaves frames, OCR text, and hypervisor counters
# behind; with forceOnTimeout the step then turns the VM off and the cycle
# continues in a degraded mode, which the event stream and the first-silence
# marker both record.
Register-SequenceAction -Name 'stopVM' -ReplaySafety 'state-changing' -HostIORequirement @() -OcrRequired $false `
    -FailureClass 'wait_timeout' -Severity 'hard' -SuggestedRecoveries @('retry_with_backoff', 'pause_and_inspect') `
    -Description (Format-YurunaOperatorMessage -Key 'runner.ma32a33811f') `
    -FailureLabel { param($c) "stopVM: `"$($c.VMName)`"" } `
    -Handler {
        param([hashtable]$c)
        foreach ($commandName in @('Get-VMState', 'Stop-YurunaVM')) {
            if (-not (Get-Command $commandName -ErrorAction SilentlyContinue)) { return $false }
        }
        if (Get-Command Close-GuestWebSession -ErrorAction SilentlyContinue) { [void](Close-GuestWebSession -VMName $c.VMName -Reason 'vm-stop') }
        $timeoutSeconds = 120
        if ($null -ne $c.Step.timeoutSeconds) {
            try { $timeoutSeconds = [int]$c.Step.timeoutSeconds } catch { return $false }
        }
        if ($timeoutSeconds -lt 1) { return $false }
        $frameInterval = if ($null -ne $c.Step.frameIntervalSeconds) { [int]$c.Step.frameIntervalSeconds } else { 30 }
        $forceOnTimeout = ($c.Step.forceOnTimeout -eq $true)
        $state = 'unknown'
        try { $state = [string](Get-VMState -VMName $c.VMName) } catch { $state = 'unknown' }
        if ($state -eq 'stopped') { return $true }
        if ($state -ne 'running') { return $false }
        [void](Save-GuestConsoleFrame -Context $c -Label 'before shutdown request')
        $requestedAt = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.mc7190c5d2b' -Arguments @{ vmName = "$($c.VMName)"; timeoutSeconds = "$timeoutSeconds" }) -InformationAction Continue
        # A short driver-side wait: the request itself is asynchronous on every
        # provider, and the polling loop below owns the deadline so frames can
        # be captured while the guest decides. -NoForce keeps the driver from
        # turning the VM off on its own; the force path below records why.
        try {
            [void](Stop-YurunaVM -VMName $c.VMName -ShutdownTimeoutSeconds 5 -NoForce -Confirm:$false)
        } catch {
            if ($_.Exception.Message -like 'YurunaCycleRestart:*') { throw }
            Write-Verbose "      stopVM: shutdown request failed: $($_.Exception.Message)"
        }
        $wait = Wait-VMStopped -Context $c -TimeoutSeconds $timeoutSeconds -FrameIntervalSeconds $frameInterval
        if ($wait.Stopped) { return $true }
        Save-VMNotStoppedEvidence -Context $c -Wait $wait -Action 'stopVM' -RequestedAtUtc $requestedAt
        if (-not $forceOnTimeout) { return $false }
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.mb985d466db' -Arguments @{ vmName = "$($c.VMName)"; waitedSeconds = "$($wait.WaitedSeconds)" })
        if (Get-Command Send-YurunaDegradation -ErrorAction SilentlyContinue) {
            Send-YurunaDegradation -Dependency 'guest-shutdown' -Primary 'guest-honored-shutdown' -Fallback 'host-forced-off' `
                -Reason "'$($c.VMName)' still $($wait.ObservedState) after $($wait.WaitedSeconds)s" -Severity soft
        }
        $forced = $false
        try {
            if (Get-Command Stop-YurunaVMForce -ErrorAction SilentlyContinue) {
                $forced = [bool](Stop-YurunaVMForce -VMName $c.VMName -StopTimeoutSeconds 20 -Confirm:$false)
            } else {
                $forced = [bool](Stop-YurunaVM -VMName $c.VMName -Force -Confirm:$false)
            }
        } catch {
            if ($_.Exception.Message -like 'YurunaCycleRestart:*') { throw }
            $forced = $false
        }
        if ($forced -and ([string](Get-VMState -VMName $c.VMName) -eq 'stopped')) {
            # The guest is off and the next step can proceed; the evidence stays
            # on disk and in the event stream, and the step-level signal is
            # cleared so a later failure is not misattributed to this wait.
            $script:Fail.StepVmNotStopped = $null
            return $true
        }
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.maa7a51f878' -Arguments @{ vmName = "$($c.VMName)" })
        return $false
    }
Register-SequenceAction -Name 'startVM' -ReplaySafety 'state-changing' -HostIORequirement @() -OcrRequired $false `
    -FailureClass 'provisioning_failure' -Severity 'hard' -SuggestedRecoveries @('retry_immediately') `
    -Description (Format-YurunaOperatorMessage -Key 'host.operator_5115fc3aa0fb34ef') `
    -FailureLabel { param($c) "startVM: `"$($c.VMName)`"" } `
    -Handler {
        param([hashtable]$c)
        if (-not (Get-Command Get-VMState -ErrorAction SilentlyContinue) -or
            -not (Get-Command Start-YurunaVM -ErrorAction SilentlyContinue)) {
            return $false
        }
        if (Get-Command Close-GuestWebSession -ErrorAction SilentlyContinue) { [void](Close-GuestWebSession -VMName $c.VMName -Reason 'vm-stop') }

        $timeoutSeconds = 120
        if ($null -ne $c.Step.timeoutSeconds) {
            try { $timeoutSeconds = [int]$c.Step.timeoutSeconds } catch { return $false }
        }
        if ($timeoutSeconds -lt 1) { return $false }
        $frameInterval = if ($null -ne $c.Step.frameIntervalSeconds) { [int]$c.Step.frameIntervalSeconds } else { 30 }
        $installPowerOff = ($c.Step.installPowerOff -eq $true)
        $requestedAt = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
        # The stopped boundary is observed through the host, never assumed from
        # a typed command: a guest that never gets there files vm_not_stopped,
        # or keeps provisioning_failure when absent or under installPowerOff,
        # and a declared failure pattern ends the wait as a pattern match.
        # See https://yuruna.link/428e4df6-0039
        [string[]]$failurePatterns = @($c.Step.failurePatterns | Where-Object { $_ } | ForEach-Object { & $c.ExpandVariable $_ $c.Vars })
        if ($failurePatterns.Count -gt 0) { Reset-SequenceFailureSlot -Lifetime wait -State $script:Fail }
        $wait = Wait-VMStopped -Context $c -TimeoutSeconds $timeoutSeconds -FrameIntervalSeconds $frameInterval -FailurePattern $failurePatterns
        if (-not $wait.Stopped) {
            if ($wait.MatchedFailurePattern) {
                $script:Fail.WaitForTextMatchedFailurePattern = [string]$wait.MatchedFailurePattern
                Save-WaitFailureEvidence -State $script:Fail -LogDir $c.LogDir -VMName $c.VMName -CapturePath ([string]$wait.Frame.Path) `
                    -OcrText ([string]$wait.Frame.Text) -Pattern $failurePatterns
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_5eefabfaa35c260f' -Arguments @{ matchedPattern = "$($wait.MatchedFailurePattern)" })
            } elseif ($wait.ObservedState -ne 'absent') {
                Save-VMNotStoppedEvidence -Context $c -Wait $wait -Action 'startVM' -RequestedAtUtc $requestedAt -InstallPowerOff:$installPowerOff
            }
            return $false
        }

        if ($c.HostPlatform -eq 'host.windows.hyper-v' -and $null -ne $c.Step.arm64HyperVProcessorCount) {
            $processorCount = 0
            $processorCountText = & $c.ExpandVariable $c.Step.arm64HyperVProcessorCount $c.Vars
            if (-not [int]::TryParse([string]$processorCountText, [ref]$processorCount) -or $processorCount -lt 1) {
                return $false
            }
            if (-not (Get-Command Set-HyperVArm64LinuxGuestProcessorCount -ErrorAction SilentlyContinue)) {
                return $false
            }
            Save-SequenceCpuRestartEvidence -Context $c -Phase offline-before-resize
            try {
                if (-not (Set-HyperVArm64LinuxGuestProcessorCount -VMName $c.VMName -Count $processorCount -Confirm:$false)) {
                    return $false
                }
            } catch {
                if ($_.Exception.Message -like 'YurunaCycleRestart:*') { throw }
                return $false
            }
            Save-SequenceCpuRestartEvidence -Context $c -Phase offline-after-resize
        }

        try {
            $startResult = Start-YurunaVM -VMName $c.VMName -Confirm:$false
            $startRecord = @($startResult) | Where-Object { $_ -is [System.Collections.IDictionary] } | Select-Object -Last 1
            if (-not $startRecord -or -not $startRecord.success) { return $false }
        } catch {
            if ($_.Exception.Message -like 'YurunaCycleRestart:*') { throw }
            return $false
        }
        return $true
    }

# Replay-safe: a second breakpoint only pauses again. Its optional restore on
# continue puts the guest back to a known snapshot, which cannot add residue.
Register-SequenceAction -Name 'breakpoint' -ReplaySafety 'observe' -HostIORequirement @() -OcrRequired $false `
    -FailureClass 'unknown' -Severity 'soft' `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_ba423d49315a4ad5') `
    -Handler {
        param([hashtable]$c)
        if ($env:YURUNA_BREAK_DISABLED -eq '1') {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_bb0ea5e83baa8154')
            return $true
        }
        if (-not (Get-Command Get-CycleGuestDataFolder -ErrorAction SilentlyContinue)) {
            $logModule = Join-Path $PSScriptRoot 'Test.Log.psm1'
            if (Test-Path $logModule) { Import-Module $logModule -Global -Force -Verbose:$false }
        }
        $diagFolder = Get-CycleGuestDataFolder -VMName $c.VMName
        if (-not $diagFolder) { $diagFolder = $c.LogDir }
        $markerName = ".yuruna-break-{0:D3}.lock" -f [int]$c.StepNum
        $markerPath = Join-Path $diagFolder $markerName
        $reason = & $c.ExpandVariable $c.Step.reason $c.Vars
        # `id` is a pure label (shown in the marker file + status UI). It does NOT
        # by itself trigger a snapshot restore. A breakpoint ID can match a
        # real snapshot name (e.g. the workload's requiresSnapshot / loadDiskSnapshot
        # id) for traceability without meaning "rewind to it". Restore-on-Continue
        # is opt-in via `restoreOnContinue: true`, so a plain breakpoint just pauses
        # and resumes in place -- the usual breakpoint semantics.
        $breakSnapshotID   = & $c.ExpandVariable $c.Step.id $c.Vars
        $restoreOnContinue = ($c.Step.restoreOnContinue -eq $true)
        $resumeDesc = if ($restoreOnContinue -and $breakSnapshotID) {
            "restores snapshot '$breakSnapshotID', restarts the VM, then resumes"
        } else {
            "resumes the sequence in place (no snapshot restore)"
        }
        $bodyLines = @(
            "Yuruna sequence breakpoint",
            "VM:       $($c.VMName)",
            "GuestKey: $($c.GuestKey)",
            "Step:     $($c.StepNum)/$($c.StepCount)",
            "Reason:   $(if ($reason) { $reason } else { '(no reason supplied)' })",
            "Label:    $(if ($breakSnapshotID) { $breakSnapshotID } else { '(none)' })",
            "On Continue: $resumeDesc",
            "",
            "To resume:",
            "  - Click 'Continue' in the status UI (http://localhost:8080/status/),",
            "    which $resumeDesc; or",
            "  - Delete this file manually (always resumes in place):",
            "      Remove-Item -LiteralPath '$markerPath'",
            "    or, on a POSIX shell:",
            "      rm `"$markerPath`""
        )
        Set-Content -LiteralPath $markerPath -Value ($bodyLines -join [Environment]::NewLine) -Encoding utf8 -Force
        $breakActivePath   = Join-Path $c.RuntimeDir 'break-active.json'
        $breakContinueFlag = Join-Path $c.RuntimeDir 'control.break-continue'
        Remove-Item -LiteralPath $breakContinueFlag -Force -ErrorAction SilentlyContinue
        $breakDoc = [ordered]@{
            guestKey   = $c.GuestKey
            vmName     = $c.VMName
            hostPlatform   = $c.HostPlatform
            stepNum    = [int]$c.StepNum
            stepCount  = [int]$c.StepCount
            snapshotId = $breakSnapshotID
            restoreOnContinue = [bool]$restoreOnContinue
            reason     = if ($reason) { [string]$reason } else { '' }
            markerPath = [string]$markerPath
            startedAt  = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
        }
        $null = Write-YurunaSidecarWithRetry -Path $breakActivePath -InputObject $breakDoc -FileLabel 'break-active.json'
        # Compose a clickable host-service URL so the operator can find
        # the Continue button without hunting for the UI. Port comes from
        # test.config.yml's hostService.port (default 8080). Localhost
        # is used because the operator is on the host; guests use
        # Resolve-HostServiceEndpoint for the LAN-reachable URL.
        $breakStatusUrl = $null
        try {
            $breakHostServicePort = 8080
            $breakCfgPath = Get-YurunaConfigPath -ID test-config
            if ((Test-Path -LiteralPath $breakCfgPath) -and (Get-Command Get-YurunaConfigContent -ErrorAction SilentlyContinue)) {
                $breakCfg = Get-YurunaConfigContent -ID test-config -Path $breakCfgPath
                if ($breakCfg -and $breakCfg.hostService -and $breakCfg.hostService.port) {
                    $breakHostServicePort = [int]$breakCfg.hostService.port
                }
            }
            $breakStatusUrl = "http://localhost:${breakHostServicePort}/status/"
        } catch { $null = $_ }
        if ($breakStatusUrl) {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_8ad9793072ea0223' -Arguments @{ stepNum = "$($c.StepNum)"; breakStatusUrl = "$breakStatusUrl"; markerPath = "$markerPath" })
        } else {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_b489eb84ebf27ffb' -Arguments @{ stepNum = "$($c.StepNum)"; markerPath = "$markerPath" })
        }
        & $c.WriteCurrentAction "[$($c.StepNum)/$($c.StepCount)] breakpoint (waiting for operator: $markerName)"
        $resumedVia = 'marker-delete'
        # Fixed short poll interval (250 ms) instead of Get-PollDelayMs's
        # exponential backoff. An operator clicking Continue in the UI
        # expects sub-second feedback; that backoff caps at 59 s after a
        # handful of iterations, so a click could sit unread for nearly a
        # minute. Two Test-Path calls every 250 ms is ~8 file
        # checks/s -- a rounding error on any modern Windows VM. Worst-
        # case latency is one poll interval (~250 ms); average is half.
        $breakPollMs = 250
        # See https://yuruna.link/4213a0b3-015b
        $breakMaxRaw = if ($c.Step.timeoutSeconds) { $c.Step.timeoutSeconds }
        elseif ($env:YURUNA_BREAK_MAX_SECONDS) { $env:YURUNA_BREAK_MAX_SECONDS }
        else { $null }
        $breakMaxSeconds = 0
        if ($null -ne $breakMaxRaw) {
            try { $breakMaxSeconds = [int]$breakMaxRaw }
            catch { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_87e7326472d5d6bd' -Arguments @{ breakMaxRaw = "$breakMaxRaw" }) }
        }
        if ($breakMaxSeconds -le 0) {
            # Respect the step deadline so the watchdog cannot terminate the
            # cycle while the operator is deciding whether to resume.
            $breakMaxSeconds = 2700
            try {
                if ($breakCfg -and $breakCfg.cycle -and [int]$breakCfg.cycle.stepTimeoutSeconds -gt 0) { $breakMaxSeconds = [int]$breakCfg.cycle.stepTimeoutSeconds }
            } catch { $null = $_ }
        }
        $breakDeadlineUtc = if ($breakMaxSeconds -gt 0) { [DateTime]::UtcNow.AddSeconds($breakMaxSeconds) } else { $null }
        # Refresh the heartbeat every 10 seconds while the breakpoint holds
        # so the watchdog respects the breakpoint deadline.
        $breakBeat = Get-Command Write-RunnerStepHeartbeat -ErrorAction SilentlyContinue
        $breakBeatWatch = [Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            if ($breakBeat -and $breakBeatWatch.Elapsed.TotalSeconds -ge 10) { & $breakBeat; $breakBeatWatch.Restart() }
            if (Test-Path -LiteralPath $breakContinueFlag) {
                $resumedVia = 'continue-button'
                Remove-Item -LiteralPath $breakContinueFlag -Force -ErrorAction SilentlyContinue
                break
            }
            if (-not (Test-Path -LiteralPath $markerPath)) { break }
            if ($breakDeadlineUtc -and [DateTime]::UtcNow -ge $breakDeadlineUtc) {
                $resumedVia = 'timeout'
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_5acc85b3d32caa00' -Arguments @{ breakMaxSeconds = "${breakMaxSeconds}" })
                break
            }
            Start-Sleep -Milliseconds $breakPollMs
        }
        if ($resumedVia -eq 'continue-button') {
            # Default: a plain breakpoint resumes in place -- it never touches the
            # VM, matching the usual breakpoint meaning. Snapshot-restore + VM
            # restart happen ONLY when the step opted in with `restoreOnContinue:
            # true`; the `id` alone is just a label. Marker-file delete also always
            # resumes in place (it never reaches this branch).
            if ($restoreOnContinue) {
                if (-not $breakSnapshotID) {
                    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_cf2d092ebde4891f')
                } elseif (-not (Get-Command Restore-VMDiskSnapshot -ErrorAction SilentlyContinue)) {
                    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_39a7f1d5a0a2a2b7' -Arguments @{ breakSnapshotId = "$breakSnapshotID" })
                } else {
                    # Probe before restoring: restoreOnContinue with an id that
                    # names no actual snapshot is a no-op resume-in-place, not a
                    # noisy "no checkpoint / continuing anyway" warning every click.
                    $snapPresent = $false
                    if (Get-Command Test-VMDiskSnapshot -ErrorAction SilentlyContinue) {
                        try {
                            $probeID = $breakSnapshotID
                            if ($c.SnapshotPolicy) {
                                Import-Module (Join-Path $PSScriptRoot 'Test.SnapshotManifest.psm1') -DisableNameChecking -Global
                                $probeID = Resolve-ManagedSnapshotID -SnapshotID $breakSnapshotID
                            }
                            $snapPresent = [bool](Test-VMDiskSnapshot -VMName $c.VMName -ID $probeID)
                        }
                        catch { $null = $_ }
                    }
                    if (-not $snapPresent) {
                        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_92f1247570b3216b' -Arguments @{ breakSnapshotId = "$breakSnapshotID"; vmName = "$($c.VMName)" }) -InformationAction Continue
                    } else {
                        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_62b042de6133ae7f' -Arguments @{ breakSnapshotId = "$breakSnapshotID"; vmName = "$($c.VMName)" }) -InformationAction Continue
                        if (-not (Restore-SequenceSnapshot -c $c -snapID $breakSnapshotID -HandlerName 'breakpoint')) { return $false }
                    }
                }
            }
        }
        # Clean the per-step marker + active sidecar however we resumed
        # (continue-button, marker-delete no-op, or timeout) so no stale on-disk
        # breakpoint state outlives the pause.
        Remove-Item -LiteralPath $markerPath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $breakActivePath -Force -ErrorAction SilentlyContinue
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_7be731c96153c9cd' -Arguments @{ resumedVia = "$resumedVia" })
        return $true
    }

Register-SequenceAction -Name 'saveDiskSnapshot' -ReplaySafety 'state-changing' -HostIORequirement @() -OcrRequired $false `
    -FailureClass 'host_io_blocked' -Severity 'hard' -SuggestedRecoveries @('operator_intervention_required') `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_aaafb05d4ba418b5') `
    -FailureLabel { param($c) "saveDiskSnapshot: `"$(& $c.ExpandVariable $c.Step.id $c.Vars)`"" } `
    -Handler {
        param([hashtable]$c)
        $snapID = & $c.ExpandVariable $c.Step.id $c.Vars
        if (-not $snapID) { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_62308c734fb38a09'); return $false }
        if (-not (Get-Command Save-VMDiskSnapshot -ErrorAction SilentlyContinue)) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_61e004dc934546d2')
            return $false
        }
        $manifestExtra = @{}
        if ($c.SnapshotPolicy) {
            try {
                Import-Module (Join-Path $PSScriptRoot 'Test.SnapshotManifest.psm1') -DisableNameChecking -Global
                $snapID = Resolve-ManagedSnapshotID -SnapshotID $snapID
                $manifestExtra = @{
                    managedBaseline = $true
                    sourceIdentity = Get-SnapshotSourceIdentity -RepoRoot $c.RepoRoot -GuestKey $c.GuestKey `
                        -Policy $c.SnapshotPolicy -Variables $c.Vars
                }
                Assert-ManagedSnapshotDestination -SnapshotID $snapID
            } catch {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_efeaf16e6d9784b0' -Arguments @{ message = "$($_.Exception.Message)" })
                return $false
            }
        }
        Write-Debug "      Saving disk snapshot '$snapID' for $($c.VMName)"
        $ok = $false
        if (Get-Command Close-GuestWebSession -ErrorAction SilentlyContinue) { [void](Close-GuestWebSession -VMName $c.VMName -Reason 'vm-rename') }
        try { $ok = [bool](Save-VMDiskSnapshot -VMName $c.VMName -ID $snapID -Confirm:$false) }
        catch {
            # YurunaCycleRestart is a control-flow marker -- re-throw so
            # the cycle-level handler in Invoke-InnerRunner consumes
            # control.cycle-restart; otherwise the warning + return $false
            # turns the marker into a soft step failure and the flag
            # re-fires on every subsequent sequence.
            if ($_.Exception.Message -like 'YurunaCycleRestart:*') { throw }
            Write-Warning "      saveDiskSnapshot: $($_.Exception.Message)"; return $false
        }
        if ($ok -and $c.VMName -ne $snapID) {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_7db15dd3eb273c11' -Arguments @{ vmName = "$($c.VMName)"; snapId = "$snapID" }) -InformationAction Continue
            # The guest keeps its SSH host keys under the new name.
            if (Get-Command Move-GuestHostKeyPin -ErrorAction SilentlyContinue) { Move-GuestHostKeyPin -VMName $c.VMName -NewVMName $snapID -Confirm:$false }
            $c.NewVMName = $snapID
        }
        # Manifest sidecar. Written right after the hypervisor
        # confirms the snapshot landed. A future loadDiskSnapshot /
        # recoverFromSnapshot reads this manifest to validate identity
        # before invoking Restore-VMDiskSnapshot. Best-effort: a write
        # failure logs Verbose but does not flunk the snapshot itself
        # (the binary is on disk; missing manifest -> warn-only at
        # restore time).
        if ($ok -and (Get-Command Write-SnapshotManifest -ErrorAction SilentlyContinue)) {
            $effectiveVM = if ($c.NewVMName) { $c.NewVMName } else { $c.VMName }
            $manifestPath = Write-SnapshotManifest -VMName $effectiveVM -SnapshotID $snapID -HostPlatform $c.HostPlatform -Extra $manifestExtra -Confirm:$false
            if ($c.SnapshotPolicy -and -not $manifestPath) {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_46640d933a23cb0d')
                return $false
            }
        }
        return $ok
    }

function Write-YurunaSidecarWithRetry {
    <# .SYNOPSIS
    Publishes an atomic sidecar with bounded retries and an explicit failure event.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Internal diagnostic publication; caller owns confirmation.')]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$InputObject, [Parameter(Mandatory)][string]$FileLabel)
    $message = 'atomic sidecar publication failed'
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            if (Write-YurunaStateFileJson -Path $Path -InputObject $InputObject -Confirm:$false) { return $true }
        } catch { $message = $_.Exception.Message }
        if ($attempt -lt 3) { Start-Sleep -Milliseconds (50 * $attempt) }
    }
    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_7c7b00a26a30f926' -Arguments @{ breakAttempts = '3'; message = $message; breakActivePath = $Path })
    Send-CycleEventSafely -EventRecord @{ timestamp = [datetime]::UtcNow.ToString('o'); event = 'sidecar_write_failed'; file = $FileLabel; path = $Path; attempts = 3; error = $message }
    return $false
}

function Restore-SequenceSnapshot {
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Shared action implementation; the VM driver owns confirmation for restore and start.')]
    [OutputType([bool])]
    param([Parameter(Mandatory)][hashtable]$c, [Parameter(Mandatory)][string]$snapID, [string]$HandlerName = 'loadDiskSnapshot')
        if ($c.SnapshotPolicy) {
            try {
                Import-Module (Join-Path $PSScriptRoot 'Test.SnapshotManifest.psm1') -DisableNameChecking -Global
                $snapID = Resolve-ManagedSnapshotID -SnapshotID $snapID
                $identity = Get-SnapshotSourceIdentity -RepoRoot $c.RepoRoot -GuestKey $c.GuestKey `
                    -Policy $c.SnapshotPolicy -Variables $c.Vars
                $reuse = Test-SnapshotReusePolicy -VMName $c.VMName -SnapshotID $snapID -HostPlatform $c.HostPlatform `
                    -Policy $c.SnapshotPolicy -SourceIdentity $identity
                if ($reuse.Expired -and $c.SnapshotPolicy.rebuildOnMismatch -eq $true -and
                    $HandlerName -eq 'loadDiskSnapshot' -and $snapID -eq $c.VMName) {
                    $c.SnapshotExpired = $true
                }
                if ($reuse.Status -ne 'reusable') { throw $reuse.Reason }
            } catch {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_5ce198ab0fe7961a' -Arguments @{ message = "$($_.Exception.Message)" })
                return $false
            }
        }
        # A restore boots the guest again, so it goes back for a fresh lease and
        # the address ssh proved a moment ago belongs to the generation being
        # discarded. Forget it here rather than letting the age bound retire it:
        # the bound exists for addresses that MIGHT have moved, and this one
        # certainly has.
        if (Get-Command Clear-ProvenGuestAddress -ErrorAction SilentlyContinue) {
            Clear-ProvenGuestAddress -VMName $c.VMName
        }
        if (Get-Command Close-GuestWebSession -ErrorAction SilentlyContinue) { [void](Close-GuestWebSession -VMName $c.VMName -Reason 'vm-restore') }
        if (-not (Get-Command Restore-VMDiskSnapshot -ErrorAction SilentlyContinue)) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_35f52ea8e7416232')
            return $false
        }
        # Pre-validation: confirm the snapshot exists before the restore.
        # Restore-VMDiskSnapshot on a missing snapshot can leave the VM
        # in an ambiguous state on some hypervisors; fail-loud here so
        # the operator sees the missing snapshot directly.
        if (Get-Command Test-VMDiskSnapshot -ErrorAction SilentlyContinue) {
            $snapExists = $false
            try { $snapExists = [bool](Test-VMDiskSnapshot -VMName $c.VMName -ID $snapID) }
            catch {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_d18cdfa85cd1558e' -Arguments @{ message = "$($_.Exception.Message)" })
                $snapExists = $true
            }
            if (-not $snapExists) {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_27c75a0e1cc7f8d9' -Arguments @{ snapId = "$snapID"; vmName = "$($c.VMName)" })
                Send-CycleEventSafely -EventRecord @{
                    timestamp    = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                    event        = 'snapshot_missing'
                    vmName       = [string]$c.VMName
                    snapshotId   = [string]$snapID
                    handler      = $HandlerName
                    failureClass = 'snapshot_restore_failed'
                    severity     = 'hard'
                }
                return $false
            }
        }
        # Manifest identity check. The existence check above proves
        # the hypervisor knows the snapshot id; the manifest check proves
        # YURUNA wrote it (vmName + snapshotId + hostPlatform all match what
        # we're about to restore from). A missing manifest is warn-only
        # (snapshots taken before manifests were introduced don't have
        # one); a manifest whose fields disagree with the call is a hard
        # refuse.
        if (Get-Command Test-SnapshotManifestMatch -ErrorAction SilentlyContinue) {
            $check = Test-SnapshotManifestMatch -VMName $c.VMName -SnapshotID $snapID -HostPlatform $c.HostPlatform
            if ($check.Status -eq 'mismatch') {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_93d6b96984f8145c' -Arguments @{ snapId = "$snapID"; vmName = "$($c.VMName)"; join = "$($check.Violations -join '; ')" })
                Send-CycleEventSafely -EventRecord @{
                    timestamp    = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                    event        = 'snapshot_manifest_mismatch'
                    vmName       = [string]$c.VMName
                    snapshotId   = [string]$snapID
                    handler      = $HandlerName
                    violations   = @($check.Violations)
                    failureClass = 'snapshot_restore_failed'
                    severity     = 'hard'
                }
                return $false
            } elseif ($check.Status -eq 'missing') {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_bb0c0f58e4cfceea' -Arguments @{ snapId = "$snapID"; vmName = "$($c.VMName)" })
                Send-CycleEventSafely -EventRecord @{
                    timestamp  = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                    event      = 'snapshot_manifest_missing'
                    vmName     = [string]$c.VMName
                    snapshotId = [string]$snapID
                    handler    = $HandlerName
                }
            }
        }
        Write-Debug "      Restoring disk snapshot '$snapID' for $($c.VMName)"
        try { $ok = [bool](Restore-VMDiskSnapshot -VMName $c.VMName -ID $snapID -Confirm:$false) }
        catch {
            # YurunaCycleRestart is a control-flow marker -- re-throw so
            # the cycle-level handler consumes it; otherwise the warning
            # + return $false turns the marker into a step failure.
            if ($_.Exception.Message -like 'YurunaCycleRestart:*') { throw }
            Write-Warning "      loadDiskSnapshot: $($_.Exception.Message)"; return $false
        }
        if (-not $ok) { return $false }
        if (-not (Get-Command Start-YurunaVM -ErrorAction SilentlyContinue)) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_ebc4e292986adc76' -Arguments @{ vmName = "$($c.VMName)" })
            return $false
        }
        Write-Debug "      Starting $($c.VMName) after snapshot restore"
        try {
            $startRes = Start-YurunaVM -VMName $c.VMName -Confirm:$false
            # Take the LAST status record rather than testing $startRes itself.
            # A driver that writes progress to the success stream returns an
            # Object[] with the record at the end, and `$startRes -is
            # [hashtable]` is then false -- which silently skipped this check
            # and let a VM that never started report a restored, running guest.
            # The step passed and the failure surfaced minutes later as an SSH
            # timeout against a powered-off VM.
            $startRec = @($startRes) | Where-Object { $_ -is [System.Collections.IDictionary] } | Select-Object -Last 1
            if (-not $startRec) {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_dc191ba5b61b338b' -Arguments @{ vmName = "$($c.VMName)" })
                return $false
            }
            if (-not $startRec.success) {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_ccabd79caf97eda9' -Arguments @{ errorMessage = "$($startRec.errorMessage)" })
                return $false
            }
        } catch {
            if ($_.Exception.Message -like 'YurunaCycleRestart:*') { throw }
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_ea69002928c6384f' -Arguments @{ message = "$($_.Exception.Message)" }); return $false
        }
        return $true
}

Register-SequenceAction -Name 'loadDiskSnapshot' -ReplaySafety 'restore-point' -HostIORequirement @() -OcrRequired $false `
    -FailureClass 'snapshot_restore_failed' -Severity 'hard' -SuggestedRecoveries @('operator_intervention_required') `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_7fd5db2fdbbc0cc5') `
    -FailureLabel { param($c) "loadDiskSnapshot: `"$(& $c.ExpandVariable $c.Step.id $c.Vars)`"" } `
    -Handler {
        param([hashtable]$c)
        $snapID = & $c.ExpandVariable $c.Step.id $c.Vars
        if (-not $snapID) { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_419f7edb1d5f67bd'); return $false }
        return (Restore-SequenceSnapshot -c $c -snapID $snapID)
    }

Register-SequenceAction -Name 'saveGuestClockSnapshot' -ReplaySafety 'observe' -HostIORequirement @() -OcrRequired $false `
    -FailureClass 'instrumentation_failure' -Severity 'soft' `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_9557327232acf7b4') `
    -Handler {
        param([hashtable]$c)
        $c.DiagnosticOutcome = 'skipped'
        Save-SequenceCpuRestartEvidence -Context $c -Phase ([string]$c.Step.phase)
        return $true
    }

Register-SequenceAction -Name 'saveSystemDiagnostic' -ReplaySafety 'observe' -HostIORequirement @() -OcrRequired $false `
    -FailureClass 'instrumentation_failure' -Severity 'soft' -SuggestedRecoveries @('retry_immediately') `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_9557327232acf7b4') `
    -Handler {
        param([hashtable]$c)
        $c.DiagnosticOutcome = 'unavailable'
        $diagID = & $c.ExpandVariable $c.Step.id $c.Vars
        if (-not $diagID) { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_c1baf8f3a5c28b39'); return $false }
        if (-not (Get-Command Get-CycleGuestDataFolder -ErrorAction SilentlyContinue)) {
            $logModule = Join-Path $PSScriptRoot 'Test.Log.psm1'
            if (Test-Path $logModule) { Import-Module $logModule -Global -Force -Verbose:$false }
        }
        if (-not (Get-Command Save-GuestDiagnostic -ErrorAction SilentlyContinue)) {
            $diagModule = Join-Path $PSScriptRoot 'Test.Diagnostic.psm1'
            if (Test-Path $diagModule) { Import-Module $diagModule -Global -Force -Verbose:$false }
        }
        $diagFolder = Get-CycleGuestDataFolder -VMName $c.VMName
        if (-not $diagFolder) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_db8440ec21476df1')
            return $true
        }
        Write-Debug "      Capturing diagnostic '$diagID' from $($c.VMName) to $diagFolder"
        $diagManifest = $null
        try {
            $diagManifest = Save-GuestDiagnostic -VMName $c.VMName -GuestKey $c.GuestKey -OutputFolder $diagFolder -ID $diagID `
                -StepInvocationID $c.StepInvocationId -SequenceInvocationID $c.SequenceInvocationId
        }
        catch { Write-Warning "      saveSystemDiagnostic: $($_.Exception.Message)" }
        # Emit one NDJSON line so an autonomous remediator sees the
        # capture outcome (mechanism, attempts, bytes) without parsing
        # the diagnostic file body. Best-effort: Write-CycleNdjsonEvent
        # already self-degrades on failure.
        if ($diagManifest -is [hashtable]) {
            $c.DiagnosticOutcome = [string]$diagManifest.diagnosticOutcome
            $captureEvent = @{
                timestamp  = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                event      = 'guest_diagnostic'
                diagId     = [string]$diagID
                vmName     = [string]$c.VMName
                guestKey   = [string]$c.GuestKey
                success    = [bool]$diagManifest.success
                mechanism  = [string]$diagManifest.mechanism
                attempted  = @($diagManifest.attempted)
                rungEvidence = @(foreach ($attempt in $diagManifest.rungEvidence) {
                    @{
                        rung = $attempt.rung; exitCode = $attempt.exitCode; bytes = $attempt.bytes
                        timedOut = $attempt.timedOut; drainTimedOut = $attempt.drainTimedOut
                        outputTruncated = $attempt.outputTruncated; elapsedMs = $attempt.elapsedMs
                        timeoutSeconds = $attempt.timeoutSeconds; lastOperation = $attempt.lastOperation
                        operationStartMs = $attempt.operationStartMs
                    }
                })
                exitCode   = [int]$diagManifest.exitCode
                bytes      = [long]$diagManifest.bytes
                skipped    = [bool]$diagManifest.skipped
                reason     = [string]$diagManifest.reason
                outPath    = [string]$diagManifest.outPath
                diagnosticOutcome = [string]$diagManifest.diagnosticOutcome
                stepInvocationId = [string]$c.StepInvocationId
                sequenceInvocationId = [string]$c.SequenceInvocationId
                hostSnapshot = $diagManifest.hostSnapshot
                guestSnapshot = $diagManifest.guestSnapshot
            }
            if ($null -ne $diagManifest.elapsedSeconds) {
                $captureEvent.elapsedSeconds = [int][math]::Floor($diagManifest.elapsedSeconds)
                $captureEvent.elapsedMs = [long]($diagManifest.elapsedSeconds * 1000)
            }
            Send-CycleEventSafely -EventRecord $captureEvent
        }
        return $true
    }

Register-SequenceAction -Name 'callExtension' -ReplaySafety 'state-changing' -HostIORequirement @() -OcrRequired $false `
    -FailureClass 'extension_error' -Severity 'hard' -SuggestedRecoveries @('pause_and_inspect') `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_9803b4c05c2239fd') `
    -Handler {
        param([hashtable]$c)
        $methodFqn = [string]$c.Step.method
        if (-not $methodFqn -or $methodFqn -notmatch '^([A-Za-z0-9_]+)\.([A-Za-z][A-Za-z0-9_-]*)$') {
            throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_6f99aa1ba9ef5572' -Arguments @{ methodFqn = "$methodFqn" })
        }
        $callArea   = $matches[1]
        $callMethod = $matches[2]
        $resolvedArgs = @{}
        if ($c.Step.args) {
            foreach ($argKey in $c.Step.args.Keys) {
                $val = $c.Step.args[$argKey]
                if ($val -is [string]) { $val = & $c.ExpandVariable $val $c.Vars }
                $resolvedArgs[$argKey] = $val
            }
        }
        $loaderPath = Join-Path $PSScriptRoot 'Test.Extension.psm1'
        if (Test-Path $loaderPath) { Import-Module $loaderPath -Global -Force -Verbose:$false }
        $extName = (@(Get-ActiveExtensionName -Area $callArea))[0]
        [void](Import-Extension -Area $callArea)
        $cmd = Resolve-ExtensionMethod -Area $callArea -ExtensionName $extName -Method $callMethod
        Write-Debug "      callExtension: $callArea/$extName.$callMethod ($($resolvedArgs.Keys -join ', '))"
        try { $null = & $cmd @resolvedArgs; return $true }
        catch { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_784ff212589ae772' -Arguments @{ callArea = "$callArea"; callMethod = "$callMethod"; message = "$($_.Exception.Message)" }); return $false }
    }

Register-SequenceAction -Name 'inputText' -ReplaySafety 'input' -HostIORequirement @('Send-VMText') -OcrRequired $false `
    -FailureClass 'host_io_blocked' -Severity 'soft' -SuggestedRecoveries @('retry_immediately') `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_121cac02691001a9') `
    -Handler {
        param([hashtable]$c)
        $text = & $c.ExpandVariable $c.Step.text $c.Vars
        $masked = ($c.Step.sensitive -and -not $c.ShowSensitive) ? '***' : $text
        $charDelay = (Resolve-CharacterDelayMs -Context $c)
        Write-Debug "      Typing: '$masked' (charDelay=${charDelay}ms)"
        return [bool](Test.SequenceEngine\Send-VMText -HostPlatform $c.HostPlatform -VMName $c.VMName -Text $text -CharDelayMs $charDelay -ShellEscape)
    }

Register-SequenceAction -Name 'typeTextAndPressEnter' -ReplaySafety 'input' -HostIORequirement @('Send-VMText', 'Send-VMKey') -OcrRequired $false `
    -FailureClass 'host_io_blocked' -Severity 'soft' -SuggestedRecoveries @('retry_immediately') `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_dd0c755911af00a8') `
    -FailureLabel { param($c) [string]$c.Step.action } `
    -Handler {
        param([hashtable]$c)
        # The installer can stop the VM before or during the second confirmation.
        $skipIfStopped = $c.Step.skipIfStopped -is [bool] -and $c.Step.skipIfStopped
        if ($skipIfStopped -and [string](Get-VMState -VMName $c.VMName) -eq 'stopped') { return $true }
        $text = & $c.ExpandVariable $c.Step.text $c.Vars
        $masked = ($c.Step.sensitive -and -not $c.ShowSensitive) ? '***' : $text
        $delaySeconds = ($null -ne $c.Step.delaySeconds) ? [double]$c.Step.delaySeconds : 2
        $charDelay = (Resolve-CharacterDelayMs -Context $c)
        Write-Debug "      Typing: '$masked' + Enter (charDelay=${charDelay}ms, delay ${delaySeconds}s)"
        # acknowledgeWithinSeconds: a typed command is only known to have reached
        # the guest when its console changes. The host reports keystrokes as
        # delivered even when the guest has stopped servicing its keyboard, and
        # a step that passed on that report leaves the next step to fail under
        # an unrelated label. A frame before and frames after the typing settle
        # the question within this step instead.
        $ackSeconds = if ($null -ne $c.Step.acknowledgeWithinSeconds) { [int]$c.Step.acknowledgeWithinSeconds } else { 0 }
        $before = if ($ackSeconds -gt 0) { Save-GuestConsoleFrame -Context $c -Label 'before typing' } else { $null }
        $typed = Invoke-TypeDrainEnter -Context $c -Text $text -DelaySeconds $delaySeconds -CharDelayMs $charDelay -Activity 'typeTextAndPressEnter' -ShellEscape
        if (-not $typed -and $skipIfStopped) {
            # UTM can show an unknown state during shutdown.
            return (Wait-VMStopped -Context $c -TimeoutSeconds 3 -FrameIntervalSeconds 0).Stopped
        }
        if (-not $typed -or $ackSeconds -le 0 -or -not $before) { return $typed }
        $deadline = [DateTime]::UtcNow.AddSeconds($ackSeconds)
        do {
            Start-Sleep -Seconds 1
            $after = Save-GuestConsoleFrame -Context $c -Label 'after typing'
            if ($after -and (Test-GuestConsoleFrameChanged -Before $before -After $after)) { return $true }
        } while ([DateTime]::UtcNow -lt $deadline)
        $script:Fail.StepInputLost = $true
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.m38857d4ae5' -Arguments @{ action = 'typeTextAndPressEnter'; vmName = "$($c.VMName)"; seconds = "$ackSeconds" })
        [void](Set-GuestSilenceMarker -Context $c -Source 'typeTextAndPressEnter: console did not acknowledge typed input')
        return $false
    }

Register-SequenceAction -Name 'networkRelease' -ReplaySafety 'state-changing' -HostIORequirement @('Send-VMText', 'Send-VMKey') -OcrRequired $false `
    -FailureClass 'host_io_blocked' -Severity 'soft' -SuggestedRecoveries @('retry_immediately') `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_806d3ca199c6f400') `
    -FailureLabel { param($c) "networkRelease: $($c.GuestKey)" } `
    -Handler {
        param([hashtable]$c)
        $guest = [string]$c.GuestKey
        # Ubuntu + Amazon Linux: type the release command on the guest console.
        # yuruna-network.sh is baked into the image at install time; the
        # `release` verb dispatches to network_release(), which sends a
        # DHCPRELEASE so the lease returns to the pool instead of lingering
        # until expiry. gui mode types the path; the future SSH variant will
        # connect and send the same command.
        if ($guest -match 'ubuntu|amazon') {
            $cmd = $c.Step.text `
                ? (& $c.ExpandVariable $c.Step.text $c.Vars) `
                : 'bash /usr/local/lib/yuruna/yuruna-network.sh release'
            $charDelay = (Resolve-CharacterDelayMs -Context $c)
            Write-Debug "      networkRelease: typing '$cmd' + Enter"
            $ok = Test.SequenceEngine\Send-VMText -HostPlatform $c.HostPlatform -VMName $c.VMName -Text $cmd -CharDelayMs $charDelay -ShellEscape
            if ($ok -eq $false) { return $false }
            Start-Sleep -Milliseconds 800
            return [bool](Test.SequenceEngine\Send-VMKey -HostPlatform $c.HostPlatform -VMName $c.VMName -KeyName 'Enter')
        }
        # Windows guests have no release path yet: the equivalent
        # (`ipconfig /release`) is unwired, so this stays a warned no-op.
        if ($guest -match 'windows') {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_4389a1023dafba93' -Arguments @{ guest = "$guest" })
            return $true
        }
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_b4808071c6833947' -Arguments @{ guest = "$guest" })
        return $true
    }

Register-SequenceAction -Name 'waitForText' -ReplaySafety 'observe' -HostIORequirement @() -OcrRequired $true `
    -FailureClass 'ocr_timeout' -Severity 'hard' -SuggestedRecoveries @('restart_from_snapshot','pause_and_inspect') `
    -UsesWaitSignals $true -CapturesOwnFailureScreenshot $true `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_e13f26910245761c') `
    -FailureLabel { param($c)
        $pd = Format-SequencePatternLabel -Step $c.Step -Vars $c.Vars -ExpandVariable $c.ExpandVariable
        "waitForText: `"$pd`""
    } `
    -Handler {
        param([hashtable]$c)
        $p = Resolve-WaitForTextStepParam -Context $c
        $livelockExit = $p.livelockExit
        $patternDisplay = $p.patterns -join "' | '"
        Write-Debug "      Watching screen for: '$patternDisplay' (timeout: $($p.timeout)s$(if ($p.fresh) { ', freshMatch' })$(if ($p.sinceStepStart) { ', sinceStepStart' })$(if ($p.expectBlankConsole) { ', expectBlankConsole' })$(if ($p.failurePatterns.Count) { ", $($p.failurePatterns.Count) failurePatterns" }))"
        return [bool](Wait-ForText -HostPlatform $c.HostPlatform -VMName $c.VMName -Pattern $p.patterns `
            -TimeoutSeconds $p.timeout -PollSeconds $p.poll -FreshMatch $p.fresh `
            -FreshMatchTailLines $p.tailLines -SinceStepStart:$p.sinceStepStart `
            -NoSegmentMatch:$p.noSegmentMatch -FailurePattern $p.failurePatterns `
            -ExpectBlankConsole:$p.expectBlankConsole @livelockExit)
    }

# Replay-safe despite sending a key: the nudge is a redraw Enter chosen because
# repeating it changes nothing, and the verb is built to send it on a timer.
Register-SequenceAction -Name 'waitForTextWithNudge' -ReplaySafety 'observe' -HostIORequirement @('Send-VMKey') -OcrRequired $true `
    -FailureClass 'ocr_timeout' -Severity 'hard' -SuggestedRecoveries @('restart_from_snapshot','pause_and_inspect') `
    -UsesWaitSignals $true -CapturesOwnFailureScreenshot $true `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_aedd181e3f9cf9c0') `
    -FailureLabel { param($c)
        $pd = Format-SequencePatternLabel -Step $c.Step -Vars $c.Vars -ExpandVariable $c.ExpandVariable
        "waitForTextWithNudge: `"$pd`""
    } `
    -Handler {
        param([hashtable]$c)
        $p = Resolve-WaitForTextStepParam -Context $c
        $nudgeKey = [string]$c.Step.nudgeKey
        $nudgeInterval = $c.Step.nudgeIntervalSeconds ? [int]$c.Step.nudgeIntervalSeconds : 0
        if ([string]::IsNullOrWhiteSpace($nudgeKey) -or $nudgeInterval -lt 1) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_c6fe2ea8991642c6')
            return $false
        }
        $livelockExit = $p.livelockExit
        $patternDisplay = $p.patterns -join "' | '"
        Write-Debug "      Watching screen for: '$patternDisplay' (timeout: $($p.timeout)s, nudge '$nudgeKey' every ${nudgeInterval}s$(if ($p.fresh) { ', freshMatch' })$(if ($p.sinceStepStart) { ', sinceStepStart' })$(if ($p.expectBlankConsole) { ', expectBlankConsole' })$(if ($p.failurePatterns.Count) { ", $($p.failurePatterns.Count) failurePatterns" }))"
        return [bool](Wait-ForText -HostPlatform $c.HostPlatform -VMName $c.VMName -Pattern $p.patterns `
            -TimeoutSeconds $p.timeout -PollSeconds $p.poll -FreshMatch $p.fresh `
            -FreshMatchTailLines $p.tailLines -SinceStepStart:$p.sinceStepStart `
            -NoSegmentMatch:$p.noSegmentMatch -FailurePattern $p.failurePatterns `
            -ExpectBlankConsole:$p.expectBlankConsole `
            -NudgeKey $nudgeKey -NudgeIntervalSeconds $nudgeInterval @livelockExit)
    }

Register-SequenceAction -Name 'waitForAndEnter' -ReplaySafety 'input' -HostIORequirement @('Send-VMText', 'Send-VMKey') -OcrRequired $true `
    -FailureClass 'ocr_timeout' -Severity 'hard' -SuggestedRecoveries @('restart_from_snapshot','pause_and_inspect') `
    -UsesWaitSignals $true -CapturesOwnFailureScreenshot $true `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_64d18932f8504050') `
    -FailureLabel { param($c)
        $pd = Format-SequencePatternLabel -Step $c.Step -Vars $c.Vars -ExpandVariable $c.ExpandVariable
        "waitForAndEnter: `"$pd`""
    } `
    -Handler {
        param([hashtable]$c)
        $p = Resolve-WaitForTextStepParam -Context $c
        $livelockExit = $p.livelockExit
        $patternDisplay = $p.patterns -join "' | '"
        $blindAfter = $c.Step.blindAfterSeconds ? [int]$c.Step.blindAfterSeconds : 0
        # blindAfterSeconds splits the budget: the first window is an ordinary
        # wait, and what it leaves behind decides whether the answer is worth
        # sending to a screen the pattern cannot be read off. A value that does
        # not leave a second window is the same as no value at all.
        $useBlind = ($blindAfter -gt 0 -and $blindAfter -lt $p.timeout)
        $firstWindow = $useBlind ? $blindAfter : $p.timeout
        Write-Debug "      Watching screen for: '$patternDisplay' (timeout: $($p.timeout)s$(if ($useBlind) { ", blind answer after ${blindAfter}s" }))"
        $waitStartUtc = [DateTime]::UtcNow
        # Both windows watch the same boot, so a resumed window keeps judging the
        # livelock verdict from the step's start instead of dropping what the
        # first window recorded.
        if ($livelockExit.Count) {
            $livelockExit = $livelockExit.Clone()
            $livelockExit['GuestLivelockSinceUtc'] = $waitStartUtc
        }
        $ok = Wait-ForText -HostPlatform $c.HostPlatform -VMName $c.VMName -Pattern $p.patterns `
            -TimeoutSeconds $firstWindow -PollSeconds $p.poll -FreshMatch $p.fresh `
            -FreshMatchTailLines $p.tailLines -SinceStepStart:$p.sinceStepStart `
            -NoSegmentMatch:$p.noSegmentMatch -FailurePattern $p.failurePatterns @livelockExit
        # A wait that stopped on one of its own failurePatterns read the console
        # and found a screen the step declared wrong. That is the one $false the
        # blind path must not act on: it is evidence about the screen, not the
        # absence of evidence the blind answer exists to cover.
        $matchedFailure = $null
        $livelocked = $false
        if (Get-Command Get-SequenceFailureState -ErrorAction SilentlyContinue) {
            $waitState = Get-SequenceFailureState
            $matchedFailure = $waitState.WaitForTextMatchedFailurePattern
            # A step that asked to end on a livelock wants the recovery now;
            # an answer typed into processors trapping in place lands nowhere.
            $livelocked = $livelockExit.Count -gt 0 -and [bool]$waitState.WaitForTextGuestLivelocked
        }
        if ($ok -eq $false -and $useBlind -and -not $matchedFailure -and -not $livelocked) {
            if (Invoke-BlindAnswer -Context $c -Patterns $p.patterns) { return $true }
            # The answer either was not warranted or did not land. Spend what is
            # left of the configured budget on the wait that was asked for, so a
            # guest that was merely slow still gets the time the step allows.
            # A resumed wait takes its own since-start baseline: by now the text
            # the first window looked at is screen this step arrived to rather
            # than screen it provoked, so the narrowing keeps meaning what it
            # says -- only what the guest prints from here on can match.
            $remaining = $p.timeout - [int]([DateTime]::UtcNow - $waitStartUtc).TotalSeconds
            if ($remaining -gt 0) {
                Write-Debug "      Resuming the wait for '$patternDisplay' (${remaining}s left of $($p.timeout)s)"
                $ok = Wait-ForText -HostPlatform $c.HostPlatform -VMName $c.VMName -Pattern $p.patterns `
                    -TimeoutSeconds $remaining -PollSeconds $p.poll -FreshMatch $p.fresh `
                    -FreshMatchTailLines $p.tailLines -SinceStepStart:$p.sinceStepStart `
                    -NoSegmentMatch:$p.noSegmentMatch -FailurePattern $p.failurePatterns @livelockExit
            }
        }
        if ($ok -eq $false) { return $false }

        # Some recovery waits have two successful terminal screens: the prompt
        # that needs an answer, and a later screen proving the guest is already
        # beyond that prompt. Match the latter against the same OCR frame and
        # succeed without typing into it (notably, never type "yes" at login).
        $rawSkipInput = $c.Step.skipInputPattern
        if ($null -ne $rawSkipInput) {
            [string[]]$skipInputPatterns = Expand-SequencePatternList -Raw $rawSkipInput -Vars $c.Vars -ExpandVariable $c.ExpandVariable
            $waitVerdict = Get-LastWaitVerdict
            foreach ($skipInputPattern in $skipInputPatterns) {
                if ($waitVerdict.ConsoleText -and (Test-OcrMatch -Text ([string]$waitVerdict.ConsoleText) -Pattern $skipInputPattern -NoSegmentMatch:$p.noSegmentMatch)) {
                    Write-Debug "      '$skipInputPattern' is already satisfied; skipping input"
                    return $true
                }
            }
        }
        Send-TabNavigation -Context $c
        $text = & $c.ExpandVariable $c.Step.text $c.Vars
        $masked = ($c.Step.sensitive -and -not $c.ShowSensitive) ? '***' : $text
        $delaySeconds = ($null -ne $c.Step.delaySeconds) ? [double]$c.Step.delaySeconds : 2
        $charDelay = (Resolve-CharacterDelayMs -Context $c)
        Write-Debug "      Typing: '$masked' + Enter (charDelay=${charDelay}ms, delay ${delaySeconds}s)"
        return (Invoke-TypeDrainEnter -Context $c -Text $text -DelaySeconds $delaySeconds -CharDelayMs $charDelay -Activity 'waitForAndEnter' -ShellEscape)
    }

Register-SequenceAction -Name 'passwdPrompt' -ReplaySafety 'input' -HostIORequirement @('Send-VMText', 'Send-VMKey') -OcrRequired $true `
    -FailureClass 'credential_expired' -Severity 'hard' -SuggestedRecoveries @('pause_and_inspect') `
    -UsesWaitSignals $true -CapturesOwnFailureScreenshot $true `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_a581e70e444c9b39') `
    -FailureLabel { param($c)
        $pd = Format-SequencePatternLabel -Step $c.Step -Vars $c.Vars -ExpandVariable $c.ExpandVariable
        "passwdPrompt: `"$pd`""
    } `
    -Handler {
        param([hashtable]$c)
        $p = Resolve-WaitForTextStepParam -Context $c -DefaultNoSegmentMatch
        $livelockExit = $p.livelockExit
        $patternDisplay = $p.patterns -join "' | '"
        Write-Debug "      Watching screen for: '$patternDisplay' (timeout: $($p.timeout)s$(if ($p.sinceStepStart) { ', sinceStepStart' }))"
        $ok = Wait-ForText -HostPlatform $c.HostPlatform -VMName $c.VMName -Pattern $p.patterns `
            -TimeoutSeconds $p.timeout -PollSeconds $p.poll -FreshMatch $p.fresh `
            -FreshMatchTailLines $p.tailLines -SinceStepStart:$p.sinceStepStart `
            -NoSegmentMatch:$p.noSegmentMatch -FailurePattern $p.failurePatterns @livelockExit
        if ($ok -eq $false) { $script:Fail.StepFailurePhase = 'wait'; return $false }
        Send-TabNavigation -Context $c
        $text = & $c.ExpandVariable $c.Step.text $c.Vars
        $masked = $c.ShowSensitive ? $text : '***'
        $delaySeconds = ($null -ne $c.Step.delaySeconds) ? [double]$c.Step.delaySeconds : 2
        $charDelay = (Resolve-CharacterDelayMs -Context $c)
        Write-Debug "      Typing: '$masked' + Enter (charDelay=${charDelay}ms, delay ${delaySeconds}s)"
        $typed = Invoke-TypeDrainEnter -Context $c -Text $text -DelaySeconds $delaySeconds -CharDelayMs $charDelay -Activity 'passwdPrompt'
        if (-not $typed) { $script:Fail.StepFailurePhase = 'input' }
        return $typed
    }

Register-SequenceAction -Name 'tapOn' -ReplaySafety 'input' -HostIORequirement @('Send-VMClick') -OcrRequired $true `
    -OcrEngineRequirement @('tesseract') -CapturesOwnFailureScreenshot $true `
    -FailureClass 'ocr_timeout' -Severity 'hard' -SuggestedRecoveries @('restart_from_snapshot') `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_93d8c93707d2b133') `
    -FailureLabel { param($c) "tapOn: `"$((Expand-SequencePatternList -Raw $c.Step.label -Vars $c.Vars -ExpandVariable $c.ExpandVariable) -join "' | '")`"" } `
    -Handler {
        param([hashtable]$c)
        $rawLabels = $c.Step.label
        [string[]]$labels = Expand-SequencePatternList -Raw $rawLabels -Vars $c.Vars -ExpandVariable $c.ExpandVariable
        $timeout = $c.Step.timeoutSeconds ? [int]$c.Step.timeoutSeconds : $c.DefaultTimeoutSeconds
        $poll    = $c.Step.pollSeconds    ? [int]$c.Step.pollSeconds    : $c.DefaultPollSeconds
        $offX    = $c.Step.offsetX        ? [int]$c.Step.offsetX        : 0
        $offY    = $c.Step.offsetY        ? [int]$c.Step.offsetY        : 0
        $labelDisplay = $labels -join "' | '"
        Write-Debug "      Waiting for button '$labelDisplay' (timeout: ${timeout}s)"
        $tapArguments = @{ HostPlatform = $c.HostPlatform; VMName = $c.VMName; Label = $labels
            TimeoutSeconds = $timeout; PollSeconds = $poll; OffsetX = $offX; OffsetY = $offY }
        # Taken as written, never variable-expanded; Invoke-TapOn validates
        # them and fails the step on a wrong value.
        if ($null -ne $c.Step.match) { $tapArguments.MatchMode = [string]$c.Step.match }
        if ($null -ne $c.Step.nth) { $tapArguments.Nth = $c.Step.nth }
        if ($null -ne $c.Step.click) { $tapArguments.Click = [string]$c.Step.click }
        return [bool](Invoke-TapOn @tapArguments)
    }

Register-SequenceAction -Name 'takeScreenshot' -ReplaySafety 'observe' -HostIORequirement @() -OcrRequired $false `
    -FailureClass 'instrumentation_failure' -Severity 'soft' -SuggestedRecoveries @('retry_immediately') `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_5c7b9da45b618812') `
    -Handler {
        param([hashtable]$c)
        $label = $c.Step.label ?? "step$($c.StepNum)"
        Save-DebugScreenshot -VMName $c.VMName -Label $label -OutputDir $c.ScreenshotDir | Out-Null
        return $true
    }

function Get-FetchExecutionCommand {
    <#
    .SYNOPSIS
        Applies the environment to the whole command, including compound shell input.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$CommandLine, [string]$EnvPrefix)
    $quote = [string][char]39
    $escapedQuote = $quote + [char]34 + $quote + [char]34 + $quote
    return $EnvPrefix + 'bash -c ' + $quote + $CommandLine.Replace($quote,$escapedQuote) + $quote
}

function Get-GuiFetchExecutionInput {
    <#
    .SYNOPSIS
        Stages an over-budget GUI command in bounded, verified shell input lines.
    .DESCRIPTION
        The open subshell defers all execution until its final closing line.
        Its temporary variable stays local, and the complete command's digest
        must match before eval. Existing guest bash and sha256sum are sufficient.
    #>
    [CmdletBinding()]
    [OutputType([string], [string[]])]
    param(
        [Parameter(Mandatory)][string]$CommandLine,
        [ValidateRange(240,400)][int]$MaxTypedChars = 400,
        [switch]$CompactEnvelope,
        [string]$EnvelopeDigest
    )
    if ($CompactEnvelope -and ($EnvelopeDigest -cnotmatch '^[0-9a-f]{64}$' -or $CommandLine -cnotmatch '^[A-Za-z0-9+/]+={0,2}$')) {
        throw (Format-YurunaOperatorMessage -Key 'runner.fetch_context_rejected' -Arguments @{ reason = 'YFE_GUI_ENCODING'; detail = 'YFEG1' })
    }
    if (-not $CompactEnvelope -and $CommandLine.Length -le $MaxTypedChars) { return $CommandLine }
    $quote = [string][char]39
    $escapedQuote = $quote + [char]34 + $quote + [char]34 + $quote
    $lines = [System.Collections.Generic.List[string]]::new()
    $prefix = '(unset __y;__y='
    $chunk = ''
    # Count the quoted representation, including apostrophe expansion, rather
    # than the raw substring. Include the command terminator: an Enter event
    # can be lost even when both adjacent text chunks arrive intact. Explicit
    # semicolons keep assignments and the guard separate in that case.
    $chunkBudget = 240
    foreach ($character in $CommandLine.ToCharArray()) {
        $encoded = if ([string]$character -eq $quote) { $escapedQuote } else { [string]$character }
        if ($prefix.Length + $chunk.Length + $encoded.Length + 3 -gt $chunkBudget) {
            $lines.Add($prefix + $quote + $chunk + $quote + ';')
            $prefix = '__y+='
            $chunk = ''
        }
        $chunk += $encoded
    }
    if ($chunk.Length) { $lines.Add($prefix + $quote + $chunk + $quote + ';') }
    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        $digest = [BitConverter]::ToString($sha256.ComputeHash(
            [Text.Encoding]::UTF8.GetBytes($CommandLine))).Replace('-', '').ToLowerInvariant()
    } finally { $sha256.Dispose() }
    # Encode the whole sentinel: even a nearly matching visible string can
    # trigger the existing fuzzy OCR failure monitor while the command echoes.
    $sentinelFormat = -join @($script:NonzeroScriptExitSentinel.ToCharArray() | ForEach-Object {
        '\' + [Convert]::ToString([int]$_, 8).PadLeft(3, '0')
    })
    $guard = if ($CompactEnvelope) { 'yfe --gui ' + $EnvelopeDigest + ' "$__y")' } else {
        'if [ "$(printf %s "$__y"|sha256sum --text)" = ' + $quote + $digest + '  -' + $quote +
            ' ];then eval "$__y";else printf ' + $quote + $sentinelFormat +
            ' GUI command integrity mismatch\n' + $quote + ';exit 125;fi)'
    }
    if ($guard.Length -gt $MaxTypedChars) { throw (Format-YurunaOperatorMessage -Key 'exceptions.runner_31cfbd18727596c9') }
    $lines.Add($guard)
    return $lines.ToArray()
}

function Get-GuiFetchEnvelopeInput {
    <#
    .SYNOPSIS
        Compresses one immutable context and original command without nested transport encodings.
    #>
    [CmdletBinding()]
    [OutputType([string], [object[]])]
    param([Parameter(Mandatory)]$FetchContext, [Parameter(Mandatory)][string]$CommandLine)
    if ($CommandLine.Contains([char]0)) { return }
    $commandBytes = [Text.Encoding]::UTF8.GetBytes($CommandLine)
    $contextDigest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($FetchContext.Bytes)).ToLowerInvariant()
    $header = [Text.Encoding]::ASCII.GetBytes("YFEG1`n$($FetchContext.Id)`n$($FetchContext.Bytes.Length)`n$contextDigest`n$($commandBytes.Length)`n")
    $size = $header.Length + $FetchContext.Bytes.Length + $commandBytes.Length
    if ($size -gt 65536) { return }
    $bytes = [byte[]]::new($size)
    [Array]::Copy($header, 0, $bytes, 0, $header.Length)
    [Array]::Copy($FetchContext.Bytes, 0, $bytes, $header.Length, $FetchContext.Bytes.Length)
    [Array]::Copy($commandBytes, 0, $bytes, $header.Length + $FetchContext.Bytes.Length, $commandBytes.Length)
    $digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    $buffer = [IO.MemoryStream]::new()
    try {
        $gzip = [IO.Compression.GZipStream]::new($buffer, [IO.Compression.CompressionLevel]::Optimal, $true)
        try { $gzip.Write($bytes, 0, $bytes.Length) } finally { $gzip.Dispose() }
        $encoded = [Convert]::ToBase64String($buffer.ToArray())
    } finally { $buffer.Dispose() }
    return @(Get-GuiFetchExecutionInput -CommandLine $encoded -CompactEnvelope -EnvelopeDigest $digest)
}

function Test-GuiFetchEnvelopeSupported {
    <#
    .SYNOPSIS
        Checks the running guest's launcher without discovery, key creation, or snapshot-stale memoization.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][hashtable]$Context)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $record = [ordered]@{ reasonCode='probe-error'; elapsedMs=0L; supported=$false; sshAttempted=$false; sshSucceeded=$null; exitCode=$null }
    if (-not ($Context.ContainsKey('Step') -and $Context.Step.sensitive)) { $Context.GuiCapability = $record }
    try {
        foreach ($name in 'Get-ProvenGuestAddress', 'Invoke-GuestSsh') {
            if (-not (Get-Command $name -ErrorAction SilentlyContinue)) { $record.reasonCode='probe-helper-unavailable'; return $false }
        }
        $address = Get-ProvenGuestAddress -VMName $Context.VMName
        $ip = $null
        if (-not $address) { $record.reasonCode='address-unproven'; return $false }
        if (-not [Net.IPAddress]::TryParse([string]$address, [ref]$ip) -or $ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) { $record.reasonCode='address-not-ipv4'; return $false }
        $key = Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))) 'data/ssh/yuruna_ed25519'
        if (-not (Test-Path -LiteralPath $key -PathType Leaf)) { $record.reasonCode='key-unavailable'; return $false }
        if (-not $Context.Vars.username) { $record.reasonCode='user-unavailable'; return $false }
        if ($clock.Elapsed.TotalSeconds -ge 1) { $record.reasonCode='local-budget-exhausted'; return $false }
        # One second for SSH, with the other second reserved for these local
        # prerequisites. Supplying both paths bypasses driver/IP/key setup.
        $record.sshAttempted=$true
        $result = Invoke-GuestSsh -VMName $Context.VMName -GuestKey $Context.GuestKey -User ([string]$Context.Vars.username) `
            -ResolvedAddress $address -PrivateKeyPath $key -AddressWaitSeconds 0 -TimeoutSeconds 1 -MaxCapturedChars 4096 `
            -Command '/usr/local/bin/yfe --gui-capability' -WarningAction SilentlyContinue
        $record.sshSucceeded=[bool]$result.success
        $record.exitCode=$result.exitCode -as [int]
        $record.reasonCode = if ($clock.Elapsed.TotalSeconds -ge 2) { 'probe-budget-exhausted' }
            elseif (-not $result.success) { 'ssh-failed' }
            elseif ($result.exitCode -ne 0) { 'launcher-nonzero' }
            elseif (([string]$result.output).TrimEnd("`r", "`n") -cne 'YFE_GUI_1') { 'capability-not-advertised' }
            else { 'supported' }
        $record.supported=($record.reasonCode -ceq 'supported')
        return $record.supported
    } catch { $record.reasonCode='probe-error'; return $false }
    finally { $record.elapsedMs=[long]$clock.Elapsed.TotalMilliseconds }
}

function Save-GuiFetchInputReceipt {
    <# .SYNOPSIS
        Retains bounded observations of legacy staged input apart from the rolling screen history.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Context,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Line,
        [int]$LineNumber,
        [int]$LineCount,
        [bool]$Dispatched,
        [datetime]$StartedUtc
    )
    if ($Context.Step.sensitive -or -not $Context.GuiInput -or $Context.GuiInput.format -cne 'legacy') { return }
    if ($LineNumber -gt 16 -and $LineNumber -ne $LineCount -and $Dispatched) { $Context.GuiInput.skippedCaptureCount++; return }
    $receipt = [ordered]@{
        lineNumber=$LineNumber; intendedChars=$Line.Length
        intendedSha256=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Line))).ToLowerInvariant()
        startedAtUtc=$StartedUtc.ToString('o'); dispatchedAtUtc=[datetime]::UtcNow.ToString('o'); dispatched=$Dispatched
        captureOutcome='capture-not-attempted'; capturedAtUtc=$null; framePath=$null; ocrPath=$null; frameHash=$null; openStaging=$null; transportEvents=[string[]]@()
    }
    $Context.GuiInput.receipts.Add($receipt)
    try {
        if (Get-Command Get-VncConnectionEvent -ErrorAction SilentlyContinue) {
            $receipt.transportEvents=[string[]]@(Get-VncConnectionEvent -VMName $Context.VMName -SinceUtc $StartedUtc | Select-Object -Last 16 | ForEach-Object {
                $_.Utc.ToString('HH:mm:ss.fff', [Globalization.CultureInfo]::InvariantCulture) + ' ' + $_.Kind + $(if ($_.Detail) { ' ' + $_.Detail })
            })
        }
    } catch { $receipt.transportOutcome='transport-events-unavailable' }
    try {
        if ($Context.StepInvocationId -notmatch '^[A-Za-z0-9-]{1,64}$' -or
            -not (Get-Command Get-CycleGuestDataFolder -ErrorAction SilentlyContinue)) { $receipt.captureOutcome='retention-unavailable'; return }
        $folder=Get-CycleGuestDataFolder -VMName $Context.VMName
        if (-not $folder) { $receipt.captureOutcome='retention-unavailable'; return }
        $frame=Save-GuestConsoleFrame -Context $Context -Label "GUI input line $LineNumber of $LineCount"
        if (-not $frame) { $receipt.captureOutcome='frame-unavailable'; return }
        $receipt.capturedAtUtc=[datetime]::UtcNow.ToString('o')
        [void][IO.Directory]::CreateDirectory($folder)
        $saved=Join-Path $folder ('gui-input.{0}.{1:D3}.png' -f $Context.StepInvocationId,$LineNumber)
        Copy-Item -LiteralPath $frame.Path -Destination $saved -Force -ErrorAction Stop
        $receipt.framePath=$saved
        $receipt.frameHash=[string]$frame.Hash
        $receipt.openStaging=[bool](Test-GuiFetchInputStalled -OcrTail ([string]$frame.Text))
        $sidecar=[IO.Path]::ChangeExtension([string]$frame.Path,'.txt')
        if (Test-Path -LiteralPath $sidecar -PathType Leaf) {
            $receipt.ocrPath=[IO.Path]::ChangeExtension($saved,'.txt')
            Copy-Item -LiteralPath $sidecar -Destination $receipt.ocrPath -Force -ErrorAction Stop
        }
        $receipt.captureOutcome='captured'
    } catch { $receipt.captureOutcome='capture-error'; $Context.GuiInput.captureErrorCount++ }
}

function Test-GuiFetchInputStalled {
    <#
    .SYNOPSIS
        True when a timed-out GUI fetch left its staged input open in the console.
    .DESCRIPTION
        Get-GuiFetchExecutionInput keeps a subshell open until its guard line
        arrives, so bash answers each typed line with a continuation prompt and
        the staging variable shows in the echo. A long typed line wraps, so the
        prompt is not necessarily on the last visible row. The staged state holds
        when a continuation prompt is visible and no shell prompt has appeared
        after it, because a completed guard always returns to one.
        A failure sentinel after the last continuation prompt is the guard's or
        the launcher's own answer, so the input closed even when OCR misreads
        the prompt that follows it. The typed echo cannot carry the sentinel:
        the guard spells it in octal escapes for that reason.
        This is only a screen reading. A caller that needs to act on it must
        confirm the state with the guest, which is what Get-GuiFetchPayloadState
        does.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()][string]$OcrTail)
    if ($OcrTail -notmatch '_{1,2}y\b') { return $false }
    $lastContinuation = -1
    $lastClosed = -1
    $rows = @($OcrTail -split "`r?`n")
    for ($row = 0; $row -lt $rows.Count; $row++) {
        if ($rows[$row] -match '^\s*>') { $lastContinuation = $row }
        elseif ($rows[$row] -match '\$\s*$|NONZERO\s+SCRIPT\s+EXIT') { $lastClosed = $row }
    }
    return ($lastContinuation -ge 0 -and $lastClosed -lt $lastContinuation)
}

function Get-GuiFetchEnvelopeTransfer {
    <#
    .SYNOPSIS
        What a compact GUI envelope's typed lines carry, for comparison with
        what the guest launcher received.
    .DESCRIPTION
        Reads back the base64 text between the staging assignments' quotes and
        the digest on the guard line. Returns $null for input that is not a
        compact envelope.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Line)
    if ($Line.Count -lt 2 -or $Line[-1] -cnotmatch '^yfe --gui ([0-9a-f]{64}) ') { return $null }
    $digest = $Matches[1]
    $encoded = [Text.StringBuilder]::new()
    foreach ($staged in $Line[0..($Line.Count - 2)]) {
        if ($staged -cnotmatch "^(?:\(unset __y;__y=|__y\+=)'([A-Za-z0-9+/=]*)';$") { return $null }
        [void]$encoded.Append($Matches[1])
    }
    $text = $encoded.ToString()
    return [ordered]@{
        envelopeDigest = $digest
        encodedChars   = $text.Length
        encodedSha256  = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::ASCII.GetBytes($text))).ToLowerInvariant()
        lineLengths    = [int[]]@($Line | ForEach-Object { $_.Length })
        attempts       = 0
        rejections     = [System.Collections.Generic.List[object]]::new()
        submissions    = [System.Collections.Generic.List[object]]::new()
    }
}

function Get-GuiFetchRejection {
    <#
    .SYNOPSIS
        Ask the guest whether its launcher refused this compact GUI envelope.
    .DESCRIPTION
        yfe --gui leaves a record under the envelope digest whenever it refuses
        the input, and every refusal happens before the payload runs. The record
        is read and removed in one call, so a later attempt with the same
        envelope never finds it. The payload state is then read on its own, as
        Get-GuiFetchPayloadState reads it, because only a guest with no prepared
        context and no fetch process proves that nothing ran.
        Returns $null when the guest did not answer, left no record for this
        digest, or a launcher predates the record.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([string]$VMName, [string]$GuestKey, [string]$EnvelopeDigest, [string]$ContextID)
    if ($EnvelopeDigest -cnotmatch '^[0-9a-f]{64}$') { return $null }
    $probe = 'r="$HOME/.local/state/yuruna/gui-rejection/' + $EnvelopeDigest + '"; ' +
        'if [ -f "$r" ] && [ ! -L "$r" ]; then cat -- "$r"; rm -f -- "$r"; fi'
    $result = Invoke-GuestSsh -VMName $VMName -GuestKey $GuestKey -Command $probe -TimeoutSeconds 30
    if (-not $result.success) { return $null }
    $fields = @{}
    foreach ($row in ([string]$result.output -split "`r?`n")) {
        if ($row -cmatch '^(code|receivedChars|receivedSha256)=([A-Za-z0-9_]+)$') { $fields[$Matches[1]] = $Matches[2] }
    }
    if ($fields.code -cnotmatch '^YFE_[A-Z_]{1,40}$' -or $fields.receivedChars -notmatch '^[0-9]{1,7}$') { return $null }
    return [ordered]@{
        code           = [string]$fields.code
        receivedChars  = [int]$fields.receivedChars
        receivedSha256 = if ($fields.receivedSha256 -cmatch '^[0-9a-f]{64}$') { [string]$fields.receivedSha256 } else { '' }
        payloadState   = [string](Get-GuiFetchPayloadState -VMName $VMName -GuestKey $GuestKey -ContextID $ContextID)
    }
}

function Get-GuiFetchPayloadState {
    <#
    .SYNOPSIS
        Ask the guest whether a GUI fetch's guard ever ran.
    .DESCRIPTION
        The guard prepares a context under the command id and the launcher
        removes it when it takes the context to run the payload. So a guard that
        never ran leaves no context and no fetch process, while a guard that ran
        leaves a context (not yet taken), or a running fetch process (taken). A
        launcher still unpacking a compact envelope counts as a running fetch.
        Two optional readings cover a guard that ran and is already done: given
        the step's invocation id, a payload that started reads STARTED, from the
        header its guest log opens with; given the envelope digest, a launcher
        that refused the envelope reads REJECTED, from the record it left, which
        stays in place for Get-GuiFetchRejection.
        Returns PREPARED, RUNNING, STARTED, REJECTED or NOT_PREPARED, or $null
        when the guest did not answer or an id is not one this module issues.
        Callers test for NOT_PREPARED alone, so $null never reads as a
        confirmed state.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$VMName, [string]$GuestKey, [string]$ContextID, [string]$StepInvocationID, [string]$EnvelopeDigest)
    if ($ContextID -notmatch '^[0-9a-f]{11}$') { return $null }
    if ($StepInvocationID -and $StepInvocationID -notmatch '^[A-Za-z0-9-]{1,64}$') { return $null }
    if ($EnvelopeDigest -and $EnvelopeDigest -cnotmatch '^[0-9a-f]{64}$') { return $null }
    $checks = [System.Collections.Generic.List[string]]::new()
    if ($EnvelopeDigest) { $checks.Add('[ -f "$HOME/.local/state/yuruna/gui-rejection/' + $EnvelopeDigest + '" ]; then echo REJECTED') }
    $checks.Add('[ -e "$HOME/.local/state/yuruna/fetch-context/' + $ContextID + '" ]; then echo PREPARED')
    # Bracketed first letters keep pgrep from matching this probe's own command line.
    $checks.Add('pgrep -f "[f]etch-and-execute|[y]uruna-fetch-context|[y]fe --gui" >/dev/null 2>&1; then echo RUNNING')
    if ($StepInvocationID) {
        $checks.Add('grep -qxF "# stepInvocationId: ' + $StepInvocationID + '" /tmp/yuruna-last-fetch-and-execute.log 2>/dev/null; then echo STARTED')
    }
    $probe = 'if ' + ($checks -join '; elif ') + '; else echo NOT_PREPARED; fi'
    $result = Invoke-GuestSsh -VMName $VMName -GuestKey $GuestKey -Command $probe -TimeoutSeconds 30
    if (-not $result.success) { return $null }
    $state = ([string]$result.output).Trim()
    if ($state -in @('PREPARED', 'RUNNING', 'STARTED', 'REJECTED', 'NOT_PREPARED')) { return $state }
    return $null
}

function Get-GuiFetchGuardAnswer {
    <#
    .SYNOPSIS
        Ask the guest up to three times, a probe interval apart, whether a GUI
        fetch's guard ran, and stop at the first answer other than NOT_PREPARED.
    .DESCRIPTION
        Adds each answer to -Answers, prefixed with the -Clock reading when it
        arrived. Returns the last answer, or $null when the guest did not answer.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][hashtable]$Context,
        [Parameter(Mandatory)][string]$ContextID,
        [Parameter(Mandatory)][Diagnostics.Stopwatch]$Clock,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Answers
    )
    $answer = $null
    for ($probe = 1; $probe -le 3; $probe++) {
        if ($probe -gt 1) { Start-Sleep -Seconds $script:GuiFetchSubmissionProbeSeconds }
        $answer = Get-GuiFetchPayloadState -VMName $Context.VMName -GuestKey $Context.GuestKey -ContextID $ContextID `
            -StepInvocationID ([string]$Context.StepInvocationId) -EnvelopeDigest ([string]$Context.GuiTransfer.envelopeDigest)
        $Answers.Add($Clock.Elapsed.TotalSeconds.ToString('0.0', [Globalization.CultureInfo]::InvariantCulture) + 's ' + ($answer ?? 'unanswered'))
        if ($answer -ne 'NOT_PREPARED') { break }
    }
    return $answer
}

function Confirm-GuiFetchSubmission {
    <#
    .SYNOPSIS
        Right after a GUI fetch's guard line, ask the guest whether the guard
        ran, and press Enter once more when it plainly did not.
    .DESCRIPTION
        A key the host sent can still be lost before the guest reads it, and the
        guard runs only once its Enter arrives. A lost Enter leaves the staged
        subshell open with nothing running, and the completion wait could only
        time out on it. The guest is asked three times, a few seconds apart,
        because bash may still be reading the line. Enter is pressed again only
        when every answer says the guard never ran -- no rejection record, no
        context, no launcher or fetch process, no log for this step -- and the
        console still shows the open subshell, so the key can only reach the
        staged line. No answer, any other answer, or a console that shows
        something else leaves the step as it is, and Enter is pressed again at
        most once.
        The record names each answer with its time since the guard's Enter, the
        outcome, and the VNC connection events since the attempt began typing.
    .OUTPUTS
        [System.Collections.Specialized.OrderedDictionary]
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][hashtable]$Context,
        [Parameter(Mandatory)][string]$ContextID,
        [int]$Attempt = 1,
        [DateTime]$TypingStartedUtc = [DateTime]::UtcNow
    )
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $record = [ordered]@{
        attempt         = $Attempt
        outcome         = ''
        enterResent     = $false
        probes          = [System.Collections.Generic.List[string]]::new()
        transportEvents = [string[]]@()
    }
    $state = Get-GuiFetchGuardAnswer -Context $Context -ContextID $ContextID -Clock $clock -Answers $record.probes
    if ($state -ne 'NOT_PREPARED') {
        $record.outcome = if ($state) { $state.ToLowerInvariant() } else { 'unanswered' }
    } else {
        $frame = Save-GuestConsoleFrame -Context $Context -Label 'guard submission check'
        if (-not $frame) { $record.outcome = 'console-unread' }
        elseif (-not (Test-GuiFetchInputStalled -OcrTail ([string]$frame.Text))) { $record.outcome = 'console-not-staged' }
        else {
            $waited = $clock.Elapsed.TotalSeconds.ToString('0.0', [Globalization.CultureInfo]::InvariantCulture)
            Write-Warning "      fetchAndExecute: the guard has not run $waited s after its Enter and the console still shows the staged input; pressing Enter once more."
            if (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue) {
                Send-CycleEventSafely -EventRecord @{
                    timestamp   = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                    event       = 'retry_attempt'
                    stack       = 'gui-submission'
                    attempt     = 1
                    maxAttempts = 1
                    description = [string]$Context.Description
                    vmName      = [string]$Context.VMName
                    reason      = "guard not run $waited s after its Enter; staged input still on the console"
                    ok          = $false
                }
            }
            $record.enterResent = $true
            if (-not (Test.SequenceEngine\Send-VMKey -HostPlatform $Context.HostPlatform -VMName $Context.VMName -KeyName 'Enter')) {
                $record.outcome = 'resend-failed'
            } else {
                $state = Get-GuiFetchGuardAnswer -Context $Context -ContextID $ContextID -Clock $clock -Answers $record.probes
                $record.outcome = 'resent-then-' + $(if ($state) { $state.ToLowerInvariant() } else { 'unanswered' })
            }
            Write-Warning "      fetchAndExecute: after Enter was pressed once more: $($record.outcome) ($($record.probes[-1]))."
        }
    }
    if (Get-Command Get-VncConnectionEvent -ErrorAction SilentlyContinue) {
        $record.transportEvents = [string[]]@(Get-VncConnectionEvent -VMName $Context.VMName -SinceUtc $TypingStartedUtc | ForEach-Object {
            $_.Utc.ToString('HH:mm:ss.fff', [Globalization.CultureInfo]::InvariantCulture) + ' ' + $_.Kind + $(if ($_.Detail) { ' ' + $_.Detail })
        })
    }
    return $record
}

# Per process and commit: an archive is built to be hashed, which takes seconds,
# and every update script a cycle launches names the same commits.
$script:FetchArchiveDigest = @{}

function Get-FetchArchiveField {
    <#
    .SYNOPSIS
        The commit and archive digest of each tree the host serves to an update
        script: the framework, and the project when it is a checkout of its own.
    .DESCRIPTION
        The digest is of the archive Export-YurunaGitArchive builds for the
        commit, which is the one the host service sends for ?commit=. A tree
        whose digest cannot be built is left out with a warning, and the script
        then unpacks that archive unchecked, as before.
    .OUTPUTS
        [ordered] context field names to values.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][string]$RepoRoot)
    $result = [ordered]@{}
    if (-not (Get-Command Get-YurunaGitArchiveDigest -ErrorAction SilentlyContinue)) {
        Import-Module (Join-Path $PSScriptRoot 'Test.HostGit.psm1') -Global -DisableNameChecking -ErrorAction SilentlyContinue
    }
    if (-not (Get-Command Get-YurunaGitArchiveDigest -ErrorAction SilentlyContinue)) { return $result }
    $archives = @(
        @{ Prefix = 'E_ARCHIVE'; Directory = $RepoRoot; Exclude = @(Get-YurunaFrameworkArchiveExcludePath) }
        @{ Prefix = 'E_PROJECT_ARCHIVE'; Directory = (Join-Path $RepoRoot 'data/work/project'); Exclude = @() }
    )
    foreach ($archive in $archives) {
        # The project route serves only a checkout of its own; git would
        # otherwise answer for the framework checkout around it.
        if (-not (Test-Path -LiteralPath (Join-Path $archive.Directory '.git'))) { continue }
        $head = & git -C $archive.Directory rev-parse HEAD 2>$null
        $commit = if ($LASTEXITCODE -eq 0) { ([string]$head).Trim() } else { '' }
        if ($commit -cnotmatch '^[0-9a-f]{40}$') { continue }
        $key = "$($archive.Directory)|$commit"
        if (-not $script:FetchArchiveDigest.ContainsKey($key)) {
            $digest = [string](Get-YurunaGitArchiveDigest -RepoDir $archive.Directory -Commit $commit -ExcludePath $archive.Exclude)
            if ($digest -cnotmatch '^[0-9a-f]{64}$') {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.fetch_archive_digest_unavailable' -Arguments @{ repoDir = "$($archive.Directory)"; commit = "$commit" })
                continue
            }
            $script:FetchArchiveDigest[$key] = $digest
        }
        $result["$($archive.Prefix)_COMMIT"] = $commit
        $result["$($archive.Prefix)_SHA"] = $script:FetchArchiveDigest[$key]
    }
    return $result
}

function Get-FetchExecutionContext {
    <#
    .SYNOPSIS
        Builds one immutable, integrity-bound context for console and SSH fetches.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Context,
        [Parameter(Mandatory)][string]$CommandLine,
        [switch]$Compress
    )
    $Context.FetchExecutionPath = $null
    $Context.Remove('CheckpointSourceStepInvocationId')
    $Context.Remove('CheckpointSourceSequenceInvocationId')
    if (-not $script:FetchContextIds) {
        $script:FetchContextIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    }
    $random = [byte[]]::new(6)
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($random) } finally { $rng.Dispose() }
    $id = [BitConverter]::ToString($random).Replace('-', '').ToLowerInvariant().Substring(0, 11)
    if (-not $script:FetchContextIds.Add($id)) {
        throw (Format-YurunaOperatorMessage -Key 'runner.fetch_context_rejected' -Arguments @{ reason = 'YFE_CONTEXT_COLLISION'; detail = $id })
    }

    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        $commandDigest = [BitConverter]::ToString($sha256.ComputeHash([Text.Encoding]::UTF8.GetBytes($CommandLine))).Replace('-', '').ToLowerInvariant()
    } finally { $sha256.Dispose() }
    $fields = [ordered]@{
        id = $id
        cmd_sha = $commandDigest
        EXEC_KEEP_PROFILE = if ($Context.Step.sensitive) { '0' } else { '1' }
    }
    if ($Context.Step.sensitive) {
        $fields['EXEC_PROFILE'] = '0'
        $fields['EXEC_RECORDER'] = '0'
    } elseif ($Context.VMName -and (Get-Command Get-CycleGuestDataFolder -ErrorAction SilentlyContinue)) {
        try {
            $folder = Get-CycleGuestDataFolder -VMName $Context.VMName
            if ($folder) {
                $cycle = Split-Path -Leaf (Split-Path -Parent $folder)
                $guest = Split-Path -Leaf $folder
                if ($cycle -match '^[A-Za-z0-9_.-]+$' -and $cycle -notmatch '\.\.' -and
                    $guest -match '^[A-Za-z0-9_.-]+$' -and $guest -notmatch '\.\.' -and
                    $Context.StepInvocationId -match '^[A-Za-z0-9-]{1,64}$') {
                    $fileName = "execution.system.diagnostic.$($Context.StepInvocationId).txt"
                    # The guest already resolved its host while fetching the payload;
                    # a relative path avoids another potentially blocking driver call.
                    $fields['E_RECORDER_PATH'] = "diagnostics/$cycle/$guest/$fileName"
                    $Context.RecorderArtifactPath = Join-Path $folder $fileName
                }
            }
        } catch { Write-Verbose "Guest recorder upload unavailable: $($_.Exception.Message)" }
    }
    foreach ($entry in @(@('E_SI', $Context.StepInvocationId), @('E_QI', $Context.SequenceInvocationId))) {
        if ([string]$entry[1] -match '^[A-Za-z0-9-]{1,64}$') { $fields[$entry[0]] = [string]$entry[1] }
    }

    $matched = [regex]::Match($CommandLine, 'fetch-and-execute\.sh\s+(\S+)')
    if ($matched.Success) {
        $rel = ($matched.Groups[1].Value -split '\?', 2)[0]
        if ([string]::IsNullOrWhiteSpace($rel) -or $rel -notmatch '^[A-Za-z0-9_./-]+$' -or
            $rel -match '(^|/)\.\.?(/|$)' -or [IO.Path]::IsPathRooted($rel)) {
            throw (Format-YurunaOperatorMessage -Key 'runner.fetch_context_rejected' -Arguments @{ reason = 'YFE_CONTEXT_PATH'; detail = "$rel" })
        }
        $root = [string]$Context.RepoRoot
        if ([string]::IsNullOrWhiteSpace($root)) {
            throw (Format-YurunaOperatorMessage -Key 'runner.fetch_context_rejected' -Arguments @{ reason = 'YFE_REPO_ROOT_MISSING'; detail = 'RepoRoot' })
        }
        $full = Join-Path $root $rel
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
            throw (Format-YurunaOperatorMessage -Key 'runner.fetch_context_rejected' -Arguments @{ reason = 'YFE_PAYLOAD_MISSING'; detail = "$rel" })
        }
        $retryLib = Join-Path $root 'framework/automation/yuruna-retry.sh'
        if (-not (Test-Path -LiteralPath $retryLib -PathType Leaf)) {
            throw (Format-YurunaOperatorMessage -Key 'runner.fetch_context_rejected' -Arguments @{ reason = 'YFE_RETRY_LIB_MISSING'; detail = "$retryLib" })
        }
        $fields['rel'] = $rel
        $Context.FetchExecutionPath = $rel
        $fields['EXEC_REQUIRE_SHA256'] = '1'
        $fields['E_SHA'] = (Get-FileHash -LiteralPath $full -Algorithm SHA256).Hash.ToLowerInvariant()
        $fields['E_RETRY_SHA'] = (Get-FileHash -LiteralPath $retryLib -Algorithm SHA256).Hash.ToLowerInvariant()
        $source = Get-YurunaGitHubSource -RepoRoot $root
        if ($source.Repo -and $source.Ref) {
            $fields['E_FB_REPO'] = [string]$source.Repo
            $fields['E_FB_REF'] = [string]$source.Ref
            if (-not $rel.StartsWith('data/work/project/', [StringComparison]::Ordinal) -and
                -not (Test-YurunaFileMatchesHead -RepoRoot $root -RelativePath $rel)) {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_d9b7f7780d748cd8' -Arguments @{ rel = "$rel" })
            }
        } else {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_f1e69844d12e14d2' -Arguments @{ repoRoot = "$root" })
        }
        if ($rel.StartsWith('data/work/project/', [StringComparison]::Ordinal)) {
            # Git searches parent directories. A plain project folder must not
            # inherit the framework remote and HEAD as its fallback identity.
            $projectRoot = [IO.Path]::GetFullPath((Join-Path $root 'data/work/project'))
            $projectTop = & git -C $projectRoot rev-parse --show-toplevel 2>$null
            $pathComparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
            $ownCheckout = $LASTEXITCODE -eq 0 -and $projectTop -and [string]::Equals(
                [IO.Path]::GetFullPath(([string]$projectTop).Trim()).TrimEnd([char[]]'\/'),
                $projectRoot.TrimEnd([char[]]'\/'), $pathComparison)
            # A framework clone URL in project configuration cannot prove where
            # the project's commit lives; only its checkout remote can do that.
            $projectRemote = if ($ownCheckout) { ConvertTo-GitHubRepoSlug -Url (Get-YurunaCheckoutRemoteUrl -RepoRoot $projectRoot) } else { '' }
            $projectSource = if ($projectRemote) { Get-YurunaGitHubSource -RepoRoot $projectRoot } else { $null }
            if ($projectSource -and $projectSource.Repo -cmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' -and
                $projectSource.Ref -cmatch '^[0-9a-f]{40}$') {
                $fields['E_PROJECT_REPO'] = [string]$projectSource.Repo
                $fields['E_PROJECT_REF'] = [string]$projectSource.Ref
                if (-not (Test-YurunaFileMatchesHead -RepoRoot $projectRoot -RelativePath $rel.Substring('data/work/project/'.Length))) {
                    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_d9b7f7780d748cd8' -Arguments @{ rel = "$rel" })
                }
            } else {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_f1e69844d12e14d2' -Arguments @{ repoRoot = "$projectRoot" })
            }
        }
        if ($rel -like 'framework/guest/*.update.sh') {
            # See https://yuruna.link/42fa6f45-0005
            # An update script unpacks the framework and project trees; these
            # let it check them the way E_SHA lets the launcher check the script.
            $archiveFields = Get-FetchArchiveField -RepoRoot $root
            foreach ($name in $archiveFields.Keys) { $fields[$name] = $archiveFields[$name] }
        }
    }

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('YFE1')
    foreach ($key in $fields.Keys) {
        $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$fields[$key]))
        $lines.Add("$key=$encoded")
    }
    $bytes = [Text.Encoding]::UTF8.GetBytes(($lines -join "`n") + "`n")
    if ($bytes.Length -gt 4096) {
        throw (Format-YurunaOperatorMessage -Key 'runner.fetch_context_rejected' -Arguments @{ reason = 'YFE_CONTEXT_SIZE'; detail = "$($bytes.Length)/4096" })
    }
    $sha256 = [Security.Cryptography.SHA256]::Create()
    try { $digest = [BitConverter]::ToString($sha256.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant() }
    finally { $sha256.Dispose() }
    $prefix = "yfe $id "
    if ($prefix.Length -ne 16) {
        throw (Format-YurunaOperatorMessage -Key 'runner.fetch_context_rejected' -Arguments @{ reason = 'YFE_PREFIX_LENGTH'; detail = "$($prefix.Length)/16" })
    }
    $launch = Get-FetchExecutionCommand -CommandLine $CommandLine -EnvPrefix $prefix
    $encodedContext = [Convert]::ToBase64String($bytes)
    $prepare = "printf '%s' '$encodedContext' | yfe --prepare $id $($bytes.Length) $digest"
    if ($Compress) {
        # Console input pays per character and per drained line. Compress the
        # transport only; the seeded launcher still verifies the original byte
        # count, full SHA-256 digest, field allowlist, and command binding. The
        # Linux guests already provide gzip and GNU base64 for their bootstrap.
        $buffer = [IO.MemoryStream]::new()
        try {
            $gzip = [IO.Compression.GZipStream]::new($buffer, [IO.Compression.CompressionLevel]::Optimal, $true)
            try { $gzip.Write($bytes, 0, $bytes.Length) } finally { $gzip.Dispose() }
            $compressedContext = [Convert]::ToBase64String($buffer.ToArray())
        } finally { $buffer.Dispose() }
        # gzip can emit all bytes before reporting a corrupt footer. Preserve
        # upstream failures without changing the payload shell's options.
        $compressedPrepare = "(set -o pipefail; printf '%s' '$compressedContext' | base64 -d | gzip -dc | base64 -w0 | yfe --prepare $id $($bytes.Length) $digest)"
        if ($compressedPrepare.Length -lt $prepare.Length) { $prepare = $compressedPrepare }
    }
    $sentinelOctal = -join @($script:NonzeroScriptExitSentinel.ToCharArray() | ForEach-Object {
        '\' + [Convert]::ToString([int]$_, 8).PadLeft(3, '0')
    })
    $combined = "if $prepare; then $launch; else printf '%b\n' '$sentinelOctal'; exit 125; fi"
    return [pscustomobject]@{
        Id = $id
        Prefix = $prefix
        Launch = $launch
        Preparation = $prepare
        Command = $combined
        Fields = $fields
        Bytes = $bytes
    }
}

function Save-FetchExecutionEvidence {
    <#
    .SYNOPSIS
        Records capture outcomes and collects traces before the guest log is reused.
    .PARAMETER PublishRetryMarker
        Publish the guest retry records of a step that passed from the execution
        log this capture read. The console verb passes it: its output reaches
        the host only through that log, while the SSH verbs publish the records
        from their output, and the runner's failure path publishes a failed
        step's records from the log it reads.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Context,
        [bool]$Succeeded,
        [double]$ElapsedSeconds,
        [switch]$PublishRetryMarker
    )
    $Context.ExecutionProfile = @{ diagnosticOutcome='skipped'; reasonCode='fast-success'; outPath=$null }
    if ($Context.Step.sensitive) { $Context.ExecutionProfile.reasonCode='sensitive-step'; return }
    if ($Context.GuiInput) {
        try {
            if ($Context.GuiInput.startedAtUtc -and (Get-Command Get-VncConnectionEvent -ErrorAction SilentlyContinue)) {
                $Context.GuiInput.transportEvents=[string[]]@(Get-VncConnectionEvent -VMName $Context.VMName -SinceUtc (([datetime]$Context.GuiInput.startedAtUtc).ToUniversalTime()) | Select-Object -Last 64 | ForEach-Object {
                    $_.Utc.ToString('HH:mm:ss.fff', [Globalization.CultureInfo]::InvariantCulture) + ' ' + $_.Kind + $(if ($_.Detail) { ' ' + $_.Detail })
                })
            }
        } catch { $Context.GuiInput.transportOutcome='transport-events-unavailable' }
        $Context.ExecutionProfile.guiInput=$Context.GuiInput
    }
    if ($Succeeded -and $ElapsedSeconds -lt 60) { return }
    $sourceID = if ($Context.CheckpointSourceStepInvocationId) { $Context.CheckpointSourceStepInvocationId } else { $Context.StepInvocationId }
    if ($sourceID -notmatch '^[A-Za-z0-9-]{1,64}$') { $Context.ExecutionProfile.reasonCode='invalid-invocation-id'; return }
    $captureClock = [System.Diagnostics.Stopwatch]::StartNew()
    $folder = $null
    try {
        if (-not (Get-Command Save-GuestExecutionProfile -ErrorAction SilentlyContinue)) {
            Import-Module (Join-Path $PSScriptRoot 'Test.Diagnostic.psm1') -Global -ErrorAction Stop
        }
        $folder = Get-CycleGuestDataFolder -VMName $Context.VMName
        if (-not $folder) {
            $Context.ExecutionProfile = @{ diagnosticOutcome='unavailable'; reasonCode='cycle-folder-unavailable'; outPath=$null }
            return
        }
        $identity = @{}
        if ($Context.FetchExecutionPath) {
            $identity.ScriptPath = $Context.FetchExecutionPath
            $identity.SequenceInvocationId = if ($Context.CheckpointSourceStepInvocationId) {
                $Context.CheckpointSourceSequenceInvocationId
            } else { $Context.SequenceInvocationId }
        }
        $Context.ExecutionProfile = Save-GuestExecutionProfile -VMName $Context.VMName -GuestKey $Context.GuestKey `
            -OutputFolder $folder -StepInvocationID $sourceID -TimeoutSeconds 20 -Variables $Context.Vars @identity
        if ($PublishRetryMarker -and $Succeeded -and $Context.ExecutionProfile.outPath) {
            try {
                # The capture holds the execution log, then the command profile
                # and the recorder's samples, which are not the payload's output.
                $captured = [IO.File]::ReadAllText([string]$Context.ExecutionProfile.outPath)
                $executionLog = ($captured -split '(?m)^--- YURUNA (?:COMMAND PROFILE|RECORDER EVIDENCE)', 2)[0]
                $null = Publish-GuestRetryMarker -Output $executionLog -FromExecutionLog -GuestKey $Context.GuestKey `
                    -VMName $Context.VMName -StepInvocationID $sourceID
            } catch { Write-Verbose "Guest retry records not published: $($_.Exception.Message)" }
        }
    } catch {
        $captureReason = if (Get-Command Protect-GuestEvidenceText -ErrorAction SilentlyContinue) {
            Protect-GuestEvidenceText -Text $_.Exception.Message -Variables $Context.Vars
        } else { 'Execution profile capture could not complete.' }
        $Context.ExecutionProfile = @{ diagnosticOutcome='unavailable'; reasonCode='profile-capture-error'; outPath=$null
            reason=$captureReason; stepInvocationId=$sourceID; sshResponsive=$false }
        Write-Verbose "Execution profile capture unavailable: $captureReason"
    } finally {
        $Context.EvidenceCaptureDurationMs = [long]$captureClock.Elapsed.TotalMilliseconds
        if ($Context.GuiInput) { $Context.ExecutionProfile.guiInput=$Context.GuiInput }
        if ($folder) {
            try {
                $artifact = Join-Path $folder "execution.system.diagnostic.$sourceID.txt"
                $recorder = @{ diagnosticOutcome='unavailable'; outPath=$null; reasonCode='recorder-not-uploaded' }
                if (Test-Path -LiteralPath $artifact -PathType Leaf) {
                    $reader = [IO.StreamReader]::new($artifact)
                    try { $buffer=[char[]]::new(8192); $length=$reader.Read($buffer,0,$buffer.Length); $header=[string]::new($buffer,0,$length) }
                    finally { $reader.Dispose() }
                    if ($header -match "(?m)^stepInvocationId=$([regex]::Escape($sourceID))\r?`$") {
                        $recorder.diagnosticOutcome='partial'; $recorder.outPath=$artifact; $recorder.reasonCode='recorder-upload-retained'
                        if ($header -match '(?m)^heartbeatUtc=([^\r\n]+)') {
                            $recorder.heartbeatUtc=$Matches[1]
                            $stamp=[datetimeoffset]::MinValue
                            if ([datetimeoffset]::TryParse($recorder.heartbeatUtc,[ref]$stamp)) {
                                $recorder.heartbeatAgeSeconds=[math]::Max(0,([datetimeoffset]::UtcNow-$stamp).TotalSeconds)
                            }
                        }
                        # The retained samples carry the guest's clocks and per-CPU
                        # accounting; a jump there is the one reading that says the
                        # guest's own time base moved, which nothing host-side sees.
                        if (Get-Command Get-GuestRecorderClockAnalysis -ErrorAction SilentlyContinue) {
                            $recorder.clockAnalysis=Get-GuestRecorderClockAnalysis -Path $artifact
                        }
                        # How long the guest stalled on I/O and how slow its
                        # disks' writes and flushes were, interval by interval;
                        # without it a step that failed on a write's timeout
                        # reads as the timeout alone.
                        if (Get-Command Get-GuestRecorderIOAnalysis -ErrorAction SilentlyContinue) {
                            $recorder.ioAnalysis=Get-GuestRecorderIOAnalysis -Path $artifact
                        }
                        # The first stall report the guest froze during the step,
                        # read the way the host reads the serial console.
                        if (Get-Command Get-GuestRecorderKernelStall -ErrorAction SilentlyContinue) {
                            $kernelStall=Get-GuestRecorderKernelStall -Path $artifact
                            if ($kernelStall) { $recorder.kernelStall=$kernelStall }
                        }
                    } else { $recorder.reasonCode='recorder-invocation-mismatch' }
                }
                $Context.ExecutionProfile.recorder=$recorder
                # What was typed and what the guest launcher said it received:
                # the only transfer evidence when the payload never ran.
                if ($Context.GuiTransfer) { $Context.ExecutionProfile.guiTransfer=$Context.GuiTransfer }
                $manifestPath = Join-Path $folder "fetch-and-execute.$sourceID.evidence.json"
                [IO.File]::WriteAllText($manifestPath,($Context.ExecutionProfile | ConvertTo-Json -Depth 5))
            } catch { Write-Verbose "Execution evidence manifest unavailable: $($_.Exception.Message)" }
        }
    }
}

# See https://yuruna.link/4213a0b3-015c
Register-SequenceAction -Name 'fetchAndExecute' -ReplaySafety 'state-changing' -HostIORequirement @('Send-VMText', 'Send-VMKey') -OcrRequired $true `
    -FailureClass 'wait_timeout' -Severity 'hard' -SuggestedRecoveries @('retry_with_backoff','pause_and_inspect') `
    -CapturesOwnFailureScreenshot $true `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_d1d328d999fc31cf') `
    -FailureLabel { param($c) if ($c.Step.sensitive) { return 'fetchAndExecute: "***"' }; "fetchAndExecute: `"$(& $c.ExpandVariable $c.Step.text $c.Vars)`"" } `
    -Handler {
        param([hashtable]$c)
        $text = & $c.ExpandVariable $c.Step.text $c.Vars
        $executionClock = [System.Diagnostics.Stopwatch]::StartNew()
        $executionSucceeded = $false
        $c.GuiTransfer = $null
        $c.GuiInput = $null
        $c.GuiCapability = $null
        $script:Fail.StepLauncherRejection = $null
        $script:Fail.StepAptUpdateStall = $null
        try {
        $timeout = $c.Step.timeoutSeconds ? [int]$c.Step.timeoutSeconds : $c.DefaultTimeoutSeconds
        $fetchContext = Get-FetchExecutionContext -Context $c -CommandLine $text -Compress
        $originalCommand = $text
        $text = $fetchContext.Command
        $typedCommands = @(Get-GuiFetchExecutionInput -CommandLine $text -MaxTypedChars $script:FetchExecuteTypedCharWarn)
        $compactInput = @(Get-GuiFetchEnvelopeInput -FetchContext $fetchContext -CommandLine $originalCommand)
        $legacyChars = ($typedCommands | Measure-Object -Property Length -Sum).Sum
        $compactChars = ($compactInput | Measure-Object -Property Length -Sum).Sum
        $compactCheaper=($compactInput.Count -gt 0 -and $compactInput.Count -le $typedCommands.Count -and $compactChars -lt $legacyChars)
        $selectionReason = if ($compactInput.Count -eq 0) { 'compact-not-built' } elseif (-not $compactCheaper) { 'compact-not-cheaper' } else { 'capability-unsupported' }
        if ($compactCheaper -and
            (Test-GuiFetchEnvelopeSupported -Context $c)) {
            $typedCommands = $compactInput
            $c.GuiTransfer = Get-GuiFetchEnvelopeTransfer -Line $typedCommands
            $selectionReason='compact-selected'
        }
        if (-not $c.Step.sensitive) {
            # GuiTransfer controls compact retries. Observations use their own
            # record so collecting them never authorizes another dispatch.
            $c.GuiInput=[ordered]@{
                format=$(if ($selectionReason -ceq 'compact-selected') { 'compact' } elseif ($typedCommands.Count -eq 1) { 'single' } else { 'legacy' })
                selectionReason=$selectionReason; contextId=$fetchContext.Id; capability=$c.GuiCapability; startedAtUtc=$null
                lineCount=$typedCommands.Count; skippedCaptureCount=0; captureErrorCount=0; receipts=[Collections.Generic.List[object]]::new()
                transportEvents=[string[]]@(); payloadState=$null
            }
        }
        if ($typedCommands.Count -gt 1) {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_0ed289c55b84fcb5' -Arguments @{ length = "$($text.Length)"; count = "$($typedCommands.Count)" })
        }
        $delaySeconds = ($null -ne $c.Step.delaySeconds) ? [double]$c.Step.delaySeconds : 2
        $charDelay = (Resolve-CharacterDelayMs -Context $c)
        if (-not $c.Step.sensitive) { Write-Debug "      fetchAndExecute: command '$($fetchContext.Launch)'" }
        # A compact envelope that the launcher refused as damaged in transit is
        # typed once more: the refusal comes before the payload runs, and the
        # guest's own record of it, with no prepared context and no fetch
        # process, proves nothing ran. If the legacy guard stops the input
        # before eval, the handler sends the same lines again one time.
        # Any other failure is never retyped.
        $attemptLimit = if ($c.GuiTransfer -or $typedCommands.Count -gt 1) { 2 } else { 1 }
        $attemptLines = $typedCommands
        for ($attempt = 1; $attempt -le $attemptLimit; $attempt++) {
        if ($c.GuiTransfer) { $c.GuiTransfer.attempts = $attempt }
        $typingStartedUtc = [DateTime]::UtcNow
        if ($c.GuiInput -and -not $c.GuiInput.startedAtUtc) { $c.GuiInput.startedAtUtc=$typingStartedUtc.ToString('o') }
        $inputIndex = 0
        foreach ($typedCommand in $attemptLines) {
            if ($typedCommand.Length -gt $script:FetchExecuteTypedCharWarn) {
                throw (Format-YurunaOperatorMessage -Key 'runner.fetch_context_rejected' -Arguments @{ reason = 'YFE_PHYSICAL_SEND_LIMIT'; detail = "$($typedCommand.Length)/$($script:FetchExecuteTypedCharWarn)" })
            }
            if ($executionClock.Elapsed.TotalSeconds -ge $timeout) {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.fetch_context_deadline' -Arguments @{ timeoutSeconds = "$timeout" })
                return $false
            }
            # Intermediate lines only assemble data in a deferred subshell, so
            # they need no settle between them. UTM is the exception: it types
            # each line through its own osascript call. Continuation lines must
            # reach the shell literally, so only a single send is shell-escaped.
            # See https://yuruna.link/428e4df6-0014
            $settleBetweenLines = $c.HostPlatform -eq 'host.macos.utm'
            $drainSeconds = if ($null -eq $c.Step.delaySeconds -and $inputIndex -lt $attemptLines.Count - 1 -and -not $settleBetweenLines) { 0 } else { $delaySeconds }
            $lineStartedUtc=[datetime]::UtcNow
            $dispatched=Invoke-TypeDrainEnter -Context $c -Text $typedCommand -DelaySeconds $drainSeconds -CharDelayMs $charDelay -Activity 'fetchAndExecute' -ShellEscape:($typedCommands.Count -eq 1)
            try {
                Save-GuiFetchInputReceipt -Context $c -Line $typedCommand -LineNumber ($inputIndex+1) -LineCount $attemptLines.Count -Dispatched ([bool]$dispatched) -StartedUtc $lineStartedUtc
            } catch { if ($c.GuiInput) { $c.GuiInput.captureErrorCount++ } }
            if (-not $dispatched) { return $false }
            $inputIndex++
        }
        $waitPattern = & $c.ExpandVariable $c.Step.waitPattern $c.Vars
        if ([string]::IsNullOrWhiteSpace($waitPattern)) {
            # fetchAndExecute REQUIRES a waitPattern (the completion marker). An empty/missing one
            # makes Wait-ForText poll @('') -- which either "matches" any frame (false pass) or
            # burns the full timeout. Fail fast with a clear message instead.
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_64c3f8a2035c9363')
            return $false
        }
        $poll    = $c.Step.pollSeconds    ? [int]$c.Step.pollSeconds    : $c.DefaultPollSeconds
        $failPatterns = @()
        $rawFail = $c.Step.failurePatterns
        if ($null -ne $rawFail) {
            # Same string-or-array shape every other pattern-bearing verb
            # accepts, so `failurePatterns` means one thing across the schema
            # rather than one thing here and another everywhere else.
            $failPatterns = Expand-SequencePatternList -Raw $rawFail -Vars $c.Vars -ExpandVariable $c.ExpandVariable
        } else {
            # See https://yuruna.link/4213a0b3-015d
            $failPatterns = @($script:NonzeroScriptExitSentinel)
        }
        # See https://yuruna.link/4213a0b3-015e
        $tailLines = $c.Step.freshMatchTailLines ? [int]$c.Step.freshMatchTailLines : 24
        # The shell-rejection set is NOT part of $failPatterns and is not
        # overridable with them: those describe how this step's PAYLOAD fails,
        # and a step that wants to say something about its own script has no
        # reason to also give up the harness reading whether the command line
        # was accepted at all.
        Write-Debug "      fetchAndExecute: waiting for '$waitPattern' (timeout: ${timeout}s, freshMatch, tail ${tailLines} lines); failurePatterns=$($failPatterns -join ', '); shell-rejection window=${script:ShellRejectionWindowSeconds}s"
        # A guard whose Enter was lost never runs, and the wait below could only
        # time out on it; the guest says so within seconds.
        if ($c.GuiTransfer) {
            $c.GuiTransfer.submissions.Add((Confirm-GuiFetchSubmission -Context $c -ContextID ([string]$fetchContext.Id) -Attempt $attempt -TypingStartedUtc $typingStartedUtc))
        }
        $remaining = $timeout - [int][Math]::Ceiling($executionClock.Elapsed.TotalSeconds)
        if ($remaining -le 0) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.fetch_context_deadline' -Arguments @{ timeoutSeconds = "$timeout" })
            return $false
        }
        $script:Fail.StepInputLost = $null
        # Sustained hypervisor livelock, or a guest kernel wedged with a
        # processor or the whole guest silent, cannot produce a completion
        # marker. End this wait for diagnostics without replaying the partially
        # run payload. The recorder upload path is empty for a sensitive step,
        # which keeps the whole-guest rule off there.
        $executionSucceeded = [bool](Wait-ForText -HostPlatform $c.HostPlatform -VMName $c.VMName -Pattern @($waitPattern) `
            -TimeoutSeconds $remaining -PollSeconds $poll -FreshMatch $true `
            -FreshMatchTailLines $tailLines -FailurePattern $failPatterns `
            -NoSegmentMatch:($c.Step.noSegmentMatch -eq $true) `
            -EarlyFailurePattern $script:ShellRejectedCommandPattern `
            -EarlyFailureSeconds $script:ShellRejectionWindowSeconds -EndOnGuestLivelock `
            -GuestRecorderPath ([string]$c.RecorderArtifactPath))
        if ($executionSucceeded) { break }
        # The screen keeps apt_retry's stall line; the guest's own log, read
        # after the record is written, adds the sources it waited on.
        $script:Fail.StepAptUpdateStall = Get-GuestAptUpdateStall -Output ([string]$script:Fail.WaitForTextOcrTail) -FromOcr
        $rejection = $null
        if ($c.GuiTransfer -and $script:Fail.WaitForTextMatchedFailurePattern) {
            $rejection = Get-GuiFetchRejection -VMName $c.VMName -GuestKey $c.GuestKey `
                -EnvelopeDigest $c.GuiTransfer.envelopeDigest -ContextID ([string]$fetchContext.Id)
        }
        if ($rejection) {
            # The launcher answered, so the staged input closed: the stall
            # reading below does not apply.
            $rejection.attempt = $attempt
            $rejection.expectedChars = $c.GuiTransfer.encodedChars
            $rejection.expectedSha256 = $c.GuiTransfer.encodedSha256
            $c.GuiTransfer.rejections.Add($rejection)
            $script:Fail.StepLauncherRejection = $rejection
            $retypable = $rejection.code -in @('YFE_GUI_ENCODING', 'YFE_GUI_DIGEST') -and $rejection.payloadState -eq 'NOT_PREPARED'
            Write-Warning "      fetchAndExecute: the guest launcher refused the typed envelope before running it ($($rejection.code): received $($rejection.receivedChars) of $($rejection.expectedChars) characters; payload state $($rejection.payloadState))."
            if (-not $retypable -or $attempt -ge $attemptLimit) { break }
            if (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue) {
                Send-CycleEventSafely -EventRecord @{
                    timestamp   = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                    event       = 'retry_attempt'
                    stack       = 'gui-envelope'
                    attempt     = [int]$attempt
                    maxAttempts = [int]$attemptLimit
                    description = [string]$c.Description
                    vmName      = [string]$c.VMName
                    reason      = "$($rejection.code): received $($rejection.receivedChars) of $($rejection.expectedChars) characters"
                    ok          = $false
                }
            }
            # The refusal stays on screen, and failure patterns read the whole
            # frame, so the next attempt clears the console before it types.
            $attemptLines = @('clear') + $typedCommands
            continue
        }
        # Because the guard from Get-GuiFetchExecutionInput writes this line
        # only when it does not run eval, the payload did not start. The guard
        # echo shows the sentinel only as octal escapes. Thus, the echo does
        # not agree with this pattern. The handler cannot get data from the
        # guest because no SSH address is known. Thus, the console text is the
        # only data for this decision.
        $legacyRefusal = [regex]::Escape($script:NonzeroScriptExitSentinel) + '[ \t]*GUI command integrity mismatch'
        if (-not $c.GuiTransfer -and $typedCommands.Count -gt 1 -and $attempt -lt $attemptLimit -and
            $script:Fail.WaitForTextMatchedFailurePattern -and
            [string]$script:Fail.WaitForTextOcrTail -match $legacyRefusal) {
            if (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue) {
                Send-CycleEventSafely -EventRecord @{
                    timestamp   = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                    event       = 'retry_attempt'
                    stack       = 'gui-legacy'
                    attempt     = [int]$attempt
                    maxAttempts = [int]$attemptLimit
                    description = [string]$c.Description
                    vmName      = [string]$c.VMName
                    reason      = 'legacy-guard-refused'
                    ok          = $false
                }
            }
            $attemptLines = @('clear') + $typedCommands
            continue
        }
        if (Test-GuiFetchInputStalled -OcrTail ([string]$script:Fail.WaitForTextOcrTail)) {
            # A screen that shows an open subshell does not prove the guard never
            # arrived: a payload that ran and went quiet can look the same. Only
            # a guest with no prepared context and no fetch process has never run
            # the payload, and only that case is replayable without repeating work.
            $payloadState = Get-GuiFetchPayloadState -VMName $c.VMName -GuestKey $c.GuestKey -ContextID ([string]$fetchContext.Id)
            if ($c.GuiInput) { $c.GuiInput.payloadState=($payloadState ?? 'unanswered') }
            if ($payloadState -eq 'NOT_PREPARED') {
                $script:Fail.StepInputLost = $true
                Write-Warning "      fetchAndExecute: staged input never closed in the guest shell after $($typedCommands.Count) line(s); the guest holds no prepared payload."
            }
        }
        break
        }
        return $executionSucceeded
        } finally {
            Save-FetchExecutionEvidence -Context $c -Succeeded $executionSucceeded -ElapsedSeconds $executionClock.Elapsed.TotalSeconds -PublishRetryMarker
        }
    }

function Get-SshWaitReadyRotation {
    <#
    .SYNOPSIS
        The password rotation an sshWaitReady step asks for: $null without
        one, the rotation state with both fields, or 'incomplete' with one.
    .DESCRIPTION
        Both values are secrets. They are registered with the secret filter
        as soon as they are expanded, and nothing here or in the step's
        handler writes them anywhere but the rotation's or the set's own call.
    #>
    [CmdletBinding()]
    [OutputType([hashtable], [string])]
    param([Parameter(Mandatory)][hashtable]$Context, [Parameter(Mandatory)][datetime]$DeadlineUtc)
    $hasCurrent = $null -ne $Context.Step.currentPassword
    $hasNew = $null -ne $Context.Step.newPassword
    if (-not $hasCurrent -and -not $hasNew) { return $null }
    if (-not ($hasCurrent -and $hasNew)) {
        $given = if ($hasCurrent) { 'currentPassword' } else { 'newPassword' }
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.ssh_wait_rotation_fields_incomplete' -Arguments @{ field = $given })
        return 'incomplete'
    }
    $rotation = @{
        CurrentPassword = [string](& $Context.ExpandVariable $Context.Step.currentPassword $Context.Vars)
        NewPassword     = [string](& $Context.ExpandVariable $Context.Step.newPassword $Context.Vars)
        DeadlineUtc     = $DeadlineUtc
        Done            = $false
        Failed          = $false
    }
    if (Get-Command Register-SequenceSecret -ErrorAction SilentlyContinue) {
        $null = Register-SequenceSecret -Value $rotation.CurrentPassword -Source 'step:currentPassword'
        $null = Register-SequenceSecret -Value $rotation.NewPassword -Source 'step:newPassword'
    }
    return $rotation
}

function Wait-SshReadyWithRotation {
    <#
    .SYNOPSIS
        One bounded SSH readiness wait for sshWaitReady that leaves the
        account with the step's new password when the step carries the two
        password fields.
    .DESCRIPTION
        Without a rotation this is Wait-SshReady unchanged. With one, the
        first expired-password answer ends the wait, the password is rotated
        over SSH, and the wait goes on within the same budget. The rotation
        runs at most once per step (Rotation.Done): a second expiry, or a
        rotation that failed, sets Rotation.Failed and fails the wait, the
        second expiry through Wait-SshReady's own credential_expired report.

        A wait that reaches a shell without a rotation in this step sets the
        password to the new one over SSH before it passes. The step is
        replayed on a guest provisioned already, or after its own rotation by
        a resume or a retry that may expand a fresh new password, and a later
        step stores the new password in the vault: without the set the vault
        would commit a password the guest never received. A set that fails
        sets Rotation.Failed and fails the wait, so that store never runs.

        The verb stays 'observe', because replaying the step in place is what
        repairs the password after a resume, so a rotation or set that ran is
        recorded through Set-StepGuestChange: 'applied' when it succeeded,
        'uncertain' when it failed after the guest may have taken the change.
    .OUTPUTS
        [bool]
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][hashtable]$Context,
        [Parameter(Mandatory)][int]$TimeoutSeconds,
        [Parameter(Mandatory)][int]$PollSeconds,
        [AllowNull()][hashtable]$Rotation,
        [Parameter(Mandatory)][hashtable]$HostKeyPinScope
    )
    if ($null -eq $Rotation) {
        return [bool](Wait-SshReady -VMName $Context.VMName -GuestKey $Context.GuestKey -TimeoutSeconds $TimeoutSeconds -PollSeconds $PollSeconds `
            -HostKeyPinScope $HostKeyPinScope)
    }
    $deadlineUtc = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ($true) {
        $remaining = [int][Math]::Floor(($deadlineUtc - [DateTime]::UtcNow).TotalSeconds)
        if ($remaining -le 0) { return $false }
        $onExpired = if ($Rotation.Done) { 'Fail' } else { 'Return' }
        if (Wait-SshReady -VMName $Context.VMName -GuestKey $Context.GuestKey -TimeoutSeconds $remaining -PollSeconds $PollSeconds -OnExpiredLogin $onExpired `
                -HostKeyPinScope $HostKeyPinScope) {
            # The rotation's own success already made the new password the
            # account's; a shell reached without one leaves it to the set.
            if ($Rotation.Done) { return $true }
            $user = Get-GuestSshUser -GuestKey $Context.GuestKey
            # 0 when the step's budget is spent: the set then reports and
            # records its timeout without connecting.
            $setSeconds = [int][Math]::Max(0, [Math]::Floor(($Rotation.DeadlineUtc - [DateTime]::UtcNow).TotalSeconds))
            $set = Set-GuestSshPassword -VMName $Context.VMName -GuestKey $Context.GuestKey -NewPassword $Rotation.NewPassword -TimeoutSeconds ([Math]::Min(120, $setSeconds))
            if ($set.Ok) {
                Set-StepGuestChange -Context $Context -Effect applied
            } elseif ($set.Dispatched -and [string]$set.Code -cne 'sudo-refused') {
                # chpasswd may have run before the failure; sudo's refusal
                # proves it did not.
                Set-StepGuestChange -Context $Context -Effect uncertain
            }
            if (-not $set.Ok) {
                $Rotation.Failed = $true
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.ssh_password_set_failed' -Arguments @{
                        user = "$user"; vmName = "$($Context.VMName)"; code = "$($set.Code)"; detail = "$($set.Detail)" })
                return $false
            }
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.ssh_password_set' -Arguments @{ user = "$user"; vmName = "$($Context.VMName)" })
            return $true
        }
        $readiness = Get-LastSshReadiness
        if ($null -eq $readiness -or [string]$readiness.cause -ne 'password_expired') { return $false }
        $user = Get-GuestSshUser -GuestKey $Context.GuestKey
        if ($Rotation.Done) {
            $Rotation.Failed = $true
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.ssh_password_still_expired' -Arguments @{ user = "$user"; vmName = "$($Context.VMName)" })
            return $false
        }
        $Rotation.Done = $true
        # The rotation shares the step's budget, not this wait's: an installer
        # scan waits in short chunks, and a chunk is too short to answer three
        # prompts in.
        # 0 when that budget is spent: the rotation then reports and records
        # its timeout without connecting.
        $rotationSeconds = [int][Math]::Max(0, [Math]::Floor(($Rotation.DeadlineUtc - [DateTime]::UtcNow).TotalSeconds))
        $rotated = Invoke-GuestSshPasswordRotation -VMName $Context.VMName -GuestKey $Context.GuestKey `
            -CurrentPassword $Rotation.CurrentPassword -NewPassword $Rotation.NewPassword -TimeoutSeconds ([Math]::Min(300, $rotationSeconds))
        if ($rotated.Ok) {
            Set-StepGuestChange -Context $Context -Effect applied
        } elseif ([int]$rotated.Answered -ge 3 -and [string]$rotated.Code -cne 'still-expired') {
            # The retyped new password was sent, so the change may have landed;
            # a probe that still found the password expired proves it did not.
            Set-StepGuestChange -Context $Context -Effect uncertain
        }
        if (-not $rotated.Ok) {
            $Rotation.Failed = $true
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.ssh_password_rotation_failed' -Arguments @{
                    user = "$user"; vmName = "$($Context.VMName)"; code = "$($rotated.Code)"; detail = "$($rotated.Detail)" })
            return $false
        }
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.ssh_password_rotated' -Arguments @{ user = "$user"; vmName = "$($Context.VMName)" })
    }
}

# The ssh verbs run ssh, and ssh-keygen through the harness key check
# (Initialize-YurunaSshKey) on the first ssh call of each runner process.
# Both ship with the OpenSSH client on every host platform.
Register-SequenceAction -Name 'sshWaitReady' -ReplaySafety 'observe' -HostIORequirement @() -HostCommandRequirement @('ssh', 'ssh-keygen') -OcrRequired $false `
    -FailureClass 'network_timeout' -Severity 'soft' -SuggestedRecoveries @('retry_with_backoff','restart_from_snapshot') `
    -UsesWaitSignals $true `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_241d50d60bce8e27') `
    -Handler {
        param([hashtable]$c)
        $timeout = $c.Step.timeoutSeconds ? [int]$c.Step.timeoutSeconds : $c.DefaultTimeoutSeconds
        $poll    = $c.Step.pollSeconds    ? [int]$c.Step.pollSeconds    : $c.DefaultPollSeconds
        # With both currentPassword and newPassword the step passes only with
        # newPassword in place: an expired password is rotated once, and one
        # that is not expired is set; see Wait-SshReadyWithRotation.
        $rotation = Get-SshWaitReadyRotation -Context $c -DeadlineUtc ([DateTime]::UtcNow.AddSeconds($timeout))
        if ($rotation -is [string]) { return $false }
        # One span for every wait of this step, including the installer scan's
        # short chunks: the installer's own sshd can be pinned in one chunk and
        # replaced by the installed system's key several chunks later.
        $pinScope = @{ SinceUtc = [DateTime]::UtcNow; Resets = 0 }

        # See https://yuruna.link/4213a0b3-015f
        [string[]]$installerFailPatterns = @()
        if ($null -ne $c.Step.installerFailurePatterns) {
            $rawIfp = $c.Step.installerFailurePatterns
            if ($rawIfp -is [System.Collections.IEnumerable] -and $rawIfp -isnot [string]) {
                $installerFailPatterns = @($rawIfp | ForEach-Object { & $c.ExpandVariable $_ $c.Vars } | Where-Object { $_ })
            } else {
                $installerFailPatterns = @((& $c.ExpandVariable $rawIfp $c.Vars)) | Where-Object { $_ }
            }
        }

        if ($installerFailPatterns.Count -eq 0) {
            # Fast path: no OCR scan requested -- preserve the original
            # single-shot Wait-SshReady contract for callers that don't
            # need installer-fail detection (most non-Ubuntu-server flows).
            Write-Debug "      sshWaitReady: $($c.GuestKey)@$($c.VMName) (timeout: ${timeout}s)"
            return (Wait-SshReadyWithRotation -Context $c -TimeoutSeconds $timeout -PollSeconds $poll -Rotation $rotation -HostKeyPinScope $pinScope)
        }

        # Slow path: chunked SSH wait + OCR scan between chunks. Reset the
        # cross-function signals so a prior step can't leak into this step's
        # failure label (same contract as Wait-ForText). The cause slots are
        # populated ONLY at the failure branch below, so a successful wait leaves
        # them empty and cannot leak its sought-pattern set forward.
        # No closest-line scan runs on this path, and the declared default of
        # that slot is $null rather than an empty list, which would credit the
        # record with a reading of the screen.
        Reset-SequenceFailureSlot -Lifetime wait -State $script:Fail

        # See https://yuruna.link/4213a0b3-0160
        Import-Module (Join-Path $PSScriptRoot 'Test.OcrEngine.psm1') -Force -Global -DisableNameChecking -ErrorAction SilentlyContinue -Verbose:$false
        Import-Module (Join-Path $PSScriptRoot 'Test.YurunaDirectory.psm1') -Force -Global -ErrorAction SilentlyContinue -Verbose:$false
        Import-Module (Join-Path $PSScriptRoot 'Test.Log.psm1')       -Force -Global -ErrorAction SilentlyContinue -Verbose:$false

        $logDir     = Initialize-YurunaLogDir
        $screensDir = Get-CycleScreenDir -VMName $c.VMName -WhatIf:$false
        $rawQueue = [Collections.Generic.Queue[string]]::new()
        Get-ChildItem -LiteralPath $screensDir -Filter 'raw_*.png' -File -ErrorAction SilentlyContinue |
            Sort-Object Name | ForEach-Object { $rawQueue.Enqueue($_.FullName) }

        # Chunk size balances detection lag (smaller = faster fail) against
        # OCR cost (~50-200 ms per scan on a typical host). 15 s gives
        # subiquity ~1-2 frames of "install_fail.crash" output between
        # checks while still keeping wall-clock detection under 30 s.
        $chunkSeconds = 15
        $deadlineUtc  = [DateTime]::UtcNow.AddSeconds($timeout)

        Write-Debug "      sshWaitReady: $($c.GuestKey)@$($c.VMName) (timeout: ${timeout}s, installerFailurePatterns=[$($installerFailPatterns -join ', ')], chunk=${chunkSeconds}s)"

        while ([DateTime]::UtcNow -lt $deadlineUtc) {
            $remainingSeconds = [int]($deadlineUtc - [DateTime]::UtcNow).TotalSeconds
            if ($remainingSeconds -le 0) { break }
            $thisChunk = [Math]::Min($chunkSeconds, $remainingSeconds)
            if (Wait-SshReadyWithRotation -Context $c -TimeoutSeconds $thisChunk -PollSeconds $poll -Rotation $rotation -HostKeyPinScope $pinScope) {
                return $true
            }
            if ($rotation -and $rotation.Failed) { return $false }
            # SSH still not up -- OCR-scan one frame for installer-fail signatures.
            $stamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ')
            $rawScreenPath = Join-Path $screensDir "raw_${stamp}.png"
            $captured = Get-VMScreenshot -VMName $c.VMName -OutFile $rawScreenPath
            if (-not $captured -or -not (Test-Path $rawScreenPath)) { continue }

            Add-OcrHistoryFrame -Queue $rawQueue -Path $rawScreenPath -Limit (Test.SequenceEngine\Get-ScreenHistorySize)
            $result = Test-CombinedOcrMatch -ImagePath $rawScreenPath -Pattern $installerFailPatterns
            if ($result.AnyText) {
                Test.SequenceEngine\Save-EngineOcrSidecar -ScreenshotPath $rawScreenPath -EngineResults $result.EngineResults
            }
            if (-not $result.Match) { continue }

            $matchedPattern = $null
            foreach ($eName in $result.EngineResults.Keys) {
                $er = $result.EngineResults[$eName]
                if ($er.Matched -and $er.MatchedPattern) { $matchedPattern = $er.MatchedPattern; break }
            }
            if (-not $matchedPattern) { $matchedPattern = $installerFailPatterns[0] }
            $script:Fail.WaitForTextMatchedFailurePattern = $matchedPattern
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_5eefabfaa35c260f' -Arguments @{ matchedPattern = "$matchedPattern" })
            # The host recording's view of the processors over this wait, so a
            # matched installer failure carries the same evidence as a timeout.
            $patternVerdict = if (Get-Command Get-GuestLivelockVerdict -ErrorAction SilentlyContinue) {
                Get-GuestLivelockVerdict -VMName $c.VMName -Since $deadlineUtc.AddSeconds(-1 * $timeout)
            } else { $null }
            Save-WaitFailureEvidence -State $script:Fail -LogDir $logDir -VMName $c.VMName -CapturePath $rawScreenPath -OcrText $result.AnyText `
                -Pattern $installerFailPatterns -LivelockVerdict $patternVerdict
            return $false
        }
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_bd38b0b11908de53' -Arguments @{ timeout = "${timeout}" })
        return $false
    }

function ConvertFrom-GuestRetryMarker {
    <#
    .SYNOPSIS
        The YURUNA_RETRY {json} records in guest output, in order, as objects.
        A malformed record line is skipped.
    .DESCRIPTION
        The guest retry libraries, bash and pwsh, print attempt records and one
        outcome record for a retry that ended without a plain success.

        -FromExecutionLog reads the fetch-and-execute wrapper's saved log, which
        prefixes every line with the seconds since the wrapper started; a
        record read from a stamped line carries that stamp as logSeconds. A
        generated entry point delegates to its shared workflow through a nested
        wrapper, and both wrappers write each payload line to that one log, so
        when the header's script and payload-script differ every record is
        there twice, and one record is kept per pair. It carries the pair's
        later stamp: the outer wrapper started first, so its stamps read later,
        and its clock stamps the log's last lines.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()]$Output, [switch]$FromExecutionLog)
    if ($null -eq $Output) { return }
    $text = (@($Output) | ForEach-Object { [string]$_ }) -join "`n"
    $pattern = '^\s*YURUNA_RETRY\s+(?<json>\{.*\})\s*$'
    $copies = 1
    if ($FromExecutionLog) {
        $pattern = '^\s*(?:\[\s*(?<stamp>\d+\.\d{3})\]\s)?YURUNA_RETRY\s+(?<json>\{.*\})\s*$'
        $invoked = [regex]::Match($text, '(?m)^# script: *(\S+)\r?$')
        $payload = [regex]::Match($text, '(?m)^# payload-script: *(\S+)\r?$')
        if ($invoked.Success -and $payload.Success -and $invoked.Groups[1].Value -cne $payload.Groups[1].Value) { $copies = 2 }
    }
    $seen = [Collections.Generic.Dictionary[string, int]]::new([StringComparer]::Ordinal)
    $kept = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $records = [Collections.Generic.List[object]]::new()
    foreach ($line in ($text -split "`r?`n")) {
        $m = [regex]::Match($line, $pattern)
        if (-not $m.Success) { continue }
        $json = $m.Groups['json'].Value
        # Invariant: under pt-BR, for one, '900.100' would parse as 900100.
        $stamp = if ($m.Groups['stamp'].Success) { [double]::Parse($m.Groups['stamp'].Value, [Globalization.CultureInfo]::InvariantCulture) }
        $seen[$json] = 1 + $(if ($seen.ContainsKey($json)) { $seen[$json] } else { 0 })
        if (($seen[$json] - 1) % $copies -eq 0) {
            try { $record = $json | ConvertFrom-Json -ErrorAction Stop } catch { continue }
            if ($null -ne $stamp) { $record | Add-Member -NotePropertyName logSeconds -NotePropertyValue $stamp -Force }
            $kept[$json] = $record
            $records.Add($record)
        } elseif ($null -ne $stamp -and $kept.ContainsKey($json)) {
            $first = $kept[$json]
            if ($null -eq $first.logSeconds -or $stamp -gt $first.logSeconds) {
                $first | Add-Member -NotePropertyName logSeconds -NotePropertyValue $stamp -Force
            }
        }
    }
    # Emitted once every pair is complete, so a reader streaming the records
    # never sees a stamp the pair's later copy has yet to raise.
    foreach ($record in $records) { $record }
}

function Get-GuestRetryExhausted {
    <#
    .SYNOPSIS
        The last guest retry in an execution log that gave up, from its outcome
        record: what it fetched, the status it got, how long it tried, and when
        in the log it gave up. $null when no retry gave up.
    .DESCRIPTION
        An outcome is exhausted when the attempts or the window ran out, and
        permanent when a classifier stopped the retry on a failure that cannot
        clear, such as a 404. url and httpStatus come only from the guest's
        curl and wget wrappers, and every field a record lacks is $null.

        The retry named is the last one that gave up anywhere in the log, which
        can be one the payload tolerated and continued past before it failed on
        something else. atSeconds is the wrapper's stamp on its outcome record
        (the later of a nested pair's, see ConvertFrom-GuestRetryMarker) and
        logEndSeconds the log's last stamp, so the two tell those cases apart: a
        retry that ended the step gave up seconds before the log ended. Both are
        $null in a log without stamps.
    .OUTPUTS
        [ordered] @{ label; outcome; url; httpStatus; rc; attempts; maxAttempts; windowSeconds; elapsedSeconds; atSeconds; logEndSeconds }
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([AllowNull()]$ExecutionLog)
    $text = (@($ExecutionLog) | ForEach-Object { [string]$_ }) -join "`n"
    $last = @(ConvertFrom-GuestRetryMarker -Output $text -FromExecutionLog |
        Where-Object { [string]$_.event -ceq 'outcome' -and [string]$_.outcome -cne 'recovered' }) | Select-Object -Last 1
    if (-not $last) { return $null }
    $number = { param($Value) $parsed = 0; if ([int]::TryParse([string]$Value, [ref]$parsed)) { $parsed } else { $null } }
    $end = [regex]::Match($text, '(?m)^\[\s*(\d+\.\d{3})\]', [Text.RegularExpressions.RegexOptions]::RightToLeft)
    return [ordered]@{
        label          = [string]$last.label
        outcome        = [string]$last.outcome
        url            = if ($null -eq $last.url) { $null } else { [string]$last.url }
        httpStatus     = & $number $last.httpStatus
        rc             = & $number $last.rc
        attempts       = & $number $last.attempt
        maxAttempts    = & $number $last.maxAttempts
        windowSeconds  = & $number $last.windowSeconds
        elapsedSeconds = & $number $last.elapsedSeconds
        atSeconds      = if ($last.logSeconds -is [double]) { $last.logSeconds } else { $null }
        logEndSeconds  = if ($end.Success) { [double]::Parse($end.Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture) } else { $null }
    }
}

function Publish-GuestRetryMarker {
    <#
    .SYNOPSIS
        Re-emit the guest's YURUNA_RETRY {json} records as retry events, so
        guest-side retries become queryable in the cycle stream: the guest
        libraries print the records but cannot reach the host stream
        themselves. Best-effort; a malformed record is skipped.
    .DESCRIPTION
        An attempt record becomes retry_attempt, an exhausted or permanent
        outcome retry_exhausted, and a recovered outcome (a pwsh retry accepted
        as the completion of an earlier attempt) retry_recovered. Each event
        carries origin 'guest' and the step invocation the records came from.
        -FromExecutionLog reads them from the wrapper's saved log (see
        ConvertFrom-GuestRetryMarker).
    .OUTPUTS
        [int] the number of markers published.
    #>
    [OutputType([int])]
    param(
        [AllowNull()]$Output,
        [string]$GuestKey,
        [string]$VMName,
        [string]$StepInvocationID,
        [switch]$FromExecutionLog
    )
    if ($null -eq $Output) { return 0 }
    if (-not (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue)) { return 0 }
    $count = 0
    foreach ($obj in @(ConvertFrom-GuestRetryMarker -Output $Output -FromExecutionLog:$FromExecutionLog)) {
        try {
            $outcome = [string]$obj.outcome
            $eventName = if ([string]$obj.event -cne 'outcome') { 'retry_attempt' }
                elseif ($outcome -ceq 'recovered') { 'retry_recovered' } else { 'retry_exhausted' }
            $rec = @{
                timestamp = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                event     = $eventName
                stack     = if ($obj.stack) { [string]$obj.stack } else { 'bash' }
                origin    = 'guest'
            }
            if ($obj.label)                    { $rec['description']    = [string]$obj.label }
            if ($null -ne $obj.attempt)        { $rec['attempt']        = [int]$obj.attempt }
            if ($null -ne $obj.maxAttempts)    { $rec['maxAttempts']    = [int]$obj.maxAttempts }
            if ($null -ne $obj.rc)             { $rec['exitCode']       = [int]$obj.rc }
            if ($null -ne $obj.permanent)      { $rec['permanent']      = [bool]$obj.permanent }
            elseif ($eventName -ceq 'retry_exhausted') { $rec['permanent'] = $outcome -ceq 'permanent' }
            if ($null -ne $obj.transient)      { $rec['transient']      = [bool]$obj.transient }
            if ($null -ne $obj.sleepSeconds)   { $rec['sleepSeconds']   = [int]$obj.sleepSeconds }
            if ($obj.basis)                    { $rec['basis']          = [string]$obj.basis }
            if ($null -ne $obj.windowSeconds)  { $rec['windowSeconds']  = [int]$obj.windowSeconds }
            if ($null -ne $obj.elapsedSeconds) { $rec['elapsedSeconds'] = [int]$obj.elapsedSeconds }
            if ($obj.url)                      { $rec['url']            = [string]$obj.url }
            if ($null -ne $obj.httpStatus)     { $rec['httpStatus']     = [int]$obj.httpStatus }
            if ($GuestKey)         { $rec['guestKey']         = [string]$GuestKey }
            if ($VMName)           { $rec['vmName']           = [string]$VMName }
            if ($StepInvocationID) { $rec['stepInvocationId'] = [string]$StepInvocationID }
        } catch { continue }
        Send-CycleEventSafely -EventRecord $rec
        $count++
    }
    return $count
}

Register-SequenceAction -Name 'sshExec' -ReplaySafety 'state-changing' -HostIORequirement @() -HostCommandRequirement @('ssh', 'ssh-keygen') -OcrRequired $false `
    -FailureClass 'script_error' -Severity 'hard' -SuggestedRecoveries @('pause_and_inspect') `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_84d963e1b876d615') `
    -FailureLabel { param($c) if ($c.Step.sensitive) { return 'sshExec: "***"' }; "sshExec: `"$(& $c.ExpandVariable $c.Step.command $c.Vars)`"" } `
    -Handler {
        param([hashtable]$c)
        $cmd     = & $c.ExpandVariable $c.Step.command $c.Vars
        $timeout = $c.Step.timeoutSeconds ? [int]$c.Step.timeoutSeconds : $c.DefaultTimeoutSeconds
        $masked  = ($c.Step.sensitive -and -not $c.ShowSensitive) ? '***' : $cmd
        Write-Debug "      sshExec: $masked"
        # Cleared before the attempt, set only on the unresolved-address failure
        # below, so a successful step never leaves the signal behind for a later
        # step's failure record to pick up.
        $script:Fail.StepGuestAddressUnresolved = $null
        $script:Fail.StepGuestTransportLost     = $null
        # No reconnect by default: this verb runs whatever command the YAML
        # names, and a dropped transport leaves it unknown whether that command
        # already ran. A step whose command is safe to repeat opts in with
        # `transportRetries:`.
        $transportRetries = $null -ne $c.Step.transportRetries ? [int]$c.Step.transportRetries : 0
        $result  = Invoke-GuestSsh -VMName $c.VMName -GuestKey $c.GuestKey -Command $cmd -TimeoutSeconds $timeout -TransportRetryCount $transportRetries
        Write-Debug "      sshExec output: $($result.output)"
        [void](Publish-GuestRetryMarker -Output $result.output -GuestKey $c.GuestKey -VMName $c.VMName -StepInvocationID $c.StepInvocationId)
        if (-not $result.success) {
            if ($c.Step.allowFailure -eq $true) {
                Write-Debug "      sshExec exit=$($result.exitCode) (allowFailure=true)"
                return $true
            }
            if (-not $result.addressResolved) { $script:Fail.StepGuestAddressUnresolved = $true }
            if ([int]$result.exitCode -eq -2) { Set-StepEffectNoneProven -Context $c -Source 'address-unresolved' }
            $script:Fail.StepDeployResult = Get-GuestDeployResult -Output $result.output
            if ($result.transportLost) {
                $script:Fail.StepGuestTransportLost = $true
                [void](Set-GuestSilenceMarker -Context $c -Source 'sshExec: transport dropped mid-command')
            }
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_1bfdeecd0b234a34' -Arguments @{ exitCode = "$($result.exitCode)"; masked = "$masked" })
            if ($result.output) { Write-Warning "      output: $($result.output)" }
            return $false
        }
        return $true
    }

Register-SequenceAction -Name 'sshFetchAndExecute' -ReplaySafety 'state-changing' -HostIORequirement @() -HostCommandRequirement @('ssh', 'ssh-keygen') -OcrRequired $false `
    -FailureClass 'script_error' -Severity 'hard' -SuggestedRecoveries @('pause_and_inspect') `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_6ba8527c12297fee') `
    -FailureLabel { param($c) if ($c.Step.sensitive) { return 'sshFetchAndExecute: "***"' }; "sshFetchAndExecute: `"$(& $c.ExpandVariable $c.Step.command $c.Vars)`"" } `
    -Handler {
        param([hashtable]$c)
        $cmd     = & $c.ExpandVariable $c.Step.command $c.Vars
        $fetchContext = Get-FetchExecutionContext -Context $c -CommandLine $cmd
        $cmd = $fetchContext.Command
        $executionClock = [System.Diagnostics.Stopwatch]::StartNew()
        $executionSucceeded = $false
        try {
        $timeout = $c.Step.timeoutSeconds ? [int]$c.Step.timeoutSeconds : $c.DefaultTimeoutSeconds
        if (-not $c.Step.sensitive) { Write-Debug "      sshFetchAndExecute: $($fetchContext.Launch)" }
        $script:Fail.StepGuestAddressUnresolved = $null
        $script:Fail.StepGuestTransportLost     = $null
        $script:Fail.StepGuestRunLost           = $null
        $script:Fail.StepGuestPayloadUnavailable = $null
        $script:Fail.StepAptIndexMismatch = $null
        $script:Fail.StepAptUpdateStall = $null
        # --- REGION: https://yuruna.link/4220a755-0041
        # See https://yuruna.link/4213a0b3-0161
        $detach = $null -ne $c.Step.detach ? [bool]$c.Step.detach : $true
        $detachToken = ''
        $sshOptions = @{}
        if ($detach) {
            $detachToken = Get-GuestRunToken -SequencePath $c.SequencePath -StepNumber $c.StepNum -VMName $c.VMName
            if (Test-Arm64HyperVColdPowerCycleMode -Mode 'arm64HyperVColdPowerCycle' -HostPlatform $c.HostPlatform) {
                $sshOptions.EndOnGuestLivelock = $true
            }
        }
        $transportRetries = $null -ne $c.Step.transportRetries ? [int]$c.Step.transportRetries : 0
        $result  = Invoke-GuestSsh -VMName $c.VMName -GuestKey $c.GuestKey -Command $cmd -TimeoutSeconds $timeout `
                       -TransportRetryCount $transportRetries -DetachToken $detachToken @sshOptions
        Write-Debug "      sshFetchAndExecute output: $($result.output)"
        if ($result.output -match '(?m)^YURUNA_EXECUTION stepInvocationId=([A-Za-z0-9-]{1,64}) sequenceInvocationId=([A-Za-z0-9-]{1,64})\r?$') {
            if ($Matches[1] -ne $c.StepInvocationId -or $Matches[2] -ne $c.SequenceInvocationId) {
                $c.CheckpointSourceStepInvocationId = $Matches[1]
                $c.CheckpointSourceSequenceInvocationId = $Matches[2]
            }
        } elseif ($result.output -match '(?m)^YURUNA_EXECUTION stepInvocationId=([A-Za-z0-9-]{1,64})(?:\s|$)') {
            if ($Matches[1] -ne $c.StepInvocationId) { $c.CheckpointSourceStepInvocationId = $Matches[1] }
        }
        [void](Publish-GuestRetryMarker -Output $result.output -GuestKey $c.GuestKey -VMName $c.VMName -StepInvocationID $c.StepInvocationId)
        if (-not $result.success) {
            if ($result.guestLivelock.Verdict -eq 'livelocked') {
                Save-WaitFailureEvidence -State $script:Fail -VMName $c.VMName -LivelockVerdict $result.guestLivelock
            }
            if (-not $result.addressResolved) { $script:Fail.StepGuestAddressUnresolved = $true }
            if ([int]$result.exitCode -eq -2) { Set-StepEffectNoneProven -Context $c -Source 'address-unresolved' }
            $script:Fail.StepDeployResult = Get-GuestDeployResult -Output $result.output
            if ($result.transportLost) { $script:Fail.StepGuestTransportLost = $true }
            if ($result.runLost) { $script:Fail.StepGuestRunLost = $true }
            if (Test-GuestPayloadUnavailable -Output $result.output) {
                $script:Fail.StepGuestPayloadUnavailable = $true
                Set-StepEffectNoneProven -Context $c -Source 'no-source-served'
            }
            $aptMismatch = Get-GuestAptIndexMismatch -Output $result.output
            if ($aptMismatch) {
                $script:Fail.StepAptIndexMismatch = $aptMismatch
                Write-Warning "      apt index disagrees with its InRelease ($($aptMismatch.kind)) via $(if ($aptMismatch.server) { $aptMismatch.server } else { 'no proxy named' }): $($aptMismatch.url)"
            }
            $script:Fail.StepAptUpdateStall = Get-GuestAptUpdateStall -Output $result.output
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_35be02c672504936' -Arguments @{ exitCode = "$($result.exitCode)"; cmd = "$($fetchContext.Launch)" })
            if ($result.output) { Write-Warning "      output: $($result.output)" }
            return $false
        }
        $executionSucceeded = $true
        return $true
        } finally {
            Save-FetchExecutionEvidence -Context $c -Succeeded $executionSucceeded -ElapsedSeconds $executionClock.Elapsed.TotalSeconds
        }
    }

# --- REGION: retry / recoverFromSnapshot
# These coordinate the cross-module failure state in Test.SequenceFailureState
# ($script:Fail, bound above). retry re-runs an inner steps block;
# recoverFromSnapshot restores a snapshot after a prior step failed. They live
# here with the rest of the verb catalog so the engine stays a pure executor.
Register-SequenceAction -Name 'retry' -ReplaySafety 'composite' -HostIORequirement @() -OcrRequired $false `
    -FailureClass 'retry_exhausted' -Severity 'hard' -SuggestedRecoveries @('restart_from_snapshot','pause_and_inspect') `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_21d8d5a86bdeaee9') `
    -FailureLabel { param($c)
        $null = $c
        # Use whatever the deepest inner step set on $script:Fail.LastFailureLabel
        # (the recursive call already wrapped or set it). Fallback to a
        # generic label when the inner never set one (empty steps block).
        if ($script:Fail.LastFailureLabel) { [string]$script:Fail.LastFailureLabel } else { 'retry: no inner failure label captured' }
    } `
    -Handler {
        param([hashtable]$c)
        # `retry` re-runs inner steps from the top on any failure.
        # Each attempt invokes $c.InvokeStepBlock recursively on the
        # inner `steps:` array; the first attempt that runs every
        # inner step cleanly wins. If all attempts fail, the deepest
        # inner failure label is wrapped with a "retry exhausted
        # (N attempts)" prefix so the operator sees both that retry
        # gave up AND which inner step ran out of patience.
        $maxAttempts = $c.Step.maxAttempts ? [int]$c.Step.maxAttempts : 3
        $configuredMaxAttempts = $maxAttempts
        $retrySuppressionReason = ''
        $innerSteps  = @($c.Step.steps)
        $genericColdRetry = ([string]$c.Step.restartVMBeforeRetry -eq 'coldPowerCycle')
        $passwordColdRetry = $genericColdRetry -and @($innerSteps | Where-Object action -EQ 'passwdPrompt').Count -gt 0
        if ($genericColdRetry) {
            $policyRefusal = if ($c.HostPlatform -notin @('host.windows.hyper-v', 'host.ubuntu.kvm', 'host.macos.utm')) {
                'cold-power-cycle-unsupported-host'
            } elseif (-not (Test-SequenceColdPowerCyclePolicy -Step $c.Step)) { 'cold-power-cycle-unsafe-step-shape' } else { '' }
            if ($policyRefusal) {
                $script:Fail.LastFailureLabel = $policyRefusal
                if (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue) {
                    Send-CycleEventSafely -EventRecord @{
                        timestamp=[DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
                        event='retry_suppressed';stack='sequence';reason=$policyRefusal
                        vmName=[string]$c.VMName;hostPlatform=[string]$c.HostPlatform;attempt=0
                    }
                }
                return $false
            }
            $maxAttempts = [Math]::Min($maxAttempts, 3)
        }
        $installerBootRetry = ([string]$c.Step.restartVMBeforeRetry -eq 'arm64HyperVInstallerBoot')
        if ($installerBootRetry) {
            # This recovery may replay only the initial, non-credential installer
            # confirmation. Other providers retain one ordinary prompt wait.
            # Only post-confirmation stages may stand in for the prompt: the
            # parent Install/install context and the Mirror apt-config check
            # both print before Subiquity asks.
            $installerSkipPatterns = @('subiquity/Install/install/configure_apt', 'subiquity/Install/install/curtin_install')
            $installerPatterns = @('Continue with autoinstall?') + $installerSkipPatterns
            $installerBlindSkipPatterns = @('Bahasa Indonesia') + $installerSkipPatterns
            if ($innerSteps.Count -ne 1 -or
                [string]$innerSteps[0].action -ne 'waitForAndEnter' -or
                (@($innerSteps[0].pattern) -join '|') -cne ($installerPatterns -join '|') -or
                (@($innerSteps[0].skipInputPattern) -join '|') -cne ($installerSkipPatterns -join '|') -or
                (@($innerSteps[0].blindSkipPattern) -join '|') -cne ($installerBlindSkipPatterns -join '|') -or
                -not $innerSteps[0].noSegmentMatch -or
                [string]$innerSteps[0].text -cne 'yes' -or
                $innerSteps[0].sensitive -or $c.Step.stepsAfterVMRestart) {
                return $false
            }
            $maxAttempts = if (Test-Arm64HyperVColdPowerCycleMode -Mode 'arm64HyperVInstallerBoot' -HostPlatform $c.HostPlatform) {
                # Stop on explicit installer errors before they can become a
                # static boot screen. Clone so other invocations keep their
                # declared wait policy and non-ARM providers stay unchanged.
                $bootStep = @{}
                foreach ($key in $innerSteps[0].Keys) { $bootStep[$key] = $innerSteps[0][$key] }
                $bootStep.failurePatterns = @($bootStep.failurePatterns) + @(
                    'Bahasa Indonesia', 'install_fail.crash',
                    'Press enter to start a shell', 'An error occurred'
                ) | Where-Object { $_ }
                # A livelocked guest never shows the prompt, so the wait ends
                # when the hypervisor says so instead of spending its budget.
                $bootStep.endWaitOnGuestLivelock = $true
                $innerSteps = @($bootStep)
                [Math]::Min($maxAttempts, 2)
            } else {
                $retrySuppressionReason = 'provider is not native ARM64 Hyper-V'
                1
            }
        } elseif ($genericColdRetry -or (Test-Arm64HyperVColdPowerCycleMode -Mode ([string]$c.Step.restartVMBeforeRetry) -HostPlatform $c.HostPlatform)) {
            # The login wait ends early on a livelocked guest. It and the
            # uncommitted password prompts also end on a display that stopped
            # presenting frames, which in that boot will never show the prompt.
            # Copies, so the declared steps keep their wait policy for every
            # other invocation.
            $innerSteps = @(foreach ($innerStep in $innerSteps) {
                if ([string]$innerStep.action -eq 'waitForTextWithNudge' -or
                    ($passwordColdRetry -and [string]$innerStep.action -eq 'passwdPrompt')) {
                    $loginStep = @{}
                    foreach ($key in $innerStep.Keys) { $loginStep[$key] = $innerStep[$key] }
                    if ([string]$innerStep.action -eq 'waitForTextWithNudge') { $loginStep.endWaitOnGuestLivelock = $true }
                    $loginStep.endWaitOnDisplayStall = $true
                    $loginStep
                } else { $innerStep }
            })
            # The post-restart recovery wait -- re-answering the installer
            # confirmation or settling into an installed guest -- can hit the
            # same livelock the cold restart was meant to clear, and it owns
            # its own long timeout (stepsAfterVMRestart runs once per restart,
            # outside the main wait this block already marks above).
            $stepsAfterVMRestartMarked = @(foreach ($afterStep in @($c.Step.stepsAfterVMRestart)) {
                if ([string]$afterStep.action -in @('waitForAndEnter', 'waitForTextWithNudge')) {
                    $afterStepCopy = @{}
                    foreach ($key in $afterStep.Keys) { $afterStepCopy[$key] = $afterStep[$key] }
                    $afterStepCopy.endWaitOnGuestLivelock = $true
                    $afterStepCopy
                } else { $afterStep }
            })
        }
        $permittedMaxAttempts = $maxAttempts
        if ($innerSteps.Count -eq 0) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_55a49008b08e5b55' -Arguments @{ stepNum = "$($c.StepNum)"; stepCount = "$($c.StepCount)" })
            $script:Fail.LastFailureLabel       = 'retry: empty steps block'
            $script:Fail.LastFailureDescription = $c.Description
            $script:Fail.LastFailureFromStep = [string]$c.Step.fromStep
            $script:Fail.LastFailedAction       = 'retry'
            $script:Fail.LastFailedStepNumber   = $c.StepNum
            return $false
        }
        $attemptOk = $false
        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            # Refresh runner.stepHeartbeat per attempt. The engine
            # already refreshes at step boundaries (top of
            # $invokeStepBlock); a multi-attempt retry block runs as
            # a SINGLE step from the watchdog's perspective and would
            # blow past stepTimeoutSeconds without ever signaling
            # proof-of-life. Per-attempt refresh keeps the watchdog
            # aligned with reality.
            try {
                $stepHbFile = Join-Path $env:YURUNA_RUNTIME_DIR 'runner.stepHeartbeat'
                [System.IO.File]::WriteAllText($stepHbFile, [DateTime]::UtcNow.ToString('o'))
            } catch {
                Write-Verbose "runner.stepHeartbeat refresh (retry loop) failed: $($_.Exception.Message)"
            }
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_0dfd5c6b86f1046f' -FormatValues ($c.StepNum, $c.StepCount, $attempt, $maxAttempts, $c.Description) -FormatBindings @{ stepNum = '0'; stepCount = '1'; attempt = '2'; maxAttempts = '3'; description = '4' })
            $attemptOk = & $c.InvokeStepBlock -Steps $innerSteps -ParentOrdinal $c.StepNum -ParentAction 'retry' -ParentAttempt $attempt
            $finishedVM = if (Get-Command Get-SequenceFinishedVMName -ErrorAction SilentlyContinue) { Get-SequenceFinishedVMName } else { $c.VMName }
            if ($finishedVM -and $finishedVM -ne $c.VMName) {
                $c.VMName = $finishedVM
                $c.NewVMName = $finishedVM
            }
            if ($attemptOk) {
                Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_b59032415dc73ae4' -FormatValues ($c.StepNum, $c.StepCount, $attempt, $maxAttempts) -FormatBindings @{ stepNum = '0'; stepCount = '1'; attempt = '2'; maxAttempts = '3' })
                break
            }
            # See https://yuruna.link/4213a0b3-0162
            $attemptVerbEntry = Get-SequenceAction -Name $script:Fail.LastFailedAction
            if ($attemptVerbEntry -and $attemptVerbEntry.Severity -eq 'hard' -and
                (Get-Command Save-StepFailureEvidence -ErrorAction SilentlyContinue)) {
                $evidenceArguments = @{ VMName=$c.VMName; Label=("step{0}-attempt{1}" -f $c.StepNum, $attempt); WhatIf=$false }
                $diagnosticRecord = $null
                if ([string]$c.Step.restartVMBeforeRetry -in @('coldPowerCycle', 'arm64HyperVColdPowerCycle', 'arm64HyperVInstallerBoot') -or
                    $script:Fail.WaitForTextConsoleSecondOpinion) {
                    $diagnosticRecord = [ordered]@{
                        vmName = [string]$c.VMName
                        hostPlatform = [string]$c.HostPlatform
                        architecture = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
                        captureStartupSnapshot = ([string]$c.Step.restartVMBeforeRetry -in @('coldPowerCycle', 'arm64HyperVColdPowerCycle', 'arm64HyperVInstallerBoot'))
                        vmState = 'unknown'
                        consoleSecondOpinion = $script:Fail.WaitForTextConsoleSecondOpinion
                    }
                    if (Get-Command Get-VMState -ErrorAction SilentlyContinue) {
                        try {
                            $observedState = [string](Get-VMState -VMName $c.VMName)
                            if (-not [string]::IsNullOrWhiteSpace($observedState)) { $diagnosticRecord.vmState = $observedState }
                        } catch { Write-Verbose "vm-state-unavailable phase=pre-restart exceptionType=$($_.Exception.GetType().Name)" }
                    }
                    if ((Get-Command Save-StepFailureEvidence).Parameters.ContainsKey('DiagnosticRecord')) {
                        $evidenceArguments.DiagnosticRecord = $diagnosticRecord
                    }
                }
                # The failed step's start dates the log root's OCR text: a wait
                # that read none leaves an earlier wait's file there.
                if ($script:Fail.LastFailedStepStartedUtc -and
                    (Get-Command Save-StepFailureEvidence).Parameters.ContainsKey('StepStartedUtc')) {
                    $evidenceArguments.StepStartedUtc = $script:Fail.LastFailedStepStartedUtc
                }
                $evidenceRel = Save-StepFailureEvidence @evidenceArguments
            } else {
                $evidenceRel = $null
            }

            # A failed login wait retains the installer stage even when later
            # frames scroll its marker away or become unreadable. Without a
            # successful login, that evidence cannot justify booting the target
            # disk: the installer may not have finished its late commands.
            # OCR often renders the q in Subiquity as g.
            $attemptInstallerStage = [string]$script:Fail.WaitForTextInstallerStage
            $installerRunning = (
                -not [string]::IsNullOrWhiteSpace($attemptInstallerStage) -or
                [string]$script:Fail.WaitForTextOcrTail -match '(?i)\bsubi[qg]uity/'
            )
            # The attempt's processors as its wait last read them, and the
            # installer stage its OCR showed, as the failure record reads them,
            # so boot-wedge shapes and restarts of a progressing install can be
            # counted from the event stream alone.
            $processorSummary = Get-GuestProcessorWindowSummary -LivelockVerdict $script:Fail.WaitForTextGuestLivelock
            $attemptInstallerStageSeconds = if ($attemptInstallerStage) { [int]$script:Fail.WaitForTextInstallerStageSeconds } else { 0 }

            # Structured per-attempt record so a flaky retry is queryable in the
            # cycle NDJSON stream, not just the human log. evidencePath carries
            # the capture above so a consumer can reach the frames without
            # knowing the naming convention.
            if (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue) {
                Send-CycleEventSafely -EventRecord @{
                    timestamp    = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                    event        = 'retry_attempt'
                    stack        = 'sequence'
                    attempt      = [int]$attempt
                    maxAttempts  = [int]$maxAttempts
                    description  = [string]$c.Description
                    vmName       = [string]$c.VMName
                    failureClass = [string]$(if ($attemptVerbEntry) { $attemptVerbEntry.FailureClass } else { 'unknown' })
                    severity     = [string]$(if ($attemptVerbEntry) { $attemptVerbEntry.Severity }     else { 'unknown' })
                    evidencePath = [string]$evidenceRel
                    # Whether the hypervisor saw the guest livelocked when the
                    # attempt failed, so restarts it justified are queryable.
                    guestLivelocked        = [bool]$script:Fail.WaitForTextGuestLivelocked
                    guestLivelockedSeconds = [int]$(if ($script:Fail.WaitForTextGuestLivelock) { $script:Fail.WaitForTextGuestLivelock.LivelockedSeconds } else { 0 })
                    # Why the attempt's wait ended early on a display that
                    # stopped presenting frames, or $null, so restarts a
                    # display stall justified are queryable too.
                    guestDisplayStall      = $script:Fail.WaitForTextDisplayStallEnd
                    # Why the attempt's wait ended early on a wedged guest
                    # kernel (the rule that held and its readings), or $null.
                    guestKernelStallEnd    = $script:Fail.WaitForTextKernelStallEnd
                    # $null when no host recording read the processors.
                    stormedProcessors      = $processorSummary.stormedProcessors
                    noInterruptsServicedProcessors = $processorSummary.noInterruptsServicedProcessors
                    longestNoInterruptsServicedSeconds = $processorSummary.longestNoInterruptsServicedSeconds
                    # Whether the live installer was still on screen, which
                    # decides whether a cold restart must boot the installer DVD.
                    installerRunning       = [bool]$installerRunning
                    # '' and 0 when the attempt's OCR showed no installer stage.
                    installerStage         = $attemptInstallerStage
                    installerStageUnchangedSeconds = $attemptInstallerStageSeconds
                    consoleSecondOpinion = $script:Fail.WaitForTextConsoleSecondOpinion
                    ok           = $false
                }
            }
            if ($attempt -lt $maxAttempts) {
                $restartMode = [string]$c.Step.restartVMBeforeRetry
                $nativeArm64HyperV = Test-Arm64HyperVColdPowerCycleMode -Mode $restartMode -HostPlatform $c.HostPlatform
                $restartableLoginOcrTimeout = (
                    ([string]$script:Fail.LastFailedAction -eq 'waitForTextWithNudge' -or
                        ($passwordColdRetry -and [string]$script:Fail.LastFailedAction -eq 'passwdPrompt' -and
                            [string]$script:Fail.StepFailurePhase -eq 'wait' -and $script:Fail.WaitForTextDisplayStallEnd)) -and
                    -not $script:Fail.WaitForTextMatchedFailurePattern -and
                    -not $script:Fail.WaitForTextConsoleFlood
                )
                if ($genericColdRetry) {
                    if ([string]::IsNullOrWhiteSpace([string]$evidenceRel)) { $retrySuppressionReason = 'startup-diagnostics-unavailable' }
                    elseif (-not $restartableLoginOcrTimeout) { $retrySuppressionReason = 'login-wait-failure-not-restartable' }
                    elseif ($installerRunning -and -not (Get-Command Set-VMInstallerMediaFirstBoot -ErrorAction SilentlyContinue)) {
                        $retrySuppressionReason = 'installer-media-selection-unsupported'
                        $c.ColdPowerCycleResult = [ordered]@{
                            phase='capability';reasonCode=$retrySuppressionReason;outcome='refused'
                            requiredCommand='Set-VMInstallerMediaFirstBoot';initialState=[string]$diagnosticRecord.vmState
                            vmName=[string]$c.VMName;hostPlatform=[string]$c.HostPlatform
                        }
                    }
                }
                if ($installerBootRetry) {
                    $retrySuppressionReason = if ([string]$script:Fail.LastFailedAction -ne 'waitForAndEnter') {
                        'failed action is not installer confirmation'
                    } elseif ($script:Fail.WaitForTextMatchedFailurePattern) {
                        'installer reported a failure pattern'
                    } elseif ($script:Fail.WaitForTextConsoleFlood) {
                        'console flood prevents a safe restart'
                    } elseif ($script:Fail.WaitForTextGuestLivelocked) {
                        # See https://yuruna.link/4213a0b3-0163
                        if ([string]$script:Fail.WaitForTextOcrTail -match '(?im)\blogin:') {
                            'installed guest login is visible'
                        } else { '' }
                    } elseif ([string]$script:Fail.WaitForTextOcrTail -notmatch '(?i)/scripts/casper-|Setting up console keyboard') {
                        'installer is beyond the boot phase or boot phase is unproven'
                    } elseif (-not $script:Fail.WaitForTextGuestBootStalled) {
                        'independent static-guest verdict is missing'
                    } else { '' }
                }
                # A send the host can never make fails identically on the next
                # attempt, so the attempt would only repeat it.
                if (-not $retrySuppressionReason -and (Test-StepHostInputFaultDeterministic -State $script:Fail)) {
                    $retrySuppressionReason = 'deterministic-input-fault'
                }
                # A click that may have reached the guest would be made twice by another attempt.
                if (-not $retrySuppressionReason -and (Test-StepHostClickDeliveryUncertain -State $script:Fail)) {
                    $retrySuppressionReason = 'uncertain-click-delivery'
                }
                if ($retrySuppressionReason) {
                    # Missing or live-frame evidence is not permission to cut
                    # power. End this specialized retry without replaying input.
                    if (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue) {
                        Send-CycleEventSafely -EventRecord @{
                            timestamp = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                            event = 'retry_suppressed'; stack = 'sequence'
                            attempt = [int]$attempt; maxAttempts = [int]$maxAttempts
                            configuredMaxAttempts = [int]$configuredMaxAttempts
                            permittedMaxAttempts = [int]$permittedMaxAttempts
                            reason = [string]$retrySuppressionReason
                            hostPlatform = [string]$c.HostPlatform
                            requiredCommand = $(if ($retrySuppressionReason -eq 'installer-media-selection-unsupported') { 'Set-VMInstallerMediaFirstBoot' } else { '' })
                            recovery = $c.ColdPowerCycleResult
                            description = [string]$c.Description; vmName = [string]$c.VMName
                        }
                    }
                    $maxAttempts = $attempt
                    break
                }
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_5e0f817304f680f9' -FormatValues ($c.StepNum, $c.StepCount, $attempt, $maxAttempts, $innerSteps.Count) -FormatBindings @{ stepNum = '0'; stepCount = '1'; attempt = '2'; maxAttempts = '3'; count = '4' })
                # See https://yuruna.link/4213a0b3-0163
                if (($genericColdRetry -or $nativeArm64HyperV) -and ($restartableLoginOcrTimeout -or $installerBootRetry)) {
                    # An unfinished install must restart from the DVD: its target
                    # may already outrank the DVD while lacking its late-commands.
                    # The installer-confirmation retry runs before curtin, while
                    # the DVD still boots first.
                    $bootInstallerMedia = $installerRunning -and -not $installerBootRetry
                    $restarted = if ($genericColdRetry) {
                        Invoke-SequenceColdPowerCycle -Context $c -BootInstallerMedia:$bootInstallerMedia
                    } else { Invoke-Arm64HyperVColdPowerCycle -Context $c -BootInstallerMedia:$bootInstallerMedia }
                    if ($c.ColdPowerCycleResult -and (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue)) {
                        Send-CycleEventSafely -EventRecord @{
                            timestamp = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
                            event = 'retry_vm_restart'; stack = 'sequence'; attempt = [int]$attempt
                            maxAttempts = [int]$maxAttempts; vmName = [string]$c.VMName; hostPlatform = [string]$c.HostPlatform
                            mode = $restartMode; ok = [bool]$restarted; recovery = $c.ColdPowerCycleResult
                            # The failed wait's display stall, when that is what ended it.
                            guestDisplayStall = $script:Fail.WaitForTextDisplayStallEnd
                        }
                    }
                    if (-not $restarted) {
                        $failureReason = if ($c.ColdPowerCycleResult) { [string]$c.ColdPowerCycleResult.reasonCode } else { 'unconfirmed-restart' }
                        $script:Fail.LastFailureLabel = "retry VM cold restart failed after attempt ${attempt}: $failureReason"
                        $script:Fail.LastFailureDescription = $c.Description
                        $script:Fail.LastFailureFromStep = [string]$c.Step.fromStep
                        $script:Fail.LastFailedAction = 'retry'
                        $script:Fail.LastFailedStepNumber = $c.StepNum
                        return $false
                    }

                    # Run only the explicitly declared boot-recovery steps before
                    # retrying the login wait. An incomplete install can re-answer
                    # its live-ISO confirmation; an installed guest can simply
                    # settle. These steps never run when no power cycle happened.
                    $stepsAfterVMRestart = if ($stepsAfterVMRestartMarked) { $stepsAfterVMRestartMarked } else { @($c.Step.stepsAfterVMRestart) }
                    if ($c.Step.stepsAfterVMRestart -and $stepsAfterVMRestart.Count -gt 0) {
                        $restartRecoveryOk = & $c.InvokeStepBlock -Steps $stepsAfterVMRestart `
                            -ParentOrdinal $c.StepNum -ParentAction 'retry' -ParentAttempt $attempt
                        if (-not $restartRecoveryOk) {
                            $c.OriginatingStepInvocationId = $script:Fail.OriginatingStepInvocationId
                            $c.OriginatingSequenceInvocationId = $script:Fail.OriginatingSequenceInvocationId
                            $c.OriginatingProgressAdvisory = $script:Fail.StepProgressAdvisory
                            $script:Fail.LastFailureLabel = "retry VM startup recovery failed after attempt ${attempt}: $($script:Fail.LastFailureLabel)"
                            $script:Fail.LastFailedStepNumber = $c.StepNum
                            return $false
                        }
                    }
                }
                # See https://yuruna.link/4213a0b3-0164
                try {
                    $stepHbFile = Join-Path $env:YURUNA_RUNTIME_DIR 'runner.stepHeartbeat'
                    [System.IO.File]::WriteAllText($stepHbFile, [DateTime]::UtcNow.ToString('o'))
                } catch {
                    Write-Verbose "runner.stepHeartbeat refresh (retry backoff) failed: $($_.Exception.Message)"
                }
                Start-Sleep -Milliseconds (Get-PollDelayMs -Attempt $attempt)
            }
        }
        if (-not $attemptOk) {
            # Keep the evidence identity as the stack restores each wrapper's
            # own ID. Nested retries forward the same deepest failed leaf.
            $c.OriginatingStepInvocationId = $script:Fail.OriginatingStepInvocationId
            $c.OriginatingSequenceInvocationId = $script:Fail.OriginatingSequenceInvocationId
            $c.OriginatingProgressAdvisory = $script:Fail.StepProgressAdvisory
            # Capture the deepest inner verb's classification BEFORE the
            # outer per-step block overwrites $script:Fail.LastFailedAction
            # with 'retry'. Without this, v2's failureClass collapses to
            # 'retry_exhausted' alone and a remediator can't distinguish
            # the inner cause (OCR timeout vs host_io_blocked vs ...).
            $innerVerbEntry = Get-SequenceAction -Name $script:Fail.LastFailedAction
            $script:Fail.LastInnerFailedAction        = [string]$script:Fail.LastFailedAction
            # An inner handler that threw is classified unknown, as its own
            # record is: the verb's registered class describes another failure.
            $innerThrew = $script:Fail.StepHandlerError -and
                [string]$script:Fail.StepHandlerError['stepInvocationId'] -ceq [string]$script:Fail.LastFailedStepInvocationId
            $innerInputDeterministic = (-not $innerThrew) -and (Test-StepHostInputFaultDeterministic -State $script:Fail)
            # The wait's serial-backed display verdict must survive exhaustion:
            # its registered OCR or password class describes a different cause.
            # Explicit guest statements and kernel evidence retain precedence.
            $innerDisplayStalled = (-not $innerThrew) -and $script:Fail.WaitForTextDisplayStallEnd -and
                -not $script:Fail.WaitForTextMatchedFailurePattern -and -not $script:Fail.StepDeployResult -and
                -not $script:Fail.WaitForTextKernelStallEnd -and -not $script:Fail.WaitForTextGuestLivelocked
            # A page step's own account names its class. Read by the originating
            # leaf, so the class also survives a retry nested in this one.
            $innerWebFailure = if ($innerThrew) { $null } else {
                Get-StepWebFailureClass -State $script:Fail `
                    -StepInvocationID ([string]$script:Fail.OriginatingStepInvocationId) }
            $script:Fail.LastInnerFailureClass        = if ($innerInputDeterministic) { 'plan_invalid' }
                elseif ($innerDisplayStalled) { 'guest_display_stalled' }
                elseif ($innerWebFailure) { [string]$innerWebFailure.FailureClass }
                elseif ($innerVerbEntry -and -not $innerThrew) { [string]$innerVerbEntry.FailureClass } else { 'unknown' }
            $script:Fail.LastInnerSeverity            = if ($innerVerbEntry) { [string]$innerVerbEntry.Severity }     else { 'unknown' }
            # [string[]] cast prevents the single-element unwrap so a
            # downstream consumer of $script:Fail.LastInnerSuggestedRecoveries
            # (innerSuggestedRecoveries field on step_failure NDJSON)
            # always sees a JSON array. Two-step assignment so an empty
            # SuggestedRecoveries does not collapse to $null via the
            # if-pipeline flatten.
            $script:Fail.LastInnerSuggestedRecoveries = [string[]]@()
            if ($innerInputDeterministic) {
                $script:Fail.LastInnerSuggestedRecoveries = [string[]]@('pause_and_inspect')
            } elseif ($innerDisplayStalled) {
                $script:Fail.LastInnerSuggestedRecoveries = [string[]]@('restart_from_snapshot','pause_and_inspect')
            } elseif ($innerWebFailure) {
                $script:Fail.LastInnerSuggestedRecoveries = [string[]]@($innerWebFailure.SuggestedRecoveries)
            } elseif ($innerVerbEntry -and $null -ne $innerVerbEntry.SuggestedRecoveries) {
                $script:Fail.LastInnerSuggestedRecoveries = [string[]]@($innerVerbEntry.SuggestedRecoveries)
            }
            # Retry ladder exhausted -- emit a structured terminal record carrying
            # the deepest inner cause (the outer class collapses to retry_exhausted).
            if (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue) {
                Send-CycleEventSafely -EventRecord @{
                    timestamp    = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                    event        = 'retry_exhausted'
                    stack        = 'sequence'
                    attempt      = [int]$maxAttempts
                    maxAttempts  = [int]$maxAttempts
                    configuredMaxAttempts = [int]$configuredMaxAttempts
                    permittedMaxAttempts = [int]$permittedMaxAttempts
                    retrySuppressionReason = [string]$retrySuppressionReason
                    description  = [string]$c.Description
                    failureClass = [string]$script:Fail.LastInnerFailureClass
                    severity     = [string]$script:Fail.LastInnerSeverity
                }
            }
            $script:Fail.LastFailureLabel = if ($retrySuppressionReason) {
                "retry stopped after $maxAttempts/$permittedMaxAttempts permitted attempts ($retrySuppressionReason): $($script:Fail.LastFailureLabel)"
            } else {
                "retry exhausted ($maxAttempts attempts): $($script:Fail.LastFailureLabel)"
            }
            $script:Fail.LastFailedStepNumber = $c.StepNum
            return $false
        }
        return $true
    }
# recoverFromSnapshot -- declarative auto-recovery primitive.
# Fires AFTER a prior step's failure when $script:Fail.LastFailedAction is
# set and matches the trigger condition. Restores a known snapshot and
# starts the VM, leaving the sequence to continue with a clean guest.
Register-SequenceAction -Name 'recoverFromSnapshot' -ReplaySafety 'restore-point' -HostIORequirement @() -OcrRequired $false `
    -FailureClass 'snapshot_restore_failed' -Severity 'soft' -SuggestedRecoveries @('operator_intervention_required') `
    -Description (Format-YurunaOperatorMessage -Key 'runner.operator_ecc35158d6b76576') `
    -FailureLabel { param($c) "recoverFromSnapshot: `"$(& $c.ExpandVariable $c.Step.id $c.Vars)`"" } `
    -Handler {
        param([hashtable]$c)
        # No-op when the prior step succeeded -- this verb only fires on
        # failure of an earlier step in the same sequence. $script:Fail.Last-
        # FailedStepNumber is set by the engine's failure path.
        $priorFailed = ($null -ne $script:Fail.LastFailedStepNumber -and $script:Fail.LastFailedStepNumber -ne 0)
        if (-not $priorFailed) {
            Write-Debug "      recoverFromSnapshot: no prior failure; skipping."
            return $true
        }
        $snapID = & $c.ExpandVariable $c.Step.id $c.Vars
        if (-not $snapID) { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_d93099009c5a7d59'); return $false }
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_daae4716ca62f521' -Arguments @{ lastFailedStepNumber = "$($script:Fail.LastFailedStepNumber)"; snapId = "$snapID"; vmName = "$($c.VMName)" })
        if (-not (Restore-SequenceSnapshot -c $c -snapID $snapID -HandlerName 'recoverFromSnapshot')) { return $false }
        # Clear the failed-step marker so downstream steps see a clean state.
        $script:Fail.LastFailedStepNumber = 0
        $script:Fail.LastFailureLabel     = $null
        $script:Fail.LastFailedAction     = $null
        return $true
    }

# The page verbs. The one import of their module: the engine, the capability
# check and every suite that loads this catalog read the same verbs, and a
# forced import of the engine registers them again after Clear-SequenceAction.
Import-Module (Join-Path $PSScriptRoot 'Test.WebHandler.psm1') -Force -DisableNameChecking -Global

# No Export-ModuleMember: every public surface for this module is the
# side-effect of the Register-SequenceAction calls above, which write
# into the Test.Action registry. The engine reads from that
# registry; nothing imports symbols from here directly.
