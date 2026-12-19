<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42479415-ffbe-4fef-9daa-15edda547208
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test runner inner-loop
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
    Per-cycle helpers for the single-cycle inner runner
    ([Invoke-InnerRunner.ps1](Invoke-InnerRunner.ps1)).
.DESCRIPTION
    Holds the cycle-scoped helpers the inner runner threads through one
    cycle: an exit-path timeline log (sibling of the outer's Write-OuterLog),
    the working-tree-drift guard that warns when the host runs uncommitted
    code while guests only ever see `git archive HEAD`, and the per-step
    caching-proxy-service reachability probe that surfaces the moment a roamed host
    network strands guests configured with a now-unreachable proxy URL.

    These functions are imported with the Inner module set so a mid-run
    `git pull` refreshes them in lockstep with the rest of the cycle code.
#>

# The cycle's rename-stable identity (no .incomplete / .aborted.<UTC> suffix) so log
# lines + URLs built mid-cycle resolve to the post-rename <base>/ location once
# Stop-LogFile moves the folder. Get-CycleFolderIdentity lives in sibling Test.Log;
# fall back to the raw leaf when Test.Log is not imported for this cycle.
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Configuration.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Test.SequenceResolve.psm1') -DisableNameChecking
# The runner gate the cycle-start sites consult and the readiness helpers the
# preflight inner uses; imported here so no inner can run without them.
Import-Module (Join-Path $PSScriptRoot 'Test.SingleInstance.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Test.Prelude.psm1') -Function Test-CycleShutdownRequested -DisableNameChecking
# Write-RunnerStepHeartbeat, the one writer of the heartbeat the watchdog judges.
Import-Module (Join-Path $PSScriptRoot 'Test.RunnerHeartbeat.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Test.DiagnosticPreservation.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Test.SourceSelection.psm1') -DisableNameChecking
function Get-StableCycleBaseName {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
        Justification = '$global:__YurunaCycleFolder is the cross-module per-cycle folder handle the inner runner threads through its helpers; reading it derives the cycle''s rename-stable identity for the URLs/log lines built mid-cycle.')]
    param()
    if (Get-Command Get-CycleFolderIdentity -ErrorAction SilentlyContinue) {
        Get-CycleFolderIdentity -Path $global:__YurunaCycleFolder
    } else {
        Split-Path -Leaf $global:__YurunaCycleFolder
    }
}

# Sibling of the outer's Write-OuterLog (Test.OuterRunner.psm1). Lets the
# inner record where it is in its own exit path so a hang between
# "cycleDelaySeconds wait complete" and the outer's "back in control" line is
# pinpointable: if inner.<exit-step> entries land on outer.log but the outer's
# "back in control" never does, the hang is in Start-Process / WaitForExit; if
# they stop mid-cleanup, the inner itself is wedged on a specific cmdlet.
function Write-InnerLog {
<#
.SYNOPSIS
    Append a timestamped "[inner]" line to the runtime dir's outer.log so the
    inner runner's exit-path progress is visible alongside the outer's entries.
#>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Message)
    $stamp = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK', [Globalization.CultureInfo]::InvariantCulture)
    try {
        Add-Content -LiteralPath (Join-Path $env:YURUNA_RUNTIME_DIR 'outer.log') `
            -Value "$stamp [inner] $Message" -Encoding utf8 -ErrorAction Stop
    } catch {
        Write-Verbose "outer.log write failed (nonfatal): $($_.Exception.Message)"
    }
}

# --- REGION: Cycle-start guard: warn on working-tree drift vs HEAD
# See https://yuruna.link/4213a0b3-00e1
function Convert-LocalRepoUrlToPath {
<#
.SYNOPSIS
    Resolve a local repository URL to its file system path, accepting a
    file:/// URL or a bare drive-letter path; returns $null for anything else.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return $null }
    if ($Url -match '^file:') {
        try { return ([uri]$Url).LocalPath } catch { return $null }
    }
    if ([IO.Path]::IsPathFullyQualified($Url) -or $Url -match '^[A-Za-z]:[\\/]') { return $Url }
    return $null
}

<#
.SYNOPSIS
    Warn (via Write-Warning, bypassing logLevel) when the framework or project
    repo has uncommitted changes, since the guest-facing `git archive HEAD`
    tarballs ship only committed content and will not include them.
#>
function Write-UncommittedChangesWarning {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [string]$ProjectUrl
    )

    foreach ($pair in @(
        @{ Label = 'Framework';      Path = $RepoRoot;                                       Endpoint = '/yuruna-archive.tar.gz' }
        @{ Label = 'Project source'; Path = (Convert-LocalRepoUrlToPath -Url $ProjectUrl); Endpoint = '/yuruna-project-archive.tar.gz (via Update-ProjectClone)' }
    )) {
        if (-not $pair.Path) { continue }
        if (-not (Test-Path -LiteralPath $pair.Path)) { continue }
        # `git -C` happily runs in any dir; `git status --porcelain` exits
        # non-zero in a non-repo, which we swallow as "not a repo, skip".
        $out = & git -C $pair.Path status --porcelain 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $out) { continue }
        $lines = @($out -split "`r?`n" | Where-Object { $_ })
        Write-Warning ""
        Write-Warning "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_a2ab6a064c7d5e2a' -Arguments @{ label = "$($pair.Label)"; path = "$($pair.Path)"; count = "$($lines.Count)"; endpoint = "$($pair.Endpoint)" })
        foreach ($l in ($lines | Select-Object -First 10)) { Write-Warning "    $l" }
        if ($lines.Count -gt 10) { Write-Warning "    ... and $($lines.Count - 10) more" }
        Write-Warning "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
        Write-Warning ""
    }
}

# --- REGION: Helper: pre-step caching proxy reachability check
# See https://yuruna.link/4213a0b3-00e2
$script:CachingProxyServiceLastReachable = $true
<#
.SYNOPSIS
    TCP-probe the startup-detected caching-proxy-service URL before a step and emit a
    coherent transition log (one-shot LOST warning, terse still-unreachable
    notes, recovered note) so a mid-cycle host network roam is visible.
#>
function Assert-CachingProxyServiceStillReachable {
    param(
        [string]$ProxyUrl,
        [string]$StepName,
        [string]$GuestKey
    )
    if (-not $ProxyUrl) { return }
    if ($ProxyUrl -notmatch '^http://([0-9.]+):(\d+)') { return }
    $ip   = $matches[1]
    $port = [int]$matches[2]

    # 3s cap, not 1s: a remote/cross-host cache (UTM/macOS squid over bridged
    # networking) takes 600ms-1s+ to ACCEPT, so a 1s probe produced spurious
    # per-step "Caching proxy LOST" warnings on a healthy remote proxy. The cap
    # only matters when the port is slow/down; a fast cache returns on accept.
    $result    = Get-TcpConnectionOutcome -IPAddress $ip -Port $port -TimeoutMs 3000
    $reachable = [bool]$result.Reachable

    if ($reachable) {
        if (-not $script:CachingProxyServiceLastReachable) {
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_9f9c9f6b7eefac8d' -Arguments @{ guestKey = "$GuestKey"; stepName = "$StepName"; proxyUrl = "$ProxyUrl" })
        }
    } else {
        if ($script:CachingProxyServiceLastReachable) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_edce2aba41f4ffee' -Arguments @{ guestKey = "${GuestKey}"; stepName = "${StepName}"; proxyUrl = "$(Get-TcpOutcomeExplanation -Outcome $result -Endpoint $ProxyUrl)" })
            # The two failures point in opposite directions, so they get
            # opposite advice. A refusal is the cache VM itself answering that
            # squid is not listening -- the shape a cache rebuilt mid-cycle
            # leaves while its provisioning restarts the service -- and no
            # amount of looking at the host network explains it.
            if ($result.Outcome -eq 'refused') {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_6ec6add9e9a298c1')
            } else {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_5c27b4a69c555ca9')
            }
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_34557efae38c225b')
        } else {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_017062b3512faede' -Arguments @{ guestKey = "$GuestKey"; stepName = "$StepName"; outcome = "$($result.Outcome)"; elapsedMs = "$($result.ElapsedMs)" })
        }
    }
    $script:CachingProxyServiceLastReachable = $reachable
}

# --- REGION: Per-cycle config reload
# Resolve the reloadable per-cycle knobs (with their defaults) from a parsed
# test.config.yml. The cycle-start initializer and the mid-cycle reload share
# one rule-set here so they cannot drift. A 0 / absent value falls through to
# the default (the runner's historical truthiness check), and CycleDelaySeconds falls
# back to -CycleDelaySecondsFallback (the runner's -CycleDelaySeconds parameter) when
# the config key is absent so a cmdline override survives a config edit.
function Get-RunnerReloadableConfig {
<#
.SYNOPSIS
    Resolve the reloadable per-cycle knobs (StopOnFailure, VM start timeout,
    boot delay, image refresh hours, cycle delay) from a parsed test.config.yml,
    falling back to defaults so the initializer and the mid-cycle reload agree.
.OUTPUTS
    [System.Collections.Specialized.OrderedDictionary] the resolved knob values.
#>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][AllowNull()]$Config,
        [Parameter(Mandatory)][int]$CycleDelaySecondsFallback
    )
    $tc = if ($Config -is [System.Collections.IDictionary]) { $Config['cycle'] } else { $null }
    $vs = if ($Config -is [System.Collections.IDictionary]) { $Config['vmStart'] }  else { $null }
    $vi = if ($Config -is [System.Collections.IDictionary]) { $Config['vmImage'] }  else { $null }
    $gq = if ($tc -is [System.Collections.IDictionary]) { $tc['guestQuarantine'] } else { $null }
    $wr = if ($tc -is [System.Collections.IDictionary]) { $tc['warmResume'] } else { $null }
    return [ordered]@{
        StopOnFailure        = if ($tc -is [System.Collections.IDictionary] -and $tc.Contains('stopOnFailure')) { [bool]$tc['stopOnFailure'] } else { $false }
        VmStartTimeoutSeconds       = if ($vs -is [System.Collections.IDictionary] -and $vs['startTimeoutSeconds']) { [int]$vs['startTimeoutSeconds'] } else { 120 }
        VmBootDelaySeconds          = if ($vs -is [System.Collections.IDictionary] -and $vs['bootDelaySeconds'])    { [int]$vs['bootDelaySeconds'] }    else { 15 }
        GetImageRefreshSeconds = if ($vi -is [System.Collections.IDictionary] -and $vi['refreshIntervalSeconds'])        { [int]$vi['refreshIntervalSeconds'] }        else { 86400 }
        CycleDelaySeconds           = if ($tc -is [System.Collections.IDictionary] -and $tc['cycleDelaySeconds'])   { [int]$tc['cycleDelaySeconds'] }   else { $CycleDelaySecondsFallback }
        # Guest quarantine / circuit breaker: default ON. A guest that fails N
        # times in a row with the SAME failureClass is skipped for up to
        # SkipCycles cycles or until a framework/project commit changes, so a
        # deterministically-broken guest stops costing a full provision+deploy
        # every cycle. Set enabled:false to disable.
        GuestQuarantineEnabled    = if ($gq -is [System.Collections.IDictionary] -and $gq.Contains('enabled')) { [bool]$gq['enabled'] } else { $true }
        GuestQuarantineFailures   = if ($gq -is [System.Collections.IDictionary] -and $gq['failuresToQuarantine']) { [int]$gq['failuresToQuarantine'] } else { 3 }
        GuestQuarantineSkipCycles = if ($gq -is [System.Collections.IDictionary] -and $gq['skipCycles'])           { [int]$gq['skipCycles'] }           else { 5 }
        # Warm-resume: default ON. On an eligible transient workload failure the
        # failed sequence is re-run from its last-good step on the same live VM
        # (up to maxAttempts) before the guest is torn down, so a late-step blip
        # doesn't redo the whole install. Set enabled:false to disable.
        WarmResumeEnabled     = if ($wr -is [System.Collections.IDictionary] -and $wr.Contains('enabled')) { [bool]$wr['enabled'] } else { $true }
        WarmResumeMaxAttempts = if ($wr -is [System.Collections.IDictionary] -and $wr['maxAttempts'])      { [int]$wr['maxAttempts'] }      else { 2 }
    }
}

# Build the mutable per-run config state threaded through Sync-RunnerCycleConfig:
# the immutable inputs (cmdline log level, the -CycleDelaySeconds fallback), the
# reloadable knobs seeded to their defaults.
function New-RunnerConfigState {
<#
.SYNOPSIS
    Build the mutable per-run config-state hashtable threaded through
    Sync-RunnerCycleConfig: immutable inputs and the reloadable knobs
    seeded to their defaults.
.OUTPUTS
    [hashtable] the fresh config-state object.
#>
    [CmdletBinding()]
    [OutputType([hashtable])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Pure in-memory builder: returns a fresh state hashtable; changes no externally observable state.')]
    param(
        [AllowNull()][string]$CmdLineLogLevel,
        [Parameter(Mandatory)][int]$CycleDelaySecondsFallback
    )
    $defaults = Get-RunnerReloadableConfig -Config $null -CycleDelaySecondsFallback $CycleDelaySecondsFallback
    return @{
        CmdLineLogLevel      = $CmdLineLogLevel
        CycleDelaySecondsFallback   = $CycleDelaySecondsFallback
        Config               = $null
        StopOnFailure        = $defaults.StopOnFailure
        VmStartTimeoutSeconds       = $defaults.VmStartTimeoutSeconds
        VmBootDelaySeconds          = $defaults.VmBootDelaySeconds
        GetImageRefreshSeconds = $defaults.GetImageRefreshSeconds
        CycleDelaySeconds           = $defaults.CycleDelaySeconds
        GuestQuarantineEnabled    = $defaults.GuestQuarantineEnabled
        GuestQuarantineFailures   = $defaults.GuestQuarantineFailures
        GuestQuarantineSkipCycles = $defaults.GuestQuarantineSkipCycles
        WarmResumeEnabled         = $defaults.WarmResumeEnabled
        WarmResumeMaxAttempts     = $defaults.WarmResumeMaxAttempts
        # Consecutive Sync-RunnerCycleConfig 'failed' reloads and a one-shot latch,
        # so a sustained config-reload outage (the runner coasting on stale config)
        # is surfaced once instead of degrading silently. Reset on any good reload.
        SyncFailedStreak     = 0
        SyncFailureWarned    = $false
    }
}

function Sync-RunnerCycleConfig {
<#
.SYNOPSIS
    Re-read test.config.yml mid-cycle into $State so values changed via the
    host service's "Edit config" page take effect on the next step.
.DESCRIPTION
    The configuration reader reuses the parse for unchanged file contents.
    Edits made without a change in timestamp still refresh the values.

    'failed' means a read or parse failed; 'nondict' means the root was a
    scalar or sequence. In either case the previous config and knobs are
    kept. 'resolved' means the reloadable knobs were refreshed into $State.

    Intentionally does NOT reconcile against the template: schema migration is
    a cycle-start concern; re-merging mid-cycle
    would race the editor's write.
.OUTPUTS
    [string] one of 'resolved' | 'nondict' | 'failed'.
#>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$ConfigPath
    )
    try {
        $parsed = Get-YurunaConfigContent -ID test-config -Path $ConfigPath -ThrowOnError
    } catch {
        if ($_.Exception.Data['YurunaConfigIssue'] -eq 'not-mapping') { return 'nondict' }
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_4bee92025802b50e' -Arguments @{ configPath = "$ConfigPath"; value = $_.Exception.GetType().Name })
        return 'failed'
    }
    $State.Config = $parsed

    $knobs = Get-RunnerReloadableConfig -Config $State.Config -CycleDelaySecondsFallback ([int]$State.CycleDelaySecondsFallback)
    $State.StopOnFailure        = $knobs.StopOnFailure
    $State.VmStartTimeoutSeconds       = $knobs.VmStartTimeoutSeconds
    $State.VmBootDelaySeconds          = $knobs.VmBootDelaySeconds
    $State.GetImageRefreshSeconds = $knobs.GetImageRefreshSeconds
    $State.CycleDelaySeconds           = $knobs.CycleDelaySeconds
    $State.GuestQuarantineEnabled    = $knobs.GuestQuarantineEnabled
    $State.GuestQuarantineFailures   = $knobs.GuestQuarantineFailures
    $State.GuestQuarantineSkipCycles = $knobs.GuestQuarantineSkipCycles
    $State.WarmResumeEnabled         = $knobs.WarmResumeEnabled
    $State.WarmResumeMaxAttempts     = $knobs.WarmResumeMaxAttempts
    return 'resolved'
}

# Resolve the per-step log level from a config-state hashtable (the module
# sibling of the entry point's bootstrap Resolve-LogLevel): cmdline > JSON >
# 'Information', re-publishing $env:YURUNA_LOG_LEVEL for child processes.
function Resolve-RunnerLogLevel {
<#
.SYNOPSIS
    Resolve the per-step log level from a config-state hashtable (cmdline > JSON
    config > 'Information') and re-publish $env:YURUNA_LOG_LEVEL for children.
#>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$State)
    $cfg = $State.Config
    $configLevel = if ($cfg -is [System.Collections.IDictionary] -and $cfg.Contains('logLevel')) { [string]$cfg.logLevel } else { $null }
    $null = Test.LogLevel\Resolve-LogLevel -CmdLineLevel $State.CmdLineLogLevel -ConfigLevel $configLevel
}

# See https://yuruna.link/4213a0b3-00e3
function Sync-RunnerStepConfig {
<#
.SYNOPSIS
    Inner-loop per-step config hook: Sync-RunnerCycleConfig + Resolve-RunnerLogLevel
    in one call, with a one-shot warning when config reloads fail repeatedly.
.DESCRIPTION
    The caller mirrors the refreshed knobs off $State after this returns. The
    consecutive-failure counter and its one-shot latch live on $State
    (SyncFailedStreak / SyncFailureWarned) and reset on any successful reload.
#>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$ConfigPath
    )
    $syncResult = Sync-RunnerCycleConfig -State $State -ConfigPath $ConfigPath
    if ($syncResult -eq 'failed') {
        $State.SyncFailedStreak = [int]$State.SyncFailedStreak + 1
        if ($State.SyncFailedStreak -ge 3 -and -not $State.SyncFailureWarned) {
            $State.SyncFailureWarned = $true
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_0fcfc6b4604b95ee' -Arguments @{ configPath = "$ConfigPath"; syncFailedStreak = "$($State.SyncFailedStreak)" })
        }
    } else {
        $State.SyncFailedStreak = 0
        $State.SyncFailureWarned = $false
    }
    $null = Resolve-RunnerLogLevel -State $State
}

# --- REGION: Failure-artifact capture for remote inspection
function Get-FailureExecutionLogContext {
    <# .SYNOPSIS
        Resolve a failed leaf's identity without inferring a script from its log.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([System.Collections.IDictionary]$Record, [string]$VMName, [string]$GuestKey)
    $context = @{ ScriptPath=''; StepInvocationId=''; SequenceInvocationId='' }
    if (-not $Record -or $Record.vmName -cne $VMName -or $Record.guestKey -cne $GuestKey -or
        $Record.reason -notin @('step','crash')) { return $context }
    $context.StepInvocationId = [string]$Record.stepInvocationId
    $context.SequenceInvocationId = [string]$Record.sequenceInvocationId
    # A failed retry's recorder belongs to its leaf invocation.
    # A distinct outer crash keeps its own identity instead.
    if ($Record.reason -eq 'step' -and $Record.originatingStepInvocationId -and $Record.originatingSequenceInvocationId) {
        $context.StepInvocationId = [string]$Record.originatingStepInvocationId
        $context.SequenceInvocationId = [string]$Record.originatingSequenceInvocationId
    }
    # Retry labels retain the leaf's original command. Multiple distinct fetch
    # paths are ambiguous, and the captured log cannot resolve that ambiguity.
    $paths = @([regex]::Matches([string]$Record.action,
        'fetch-and-execute\.sh[ \t]+(?<path>[A-Za-z0-9_./-]+)(?=[ \t"?]|$)') |
        ForEach-Object { $_.Groups['path'].Value } | Sort-Object -Unique)
    if ($paths.Count -eq 1) { $context.ScriptPath=$paths[0] }
    return $context
}

function Get-FailureDiagnosticInvocation {
    <# .SYNOPSIS
        Use only the current guest's cycle record to identify failure evidence.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([string]$GuestFolder, [string]$VMName, [string]$GuestKey, [switch]$ForExecutionLog)
    $context = @{ StepInvocationId=''; SequenceInvocationId='' }
    if ($ForExecutionLog) { $context.ScriptPath='' }
    try {
        $path = Join-Path $GuestFolder 'last_failure.json'
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $record = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable -ErrorAction Stop
            $resolved = Get-FailureExecutionLogContext -Record $record -VMName $VMName -GuestKey $GuestKey
            foreach ($key in @($context.Keys)) { $context[$key]=$resolved[$key] }
        }
    } catch { Write-Verbose "Failure capture invocation context unavailable: $($_.Exception.Message)" }
    return $context
}

function Publish-FailureGuestRetryMarker {
    <# .SYNOPSIS
        Publish the guest retry records of a failed console fetch from its
        execution log.
    .DESCRIPTION
        The SSH verbs publish those records from the command's output as the
        step runs. A console step's output reaches the host only through the
        screen and this log, so its records are published here, once the log is
        known to be the failed leaf's own; a failure that bubbled through a
        retry names that leaf's verb in innerActionVerb. Evidence gathering must
        never fail the capture it belongs to.
    #>
    [CmdletBinding()]
    param([AllowNull()][string]$ExecutionLog, [string]$GuestFolder, [string]$VMName, [string]$GuestKey, [string]$StepInvocationID)
    try {
        if (-not (Get-Command Publish-GuestRetryMarker -ErrorAction SilentlyContinue)) { return }
        $record = Get-Content -LiteralPath (Join-Path $GuestFolder 'last_failure.json') -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        $leafVerb = if ($record.innerActionVerb) { [string]$record.innerActionVerb } else { [string]$record.actionVerb }
        if ($leafVerb -cne 'fetchAndExecute') { return }
        $null = Publish-GuestRetryMarker -Output $ExecutionLog -FromExecutionLog -GuestKey $GuestKey -VMName $VMName -StepInvocationID $StepInvocationID
    } catch { Write-Verbose "guest retry records not published: $($_.Exception.Message)" }
}

function Get-FailureExecutionSummary {
    <# .SYNOPSIS
        Describe a failed, attributed script invocation for the public dashboard.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$ExecutionLog)
    # A nested script can fail and recover. Only a failed outer wrapper
    # supplies evidence for the step, and no command arguments, URLs or raw
    # guest text are safe to copy into the unauthenticated event stream.
    if ($ExecutionLog -notmatch '(?m)^# exit code: ([1-9][0-9]{0,2})\s*(?:# ended:[^\n]*)?\s*\z') { return @{} }
    $summary = @{ command = 'fetch-and-execute.sh'; errorMessage = "exit code $($Matches[1])" }
    $tail = $ExecutionLog.Substring([Math]::Max(0, $ExecutionLog.Length - 16384))
    # BuildKit reports the failing process before its caller repeats the
    # outer docker build command. Keep only the known tool and subcommand.
    $process = [regex]::Match($tail, 'process "([^\r\n]+)" did not complete successfully', [Text.RegularExpressions.RegexOptions]::RightToLeft)
    $commandText = if ($process.Success) { $process.Groups[1].Value } else { $tail }
    $command = [regex]::Match($commandText, '\b(?:dotnet (?:restore|build|publish|test)|tofu (?:init|plan|apply)|apt-get (?:update|install)|docker (?:build|pull)|curl|wget)\b',
        [Text.RegularExpressions.RegexOptions]::RightToLeft)
    if ($command.Success) { $summary.command = $command.Value }
    $errorCode = [regex]::Match($tail, '\berror (NU[0-9]{4}|CS[0-9]{4}|MSB[0-9]{4})\b', [Text.RegularExpressions.RegexOptions]::RightToLeft)
    $cause = [regex]::Match($tail, '(?i)\b(?:Resource temporarily unavailable|Temporary failure in name resolution|Could not resolve host|Connection refused|Connection timed out|Connection reset by peer|No space left on device|Permission denied|FETCH FAILED)\b',
        [Text.RegularExpressions.RegexOptions]::RightToLeft)
    if ($errorCode.Success -or $cause.Success) {
        $summary.errorMessage = "$($errorCode.Groups[1].Value) $($cause.Value)".Trim()
    }
    # This is the last retry that gave up in the invocation. A script may
    # continue afterward, so its attempt count is separate from the exit.
    if (Get-Command Get-GuestRetryExhausted -ErrorAction SilentlyContinue) {
        $retry = Get-GuestRetryExhausted -ExecutionLog $ExecutionLog
        if ($retry.attempts -gt 0 -and $retry.maxAttempts -ge $retry.attempts) {
            $summary.attempt = $retry.attempts
            $summary.maxAttempts = $retry.maxAttempts
            if ($retry.label -cin 'curl_retry','wget_retry' -and $summary.command -eq 'fetch-and-execute.sh') {
                $summary.command = $retry.label.Split('_')[0]
                if ($retry.httpStatus -ge 400 -and $retry.httpStatus -le 599) { $summary.errorMessage = "HTTP $($retry.httpStatus)" }
            }
        }
    }
    return $summary
}

function Save-SerialConsoleKernelFault {
    <#
    .SYNOPSIS
        Read the saved serial-console.log for the guest kernel's lockup, stall,
        hung-task, oops and panic reports, into serial-console.kernel.json.
    .DESCRIPTION
        The failure record reads the console only up to the moment the step
        failed, and a kernel whose CPUs are wedged can flush held console
        output after that, so the saved log is read again, every boot of it,
        once the capture is closed. The newest 16 MiB are read. The guest's
        clock is not judged here: a log an orphaned reader kept open can hold
        an earlier VM's boots, which this VM's creation time does not bound.
        Evidence gathering must never fail the capture it belongs to. A failed
        retry attempt's evidence reads its own copy of the capture the same way
        (Save-StepFailureEvidence), before a restart deletes the capture.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$OutputDirectory)
    try {
        $logPath = Join-Path $OutputDirectory 'serial-console.log'
        if (-not (Test-Path -LiteralPath $logPath -PathType Leaf)) { return }
        if (-not (Get-Command ConvertFrom-GuestKernelFaultText -ErrorAction SilentlyContinue)) {
            Import-Module (Join-Path $PSScriptRoot 'Test.Diagnostic.psm1') -Global -ErrorAction Stop
        }
        $stream = [IO.FileStream]::new($logPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try {
            $count = [int][math]::Min($stream.Length, 16MB)
            $null = $stream.Seek($stream.Length - $count, [IO.SeekOrigin]::Begin)
            $bytes = [byte[]]::new($count)
            $read = 0
            while ($read -lt $count) {
                $chunk = $stream.Read($bytes, $read, $count - $read)
                if ($chunk -le 0) { break }
                $read += $chunk
            }
            $truncated = $stream.Length -gt $count
        } finally { $stream.Dispose() }
        $reading = ConvertFrom-GuestKernelFaultText -Text ([Text.Encoding]::UTF8.GetString($bytes, 0, $read)) -Source serial
        if (-not $reading) { return }
        $reading.truncated = $truncated
        $null = Write-YurunaStateFile -Path (Join-Path $OutputDirectory 'serial-console.kernel.json') `
            -Content ($reading | ConvertTo-Json -Depth 6) -WarnOnFailure -Confirm:$false
    } catch {
        Write-Verbose "serial console kernel reading not saved: $($_.Exception.Message)"
    }
}

function Copy-FailureArtifactsToStatusLog {
<#
.SYNOPSIS
    Gather a failed guest's evidence (screenshot frames, frozen-moment shot, OCR
    text, guest/host system diagnostics, the last fetch-and-execute log) into
    the per-guest cycle folder and link it from the cycle log and status doc.
#>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
        Justification = '$global:__YurunaCycleFolder / $global:__YurunaLogFile / $global:__YurunaCycleStartTimeUtc are the cross-module channels with Yuruna.Log for the per-cycle folder, transcript handle and evidence freshness boundary.')]
    param(
        [Parameter(Mandatory)][string]$VMName,
        # See https://yuruna.link/4213a0b3-00e4
        [string]$GuestKey = '',
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$ModulesDir,
        [AllowEmptyString()][string]$LogFile
    )
    try {
        if (-not $LogFile) { return }

        # cycleGuestDataFolder: one folder per guest per cycle, lives at
        # {cycleFolder}/{VMName}/. Pre-created at the top of the guest
        # loop so successful cycles' saveSystemDiagnostic output has a home;
        # we also call Get-CycleGuestDataFolder defensively here so the
        # function is safe to invoke even from pre-loop failure paths.
        $destSeqDir = Get-CycleGuestDataFolder -VMName $VMName
        if (-not $destSeqDir) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_9c9cf7c09b294d90')
            return
        }
        $destSeqName = Split-Path -Leaf $destSeqDir
        # Use the cycle's stable identity (no .incomplete /
        # .aborted.<UTC> suffix) so log lines + URLs constructed here
        # resolve to the post-rename location once Stop-LogFile moves
        # the folder to <base>/.
        $cycleBase   = Get-StableCycleBaseName

        # The live installer can stall before the target account accepts SSH.
        # Keep its uploaded process/log snapshot before diagnostic waits, but
        # never carry a previous cycle or cold-boot attempt into this failure.
        try {
            $installerSince = $global:__YurunaCycleStartTimeUtc -as [datetime]
            if ($installerSince -and $VMName -match '^[A-Za-z0-9][A-Za-z0-9_.-]*$') {
                if (Get-Command Get-SequenceFailureState -ErrorAction SilentlyContinue) {
                    $failedStepStart = (Get-SequenceFailureState).LastFailedStepStartedUtc -as [datetime]
                    if ($failedStepStart -and $failedStepStart -gt $installerSince) { $installerSince = $failedStepStart }
                }
                $installerSource = Join-Path $env:YURUNA_LOG_DIR "installer-progress/$VMName/latest.log"
                $installerItem = Get-Item -LiteralPath $installerSource -ErrorAction SilentlyContinue
                if ($installerItem -is [IO.FileInfo] -and $installerItem.LastWriteTimeUtc -ge $installerSince.ToUniversalTime()) {
                    Copy-Item -LiteralPath $installerItem.FullName -Destination (Join-Path $destSeqDir 'installer-progress.log') -Force -ErrorAction Stop
                }
            }
        } catch { Write-Verbose "Installer progress snapshot not retained: $($_.Exception.Message)" }

        # See https://yuruna.link/4213a0b3-00e5
        $srcSequenceDir = Get-CycleScreenDir -VMName $VMName -WhatIf:$false
        $srcScreen      = Join-Path $env:YURUNA_LOG_DIR "failure_screenshot_${VMName}.png"
        $srcOcr         = Join-Path $env:YURUNA_LOG_DIR "failure_ocr_${VMName}.txt"

        $hasFrames = (Test-Path $srcSequenceDir) -and `
            (Get-ChildItem -Path $srcSequenceDir -Filter 'raw_*.png' -File -ErrorAction SilentlyContinue).Count -gt 0
        $hasScreen = Test-Path $srcScreen
        $hasOcr    = Test-Path $srcOcr

        $copied = 0
        if ($hasFrames) {
            # Filter 'raw_*' (no extension) picks up both the .png frames
            # and their .txt OCR sidecars written by Wait-ForText, so the
            # failure dir contains pairs like raw_<stamp>.png + raw_<stamp>.txt.
            # Frame count uses the .png extension only -- .txt files are
            # supporting evidence, not separate frames.
            foreach ($f in (Get-ChildItem -Path $srcSequenceDir -Filter 'raw_*' -File | Sort-Object Name)) {
                Copy-Item -Path $f.FullName -Destination (Join-Path $destSeqDir $f.Name) -Force
                if ($f.Extension -eq '.png') { $copied++ }
            }
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_1415f98ef24fe2ae' -Arguments @{ cycleBase = "$cycleBase"; destSeqName = "$destSeqName"; copied = "$copied" })
        }
        # The guest's first evicted frames (see Add-OcrHistoryFrame): where a
        # stall began, which the frames leading up to the failure cannot show.
        $srcEarliestDir = Join-Path $srcSequenceDir 'earliest'
        if (Test-Path -LiteralPath $srcEarliestDir) {
            $earliestFrames = @(Get-ChildItem -LiteralPath $srcEarliestDir -Filter 'raw_*' -File -ErrorAction SilentlyContinue | Sort-Object Name)
            if ($earliestFrames.Count) {
                $destEarliestDir = Join-Path $destSeqDir 'earliest'
                New-Item -ItemType Directory -Path $destEarliestDir -Force | Out-Null
                foreach ($f in $earliestFrames) { Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $destEarliestDir $f.Name) -Force }
                $earliestCount = @($earliestFrames | Where-Object Extension -EQ '.png').Count
                Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_d8507ccd68520716' -Arguments @{ cycleBase = "$cycleBase"; destSeqName = "$destSeqName"; count = "$earliestCount" })
            }
        }
        if ($hasScreen) {
            # Stable filename inside the folder so the operator can spot the
            # frozen-moment shot at a glance (vs. the timestamped raw_* set).
            Copy-Item -Path $srcScreen -Destination (Join-Path $destSeqDir 'failure_screenshot.png') -Force
            if (-not $hasFrames) {
                Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_e14ec190db274975' -Arguments @{ cycleBase = "$cycleBase"; destSeqName = "$destSeqName" })
            }
        }
        if ($hasOcr) {
            Copy-Item -Path $srcOcr -Destination (Join-Path $destSeqDir 'failure_ocr.txt') -Force
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_104c124e03bd7afc' -Arguments @{ cycleBase = "$cycleBase"; destSeqName = "$destSeqName" })
        }

        # Preserve the durable host ring before any guest SSH readiness wait.
        $failureHostSnapshot = @{ Status='unavailable'; Path=$null; Reason=(Format-YurunaOperatorMessage -Key 'runner.operator_7b76367fda1c3017') }
        try {
            Import-Module (Join-Path $ModulesDir 'Test.HostSampling.psm1') -Global -ErrorAction Stop
            $failureHostSnapshot = Save-YurunaHostSampleSnapshot -DestinationDirectory $destSeqDir -RuntimeDirectory $env:YURUNA_RUNTIME_DIR
        } catch { Write-Verbose "  Host sample unavailable: $($_.Exception.Message)" }

        # Which of the two ends a failure gets blamed on -- the caching proxy
        # and the guest -- can the HOST still reach right now? Taken before the
        # guest diagnostic's own SSH attempts so it reads the network as the
        # failure left it, and before any artifact names a culprit. Leaf
        # module, imported lazily like the diagnostic: a host that never fails
        # never pays for it.
        $networkCrossCheck = $null
        try {
            if (-not (Get-Command Invoke-GuestNetworkCrossCheck -ErrorAction SilentlyContinue)) {
                Import-Module (Join-Path $ModulesDir 'Test.GuestNetworkCrossCheck.psm1') -Force -Global
            }
            $networkCrossCheck = Invoke-GuestNetworkCrossCheck -VMName $VMName -GuestKey $GuestKey -OutputDirectory $destSeqDir
            Write-Verbose "  network cross-check: $($networkCrossCheck.verdict)"
        } catch {
            Write-Verbose "  network cross-check unavailable: $($_.Exception.Message)"
        }

        # Remote system-diagnostics capture. Soft-failing: an unreachable
        # guest, a missing pwsh on the guest, a missing vault entry, all
        # degrade to a Write-Warning -- the cycle's failure flow continues
        # either way. Imported lazily so a host that never hits a failure
        # path doesn't pay the import cost.
        $failureCaptureContext = Get-FailureDiagnosticInvocation -GuestFolder $destSeqDir -VMName $VMName -GuestKey $GuestKey
        $failureDiagnostic = $null
        try {
            if (-not (Get-Command Save-GuestDiagnostic -ErrorAction SilentlyContinue)) {
                Import-Module (Join-Path $ModulesDir 'Test.Diagnostic.psm1') -Force -Global
            }
            $failureDiagnostic = Save-GuestDiagnostic -VMName $VMName -GuestKey $GuestKey -OutputFolder $destSeqDir -ID 'yuruna.failure' `
                -HostSnapshot $failureHostSnapshot @failureCaptureContext
        } catch {
            $failureDiagnostic = @{ diagnosticOutcome='unavailable'; reasonCode='capture-exception'; reason=$_.Exception.GetType().Name }
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_3f7277de3faa3266' -Arguments @{ message = "$($_.Exception.Message)" })
        }
        # The manifest may carry an SSH readiness reading; a manifest without
        # it, or a capture that produced none, reports null here.
        $failureSshReadiness = $null
        try { $failureSshReadiness = $failureDiagnostic.sshReadiness } catch { $failureSshReadiness = $null }
        $diagnosticEvent = @{
            timestamp=[datetime]::UtcNow.ToString('o'); event='failure_diagnostic'; vmName=$VMName; guestKey=$GuestKey
            stepInvocationId=$failureCaptureContext.StepInvocationId; sequenceInvocationId=$failureCaptureContext.SequenceInvocationId
            diagnosticOutcome=$failureDiagnostic.diagnosticOutcome; reasonCode=$failureDiagnostic.reasonCode
            hostSnapshot=$failureHostSnapshot; guestSnapshot=$failureDiagnostic.guestSnapshot
            networkCrossCheck=$(if ($networkCrossCheck -and $networkCrossCheck.verdict) { [string]$networkCrossCheck.verdict } else { 'unavailable' })
            sshReadiness=$failureSshReadiness
        }

        # See https://yuruna.link/4213a0b3-00e6
        $faeText = $null
        $faeVerdict = @{ state='unavailable'; reasonCode='execution-capture-unavailable' }
        try {
            if (-not (Get-Command Get-GuestExecutionLogVerdict -ErrorAction SilentlyContinue)) {
                Import-Module (Join-Path $ModulesDir 'Test.Diagnostic.psm1') -Global -ErrorAction Stop
            }
            if (-not (Get-Command 'Test.Ssh\Invoke-GuestSsh' -ErrorAction SilentlyContinue)) {
                Import-Module (Join-Path $ModulesDir 'Test.Ssh.psm1') -Force -Global -ErrorAction SilentlyContinue
            }
            $faePath   = '/tmp/yuruna-last-fetch-and-execute.log'
            $faeProbe  = "if [ -r $faePath ]; then cat $faePath; else echo '(file not present)'; fi"
            $faeResult = Test.Ssh\Invoke-GuestSsh -VMName $VMName -GuestKey $GuestKey `
                -Command $faeProbe -TimeoutSeconds 60
            if ($faeResult.success -and $faeResult.output -and ($faeResult.output -notmatch '^\(file not present\)\s*$')) {
                $faeText = Protect-GuestEvidenceText -Text ([string]$faeResult.output)
                $expectedExecution = Get-FailureDiagnosticInvocation -GuestFolder $destSeqDir -VMName $VMName -GuestKey $GuestKey -ForExecutionLog
                $faeVerdict = Get-GuestExecutionLogVerdict -ExecutionLog $faeText @expectedExecution
                if ($faeVerdict.state -eq 'current') {
                    $faeOut = Join-Path $destSeqDir 'last-fetch-and-execute.log'
                    Set-Content -LiteralPath $faeOut -Value $faeText -Encoding utf8NoBOM -NoNewline
                    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_e8c42e2c1af2dc6b' -Arguments @{ cycleBase = "$cycleBase"; destSeqName = "$destSeqName" })
                    Publish-FailureGuestRetryMarker -ExecutionLog $faeText -GuestFolder $destSeqDir -VMName $VMName `
                        -GuestKey $GuestKey -StepInvocationID $faeVerdict.stepInvocationId
                }
            } else {
                $faeVerdict.reasonCode = if ($faeResult.success) { 'execution-log-absent' } else { 'execution-ssh-unavailable' }
                Write-Verbose "  fetch-and-execute log: success=$($faeResult.success) exit=$($faeResult.exitCode) output=$($faeResult.output)"
            }
        } catch {
            $faeText = $null
            $faeVerdict = @{ state='unavailable'; reasonCode='execution-capture-error' }
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_d828298e696dacc4' -Arguments @{ message = "$($_.Exception.Message)" })
        }
        if ($faeVerdict.state -eq 'current' -and $faeVerdict.stepInvocationId -ceq $failureCaptureContext.StepInvocationId -and
            $faeVerdict.sequenceInvocationId -ceq $failureCaptureContext.SequenceInvocationId) {
            try {
                $diagnosticEvent += Get-FailureExecutionSummary -ExecutionLog $faeText
            } catch { Write-Verbose "Guest execution summary unavailable: $($_.Exception.Message)" }
        }
        Send-CycleEventSafely -EventRecord $diagnosticEvent
        Write-CycleFailureExecutionTail -ExecutionLog $faeText -VMName $VMName -GuestKey $GuestKey `
            -UnavailableReasonCode $faeVerdict.reasonCode `
            -LogPath "./status/log/$cycleBase/$destSeqName/last-fetch-and-execute.log"

        # The profiling trace that goes with the log above. Its path is recorded
        # in the log's own header, but the file itself lives on the guest and is
        # gone by the time anyone opens the cycle folder -- so the header points
        # at nothing. It holds a timestamped trace of every command the wrapper
        # ran, which is what separates "this step took two minutes" from "this
        # command took two minutes", and it is only worth having next to the log
        # it belongs to. Soft-failing like every other rung here.
        try {
            $profilePath = $null
            if ($faeVerdict.state -eq 'current' -and $faeText) {
                foreach ($faeLine in ($faeText -split "`r?`n")) {
                    if ($faeLine -match '^#\s*profile:\s*(/tmp/yuruna-fae-profile\.[A-Za-z0-9]+)\s*$') { $profilePath = $Matches[1]; break }
                }
            }
            if ($profilePath) {
                # Bounded on the guest rather than after transfer: an xtrace of a
                # long script is unbounded by nature, and the tail is where a
                # failure lands. The cut announces itself in the artifact so the
                # file is never silently partial.
                $profProbe = "if [ -r '$profilePath' ]; then " +
                             "__sz=`$(wc -c < '$profilePath'); " +
                             "if [ `"`$__sz`" -gt 400000 ]; then echo `"# (truncated: last 400000 of `$__sz bytes)`"; fi; " +
                             "tail -c 400000 '$profilePath'; " +
                             "else echo '(file not present)'; fi"
                $profResult = Test.Ssh\Invoke-GuestSsh -VMName $VMName -GuestKey $GuestKey `
                    -Command $profProbe -TimeoutSeconds 60
                if ($profResult.success -and $profResult.output -and ($profResult.output -notmatch '^\(file not present\)\s*$')) {
                    $profResult.output = Protect-GuestEvidenceText -Text ([string]$profResult.output)
                    $profOut = Join-Path $destSeqDir 'fetch-and-execute-profile.log'
                    Set-Content -LiteralPath $profOut -Value $profResult.output -Encoding utf8NoBOM -NoNewline
                    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_fabaae771467a2e2' -Arguments @{ cycleBase = "$cycleBase"; destSeqName = "$destSeqName" })
                } else {
                    Write-Verbose "  fetch-and-execute profile: nothing readable at $profilePath"
                }
            }
        } catch {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_518a128050a98b0a' -Arguments @{ message = "$($_.Exception.Message)" })
        }

        # See https://yuruna.link/4213a0b3-00e7
        try {
            $hostDiagScript = Join-Path $RepoRoot 'framework/automation/Get-SystemDiagnostic.ps1'
            $hostDiagOut    = Join-Path $destSeqDir 'host.diagnostics.txt'
            if (Test-Path -LiteralPath $hostDiagScript) {
                Invoke-BoundedHostSystemDiagnostic -ScriptPath $hostDiagScript -OutFile $hostDiagOut
                if (Test-Path -LiteralPath $hostDiagOut) {
                    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_31ca9d4862015454' -Arguments @{ cycleBase = "$cycleBase"; destSeqName = "$destSeqName" })
                }
            } else {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_96499bb7c6ab2097' -Arguments @{ hostDiagScript = "$hostDiagScript" })
            }
        } catch {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_5328fbca68e4396a' -Arguments @{ message = "$($_.Exception.Message)" })
        }

        # See https://yuruna.link/4213a0b3-00e8
        try {
            if ($IsMacOS) {
                $reportsDir = Join-Path $HOME 'Library/Logs/DiagnosticReports'
                $cycleItem  = Get-Item -LiteralPath $global:__YurunaCycleFolder -ErrorAction SilentlyContinue
                if ($cycleItem -and (Test-Path -LiteralPath $reportsDir)) {
                    $crashReports = @(Get-ChildItem -LiteralPath $reportsDir -File -ErrorAction SilentlyContinue |
                        Where-Object { $_.Name -match '^(UTM|QEMU)' -and $_.LastWriteTimeUtc -ge $cycleItem.CreationTimeUtc } |
                        Sort-Object LastWriteTimeUtc -Descending |
                        Select-Object -First 5)
                    foreach ($report in $crashReports) {
                        Copy-Item -LiteralPath $report.FullName -Destination (Join-Path $destSeqDir $report.Name) -Force
                        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_f1171073b70e7e79' -Arguments @{ cycleBase = "$cycleBase"; destSeqName = "$destSeqName"; name = "$($report.Name)" })
                    }
                }
            }
        } catch {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_082f38e63f37c36d' -Arguments @{ message = "$($_.Exception.Message)" })
        }

        # See https://yuruna.link/4213a0b3-00e9
        try {
            if (Get-Command Save-VMDhcpCapture -ErrorAction SilentlyContinue) {
                if (Save-VMDhcpCapture -VMName $VMName -OutputDirectory $destSeqDir) {
                    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_421fff6ff7e395a2' -Arguments @{ cycleBase = "$cycleBase"; destSeqName = "$destSeqName" })
                    # The capture's answer in one line: whether the guest ever
                    # asked for a lease is what separates a guest that never
                    # reached its network from a network that never answered.
                    $dhcpSummaryPath = Join-Path $destSeqDir 'dhcp.capture.summary.json'
                    if (Test-Path -LiteralPath $dhcpSummaryPath) {
                        $dhcpSummary = Get-Content -LiteralPath $dhcpSummaryPath -Raw | ConvertFrom-Json
                        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_e653bdc981ca5464' -Arguments @{
                            guestMac = "$($dhcpSummary.guestMac)"; sent = "$($dhcpSummary.sentByGuest)"
                            replies = "$($dhcpSummary.unicastToGuest)"; others = "$($dhcpSummary.fromOtherClients)"
                            clients = "$($dhcpSummary.otherClients)" })
                    }
                }
            }
        } catch {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_c8408d1fb61db057' -Arguments @{ message = "$($_.Exception.Message)" })
        }
        # The guest's own account of a silence: what it wrote to its serial port
        # while SSH and the console stopped answering. Only the Hyper-V and
        # macOS UTM drivers provide Save-VMSerialCapture; elsewhere this step
        # is skipped.
        try {
            if (Get-Command Save-VMSerialCapture -ErrorAction SilentlyContinue) {
                if (Save-VMSerialCapture -VMName $VMName -OutputDirectory $destSeqDir) {
                    Write-Output (Format-YurunaOperatorMessage -Key 'runner.m60d80be676' -Arguments @{ cycleBase = "$cycleBase"; destSeqName = "$destSeqName" })
                    Save-SerialConsoleKernelFault -OutputDirectory $destSeqDir
                }
            }
        } catch {
            Write-Verbose "serial console capture not saved: $($_.Exception.Message)"
        }
        # The host's own reading of the guest's network at failure time: adapter
        # connection, the addresses the integration services reported, the
        # neighbor cache, TCP 22 and the Hyper-V worker's recent events. The
        # serial log and the DHCP capture are what the guest said and asked;
        # this is what the host saw. Only the Hyper-V driver provides
        # Save-VMNetworkState; elsewhere this step is skipped.
        try {
            if (Get-Command Save-VMNetworkState -ErrorAction SilentlyContinue) {
                if (-not (Save-VMNetworkState -VMName $VMName -OutputDirectory $destSeqDir)) {
                    Write-Verbose "  VM network state not saved for '$VMName'."
                }
            }
        } catch {
            Write-Verbose "VM network state not saved: $($_.Exception.Message)"
        }
        # The VM's checkpoints, disk chain and storage folders, read while it is
        # still registered: a failed save or restore otherwise leaves nothing that
        # says whether a checkpoint exists, and the cycle's teardown deletes the
        # VM. Only the Hyper-V driver provides Save-VMStorageState.
        try {
            if (Get-Command Save-VMStorageState -ErrorAction SilentlyContinue) {
                if (-not (Save-VMStorageState -VMName $VMName -OutputDirectory $destSeqDir)) {
                    Write-Verbose "  VM storage state not saved for '$VMName'."
                }
            }
        } catch {
            Write-Verbose "VM storage state not saved: $($_.Exception.Message)"
        }

        # Cycle-log inline link. Label adapts to which artifact dominates so
        # the operator gets a useful description without having to open the
        # folder first. Href is relative to the log file's directory, which
        # IS the cycleFolder, so a bare "{vmName}/" jumps straight in.
        if ($global:__YurunaLogFile -and ($hasFrames -or $hasScreen -or $hasOcr)) {
            $linkLabel = if ($hasFrames) {
                "Failure screenshot sequence: $destSeqName/ ($copied frames)"
            } else {
                "Failure artifacts: $destSeqName/"
            }
            "  <a href=""$destSeqName/"">$linkLabel</a>" |
                Microsoft.PowerShell.Utility\Out-File -FilePath $global:__YurunaLogFile -Append -ErrorAction SilentlyContinue
        }

        # Persist the folder URL on the live status doc. Relative to
        # framework/runner/status/, matching the dashboard's logFileUrl() base.
        if ($GuestKey) {
            Set-GuestFailureArtifact -GuestKey $GuestKey -RelativeUrl "log/$cycleBase/$destSeqName/"
        }
    } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_489224a7c60c2a6e' -Arguments @{ value = "$_" })
    }
}

function New-CycleVMNameMap {
    <#
    .SYNOPSIS
        Map each guestSequence key to a stable VM name via Get-TestVMName.
    .DESCRIPTION
        On a pool cycle the caller passes this host's id as -HostID so members
        sharing a store never collide; the single-host path passes '' for a
        byte-identical name. No hard-coded per-guest lookup is needed.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Builds and returns an in-memory name map; changes no system state, so ShouldProcess would not fit.')]
    param(
        [AllowEmptyCollection()]$GuestList,
        [string]$Prefix,
        [string]$HostID
    )
    $map = @{}
    foreach ($GuestKey in $GuestList) {
        $map[$GuestKey] = Get-TestVMName -GuestKey $GuestKey -Prefix $Prefix -HostID $HostID
    }
    return $map
}

function Update-CycleModuleImport {
    <#
    .SYNOPSIS
        Re-import the Inner module set and the host driver with -Global -Force so a
        mid-run `git pull` propagates code changes into this cycle.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Re-imports modules into the session (the same import the cycle body already performed); no system state changes, so ShouldProcess would not fit.')]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$HostPlatform,
        [Parameter(Mandatory)][string]$ModulesDir
    )
    # Reload the shared Inner module set at every cycle boundary.
    # See https://yuruna.link/42e220c4-0008
    Initialize-YurunaEntryPointModuleSet -For Inner -ModulesDir $ModulesDir
    # See https://yuruna.link/4213a0b3-00ea
    [void](Initialize-YurunaHost -RepoRoot $RepoRoot -HostPlatform $HostPlatform)
}

function Update-CycleConfigFromTemplate {
    <#
    .SYNOPSIS
        Reconcile test.config.yml after a cycle-start pull, keeping the last
        usable settings when the reload fails.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Invoked at the cycle boundary that already owns config reconciliation.')]
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][string]$TemplatePath,
        [Parameter(Mandatory)][string]$RepoRoot,
        [AllowNull()]$PreviousConfig
    )
    try {
        if (-not (Test-Path -LiteralPath $TemplatePath)) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_bd2bb274eb562e76' -Arguments @{ templatePath = $TemplatePath })
            $content = Get-YurunaConfigContent -ID test-config -Path $ConfigPath -RepoRoot $RepoRoot -ThrowOnError
            return [pscustomobject]@{ Content = $content; Removed = @(); Seeded = $false }
        }
        return Update-YurunaConfigDocument -ID test-config -Path $ConfigPath -RepoRoot $RepoRoot -Writer 'template-overlay' -Confirm:$false
    } catch {
        if ($_.Exception.Message -like 'config-corrupt:*') {
            Write-Warning $_.Exception.Message
        } else {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_0b7720e595aaa54f' -Arguments @{ value = $_.Exception.GetType().Name })
        }
        return [pscustomobject]@{ Content = $PreviousConfig; Removed = @(); Seeded = $false }
    }
}

function Get-CycleStepNameList {
    <#
    .SYNOPSIS
        Derive the cycle's step-name list (dashboard tile labels) plus the
        hasScreenshots / hasExtensions flags from the plan + screenshot schedules.
    .DESCRIPTION
        $hasExtensions is true iff the cycle plan has any workload (non-start)
        sequence for any guest; $hasScreenshots true iff any guest has a screenshot
        schedule. The base step names ("New-YurunaVM"/"Start-YurunaVM"/"Invoke-GuestOSSequence"/
        "New-YurunaVM.Resource") are extended with "Screenshots"/"Invoke-GuestWorkloadSequence"
        only when those phases apply, so the dashboard renders exactly the tiles
        the cycle will run.
    .OUTPUTS
        [hashtable] with StepNames, HasScreenshots, HasExtensions.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [AllowEmptyCollection()]$GuestList,
        [AllowNull()]$CyclePlan,
        [Parameter(Mandatory)][string]$ScreenshotsDir
    )
    # Step names are also the dashboard tile labels; "New-YurunaVM.Resource" is
    # the post-prep verification, kept distinct from the "New-YurunaVM"
    # definition step. The HTML collapses the New-YurunaVM / Start-YurunaVM /
    # New-YurunaVM.Resource triplet into a single tile.
    $BaseSteps = @("New-YurunaVM", "Start-YurunaVM", "Invoke-GuestOSSequence", "New-YurunaVM.Resource")
    $hasExtensions  = $false
    $hasScreenshots = $false
    foreach ($GuestKey in $GuestList) {
        if ($CyclePlan -and $CyclePlan.Count -gt 0) {
            $merged = Get-CyclePlanSequencesForGuest -Plan $CyclePlan -GuestKey $GuestKey
            if ($merged.workloadSequences.Count -gt 0) { $hasExtensions = $true }
        }
        if ((Get-ScreenshotSchedule -GuestKey $GuestKey -ScreenshotsDir $ScreenshotsDir).Count -gt 0) {
            $hasScreenshots = $true
        }
    }
    $StepNames = $BaseSteps
    if ($hasScreenshots) { $StepNames += @("Screenshots") }
    if ($hasExtensions)  { $StepNames += @("Invoke-GuestWorkloadSequence") }
    return @{
        StepNames      = $StepNames
        HasScreenshots = $hasScreenshots
        HasExtensions  = $hasExtensions
    }
}

function New-CycleGitCommitList {
    <#
    .SYNOPSIS
        Build the cycle's gitCommits array: framework first, project second.
    .DESCRIPTION
        The dashboard's logFileUrl helper treats element [0] as the primary log
        key, and the framework SHA is what Start-LogFile used to name the per-cycle
        log file, so the framework entry must lead. A project entry is appended only
        when this cycle produced a clone (both ProjectGitCommit and ProjectUrl set);
        the in-tree fallback path yields a one-element array. With RepoRoot, source
        selections attest full installed revisions while display hashes stay short.
    .OUTPUTS
        [object[]] one or two ordered dicts, framework-first.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Builds an in-memory array and reads Git metadata; changes no system state, so ShouldProcess would not fit.')]
    param(
        # Untyped (not [string]) so a $null sha/url passes through as $null rather
        # than an empty string, matching what the raw config values stored inline.
        [AllowNull()]$GitCommit,
        [AllowNull()]$FrameworkUrl,
        [AllowNull()]$ProjectGitCommit,
        [AllowNull()]$ProjectUrl,
        [System.Collections.IDictionary]$FrameworkSelection,
        [System.Collections.IDictionary]$ProjectSelection,
        [string]$RepoRoot
    )
    $GitCommitsList = @(
        [ordered]@{ sha = $GitCommit; repoUrl = (ConvertTo-GitSourceSafeUrl $FrameworkUrl) }
    )
    if ($ProjectGitCommit -and $ProjectUrl) {
        $GitCommitsList += [ordered]@{ sha = $ProjectGitCommit; repoUrl = (ConvertTo-GitSourceSafeUrl $ProjectUrl) }
    }
    foreach ($pair in @(@{index=0;selection=$FrameworkSelection}, @{index=1;selection=$ProjectSelection})) {
        if (-not $pair.selection -or $pair.index -ge $GitCommitsList.Count) { continue }
        $entry = $GitCommitsList[$pair.index]
        $installedSha = [string]$entry.sha
        if ($RepoRoot) {
            $checkout = if ($pair.index -eq 0) { $RepoRoot } else { Join-Path $RepoRoot 'data/work/project' }
            # Display hashes are abbreviated. Bind attestation to this checkout's
            # full HEAD and refuse Git's upward search when project metadata is absent.
            if (-not (Test-Path -LiteralPath (Join-Path $checkout '.git'))) { throw 'source-provenance-head-mismatch' }
            $installedSha = [string](& git -C $checkout --git-dir=.git rev-parse --verify 'HEAD^{commit}' 2>$null)
            if ($LASTEXITCODE -ne 0) { throw 'source-provenance-head-mismatch' }
            $installedSha = $installedSha.Trim()
        }
        if ($installedSha -cne $pair.selection.selectedSha) { throw 'source-provenance-head-mismatch' }
        foreach ($name in @('source','verification','repository','ref','selectedSha','fetchRef','originCheckedAt','refreshAgeSeconds','mirrorVersion','keyId','fallbackReason','failureClass')) {
            $entry[$name] = if ($name -eq 'repository') { ConvertTo-GitSourceSafeUrl $pair.selection[$name] } else { $pair.selection[$name] }
        }
    }
    # Unary comma keeps a one-element list from unrolling to a bare dict on return,
    # so the caller always receives an array to hand to -GitCommits.
    return ,$GitCommitsList
}

function Write-CycleConfigLog {
    <#
    .SYNOPSIS
        Echo test.config.yml (with secrets redacted) and its mtime to the cycle
        log, followed by the guest set this cycle is actually running.
    .DESCRIPTION
        Parses + re-emits via ConvertFrom-Yaml/Hide-SecretsInConfig/ConvertTo-Yaml
        so vault tokens never land in the transcript; on any parse/redaction error
        it omits the contents and reports only the exception type from the config that
        drove the cycle.

        The echoed document carries a guestSequence key that a cycle reads only
        when no plan resolves from test/test.runner.yml in the project
        repository, so the key can name guests the cycle never touches. The
        guest-set block after the echo states which of the two decided this
        cycle and names what it produced, so a reader with only the transcript
        never has to infer the guest set from a key that was not consulted.
    .PARAMETER ConfigPath
        Path to the test.config.yml echoed into the transcript.
    .PARAMETER GuestList
        Guest keys this cycle runs, after every gate that can empty them.
    .PARAMETER SequenceList
        Top-level sequences with their guest(s), as Get-CyclePlanSequenceList
        produces. Empty when no plan resolved.
    .PARAMETER GuestSetSource
        Which input produced GuestList: 'plan', 'guestSequence' or 'none'. Empty
        (the default) suppresses the guest-set block for a caller that has no
        cycle to describe.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [AllowEmptyCollection()][string[]]$GuestList = @(),
        [AllowEmptyCollection()][object[]]$SequenceList = @(),
        [ValidateSet('', 'plan', 'guestSequence', 'none')][string]$GuestSetSource = ''
    )
    Write-Output ""
    # The 'u' specifier renders "yyyy-MM-dd HH:mm:ssZ" from whatever DateTime it
    # is handed WITHOUT converting it, so a local mtime silently acquires a false
    # Z and every cycle report reads off by the host's UTC offset. Take the UTC
    # property at the source rather than formatting and hoping.
    $testConfigMTime = (Test-Path $ConfigPath) ? (Get-Item $ConfigPath).LastWriteTimeUtc.ToString('u') : 'n/a'
    Write-Output "===== test.config.yml: $testConfigMTime"
    if (Test-Path $ConfigPath) {
        try {
            $redacted = Get-YurunaConfigContent -ID test-config -Path $ConfigPath -ThrowOnError
            Hide-SecretsInConfig $redacted
            $redacted | ConvertTo-Yaml | Write-Output
        } catch {
            # Parser diagnostics can echo the offending line, including its secret.
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_4b2debe21ee8522f' -Arguments @{ value = $_.Exception.GetType().Name })
        }
    }
    if (-not $GuestSetSource) { return }
    $guestNames = if (@($GuestList).Count -gt 0) { @($GuestList) -join ', ' } else { '(none)' }
    Write-Output ""
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_4b74c010961d27f8' -Arguments @{ guestNames = "$guestNames" })
    switch ($GuestSetSource) {
        'plan' {
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_9ab5d23a81ed76a3')
            foreach ($seq in @($SequenceList)) {
                Write-Output "  $($seq.name) -> $(@($seq.guests) -join ', ')"
            }
        }
        'guestSequence' {
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_f9af128b70465a87')
        }
        default {
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_ed0e5befaf4ad9f7')
        }
    }
}

function Assert-RunnerCycleState {
    <#
    .SYNOPSIS
        Fail fast when the $State hashtable the inner cycle threads through is
        missing a required key, naming the missing key(s) at the call boundary.
    .DESCRIPTION
        A module function does not see the entry point's script scope, so every
        input the cycle body reads crosses explicitly through $State. A malformed
        $State (a renamed/dropped key) would otherwise fail deep inside the cycle
        with a null-deref that points nowhere near the real cause -- e.g. a missing
        ShutdownState surfaces only at the loop's ['Requested'] index, a missing
        RunnerCfgState only when a knob is mirrored. Checks presence (ContainsKey,
        not value: a legitimately-null Config/CachingProxyUrl is well-formed) so the
        missing key is named here; the well-formed success path is untouched.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$State)
    $requiredStateKeys = @(
        'RepoRoot', 'TestRoot', 'SequencesDir', 'ScreenshotsDir', 'StatusFile',
        'ConfigPath', 'TemplatePath', 'HostPlatform', 'ModulesDir', 'StartScript',
        'StepHeartbeatFile', 'ShutdownState', 'RunnerCfgState'
    )
    $missingStateKeys = @($requiredStateKeys | Where-Object { -not $State.ContainsKey($_) })
    if ($missingStateKeys.Count -gt 0) {
        throw "Invoke-RunnerInnerCycle: malformed `$State -- missing required key(s): $($missingStateKeys -join ', ')."
    }
}

function Save-CycleHostSample {
    <#
    .SYNOPSIS
        Preserves the host ring before the cycle folder is archived.
    #>
    [CmdletBinding()]
    param()
    try {
        $folder = Get-Variable -Name __YurunaCycleFolder -Scope Global -ValueOnly -ErrorAction SilentlyContinue
        if (-not $folder) { return }
        Import-Module (Join-Path $PSScriptRoot 'Test.HostSampling.psm1') -Global -ErrorAction Stop
        $null = Save-YurunaHostSampleSnapshot -DestinationDirectory $folder -RuntimeDirectory $env:YURUNA_RUNTIME_DIR
    } catch { Write-Verbose "Cycle host sample unavailable: $($_.Exception.Message)" }
}

function Get-InterCycleDelaySeconds {
    <#
    .SYNOPSIS
        How long this cycle waits before it exits: the configured delay, or 0
        when a one-shot run owns the runtime.
    .DESCRIPTION
        The wait paces the resident loop's next cycle. A one-shot entry point
        (Invoke-ProjectCycle) runs a single cycle and holds the runtime's
        one-shot lease while it does, so no cycle follows this one and the
        wait would only delay the run's verdict. The configured value is left
        as the operator set it. A lease whose holder cannot be identified does
        not count: the resident loop keeps its pacing.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'Seconds specifies the unit of one duration.')]
    [CmdletBinding()]
    [OutputType([int])]
    param([int]$CycleDelaySeconds, [string]$RuntimeDir)
    if ($CycleDelaySeconds -le 0) { return $CycleDelaySeconds }
    if ($RuntimeDir -and (Get-Command Get-YurunaOneShotLeaseState -ErrorAction SilentlyContinue)) {
        try {
            $lease = Get-YurunaOneShotLeaseState -RuntimeDir $RuntimeDir
            if ([string]$lease.State -in @('Self', 'Held')) { return 0 }
        } catch { Write-Verbose "One-shot lease unreadable; keeping the inter-cycle delay: $($_.Exception.Message)" }
    }
    return $CycleDelaySeconds
}

function Get-RunnerHistoryLimit {
    [CmdletBinding()]
    [OutputType([int])]
    param($Config)
    $count = 0
    if ($Config -is [System.Collections.IDictionary] -and $Config.cycle -is [System.Collections.IDictionary]) {
        $null = [int]::TryParse([string]$Config.cycle.recentDisplayCount, [ref]$count)
    }
    if ($count -gt 0) { return $count }
    return 30
}

function Complete-CycleRun {
    <#
    .SYNOPSIS
        Finalize the cycle: publish the overall pass/fail to status.json (Complete-Run)
        and close the per-cycle transcript (Stop-LogFile), returning the resolved
        final-status string.
    .DESCRIPTION
        The reason line names the failing guest/step on a failure that pinned one,
        and is blank on a pass or a failure with no attributed guest/step. The caller
        sets $script:CycleFinalized and prints the completion banner after this
        returns, so the crash-path finalizer knows the normal finalize already ran.
    .OUTPUTS
        [string] "pass" or "fail".
    #>
    [CmdletBinding()]
    [OutputType([string])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Delegates to Complete-Run / Stop-LogFile -- the same status-doc + transcript finalization the cycle body already performed; those callees own their own confirmation surface.')]
    param(
        [Parameter(Mandatory)][bool]$OverallPassed,
        [AllowNull()]$Config,
        [AllowNull()][string]$FailedGuest,
        [AllowNull()][string]$FailedStep,
        [string]$HostPlatform = '',
        [ValidateRange(0, [int]::MaxValue)][int]$QuarantinedGuestCount = 0
    )
    # --- REGION: https://yuruna.link/4220a755-000b
    # See https://yuruna.link/4213a0b3-00eb
    if ($OverallPassed -and (Get-Command Get-GuestAddressFootprintTally -ErrorAction SilentlyContinue)) {
        $footprint = Get-GuestAddressFootprintTally
        if ($footprint.unbounded -gt 0) {
            $first = @($footprint.moves)[0]
            $detail = "$($footprint.unbounded) of $($footprint.checked) checked guest(s) were rebuilt under their own identity and were handed a different address"
            if ($first) { $detail += " (e.g. '$($first.identity)': $($first.previous) -> $($first.current))" }
            $detail += '. Each address they left behind stays allocated for the whole lease, so the pool drains at a rate the lease time sets rather than the machine count.'
            Write-Warning $detail
            $OverallPassed = $false
            if (-not $FailedGuest) {
                $FailedGuest = if ($first) { [string]$first.identity } else { '(guest addressing)' }
                $FailedStep  = 'guest-address-bound'
            }
            if ($HostPlatform -and (Get-Command Write-CycleInfraFailure -ErrorAction SilentlyContinue)) {
                Write-CycleInfraFailure -Stage 'GuestAddressBound' -HostPlatform $HostPlatform -FailureClass 'dhcp_identity_unbounded' `
                    -Severity 'hard' -GuestKey '(guest addressing)' `
                    -VMName ($first ? [string]$first.vmName : '') -ErrorMessage $detail `
                    -ClassDetail ($first ? @{ previousAddress = [string]$first.previous; currentAddress = [string]$first.current } : $null)
            }
        }
    }
    $FinalStatus = $OverallPassed ? "pass" : "fail"

    # Vault is persisted across cycles to simulate an external auth
    # provider -- no cycle-end wipe. Get-Password's lazy-create branch
    # populates a user on first reference and every later call (this
    # cycle or any future cycle) returns the same stored value.

    Complete-Run -OverallStatus $FinalStatus -MaxHistoryRuns (Get-RunnerHistoryLimit -Config $Config)
    $cycleEndReason = if ($OverallPassed) { '' } elseif ($FailedGuest -and $FailedStep) { "$FailedGuest / $FailedStep" } else { '' }
    Save-CycleHostSample
    Stop-LogFile -Outcome $FinalStatus -Reason $cycleEndReason -QuarantinedGuestCount $QuarantinedGuestCount
    return $FinalStatus
}

function Invoke-CycleProjectRefresh {
    <#
    .SYNOPSIS
        Replace <RepoRoot>/project with a fresh clone of the cycle's project pin
        and record where the clone came from.
    .DESCRIPTION
        The pin is the selection the cycle's source handoff carries: the
        configuration gate chose it for this cycle's generation, so a project tip
        that moves after the gate does not change what the cycle tests. The
        installed provenance is written only after a refresh that succeeded, so a
        failed clone never claims the checkout it left in place.
    .OUTPUTS
        The checkout step result from Invoke-CycleCheckoutStep.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [AllowNull()][AllowEmptyString()][string]$ProjectUrl = '',
        [AllowNull()][System.Collections.IDictionary]$SourceSelection,
        [AllowNull()]$SelectionAcceptedAt,
        [AllowNull()][System.Collections.IDictionary]$SourceContext,
        [AllowNull()][System.Collections.IDictionary]$InstalledProvenance
    )
    $sourceArguments = @{}
    if ($SourceContext) { $sourceArguments.SourceContext = $SourceContext }
    if ($InstalledProvenance) { $sourceArguments.InstalledProvenance = $InstalledProvenance }
    if ($SourceSelection) {
        $sourceArguments.SourceSelection = $SourceSelection
        if ($SelectionAcceptedAt) { $sourceArguments.SelectionAcceptedAt = [DateTimeOffset]$SelectionAcceptedAt }
    }
    $step = Invoke-CycleCheckoutStep -RepoRoot $RepoRoot -ProjectUrl $ProjectUrl @sourceArguments
    if ($step.Ok -and $step.SourceSelection -and
        -not (Write-InstalledGitSource -RepoRoot $RepoRoot -Kind project -Selection $step.SourceSelection -Confirm:$false)) {
        throw 'source-provenance-write-failed'
    }
    return $step
}

function Resolve-CycleVerdict {
    <#
    .SYNOPSIS
        How a finalized cycle counts -- passed, degraded or failed -- and the
        alert-gating counters a pass or a degraded cycle leaves.
    .DESCRIPTION
        The verdict comes from the status the cycle was finalized with, because
        Complete-CycleRun can turn a pass into a failure (an unbounded guest
        address footprint) after the caller decided it had passed.

        A pass that skipped a planned guest (a quarantined one) is degraded:
        nothing failed, but the cycle proved nothing about that guest, so it ends
        no failure streak and counts toward no alert re-arm. It still ends a
        crash streak, because the engine ran the cycle to its end.

        A failure leaves the counters to the caller's failure branch, which owns
        the failure streak and the alert.
    .OUTPUTS
        [pscustomobject] Verdict ('passed', 'degraded' or 'failed'), the four
        counters, and Rearmed when this pass re-armed the alert.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$FinalStatus,
        [ValidateRange(0, [int]::MaxValue)][int]$SkippedGuestCount = 0,
        [int]$ConsecutiveCrashes = 0,
        [int]$ConsecutiveFailures = 0,
        [int]$ConsecutiveSuccesses = 0,
        [bool]$AlertArmed = $true,
        [int]$SuccessesBeforeRearm = 1
    )
    $result = [pscustomobject]@{
        Verdict              = 'failed'
        ConsecutiveCrashes   = $ConsecutiveCrashes
        ConsecutiveFailures  = $ConsecutiveFailures
        ConsecutiveSuccesses = $ConsecutiveSuccesses
        AlertArmed           = $AlertArmed
        Rearmed              = $false
    }
    if ($FinalStatus -cne 'pass') { return $result }
    $result.ConsecutiveCrashes = 0
    if ($SkippedGuestCount -gt 0) {
        $result.Verdict = 'degraded'
        return $result
    }
    $result.Verdict = 'passed'
    $result.ConsecutiveFailures = 0
    $result.ConsecutiveSuccesses = $ConsecutiveSuccesses + 1
    if (-not $AlertArmed -and $result.ConsecutiveSuccesses -ge $SuccessesBeforeRearm) {
        $result.AlertArmed = $true
        $result.Rearmed = $true
    }
    return $result
}

function Resolve-CycleVMNamingStrategy {
    <#
    .SYNOPSIS
        Resolve the cycle's VM-name prefix, the disposable-VM sweep prefixes, and the
        pool host-id scoping suffix used to name this cycle's guests.
    .DESCRIPTION
        Naming and sweeping are deliberately separate values. Composing a VM name
        takes exactly ONE prefix (vmStart.testVMNamePrefix, the same source
        Debug-TestSequence and the orchestrator compose from, so all three agree on
        the name); the sweep matches MANY, because a project VM promoted out of the
        test namespace (its name becomes a snapshot id) still has to be removed or it
        survives teardown and blocks the next cycle's start. Feeding the multi-entry
        sweep list into the name composer binds a [string[]] to a [string] parameter,
        which an advanced function refuses outright ("Cannot process argument
        transformation on parameter 'Prefix'") -- and would silently mis-name every
        guest if it did not.

        On a POOL cycle the VM names are scoped by this host's id so pool members
        sharing a store never collide; the single-host path uses '' for a
        byte-identical name. Prefix falls back to "test-" when unavailable.
    .OUTPUTS
        [hashtable] with Prefix, SweepPrefixes, PoolHostId.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [AllowNull()]$Config,
        [Parameter(Mandatory)][bool]$PoolCycle,
        [AllowNull()][string]$HostID
    )
    return @{
        Prefix        = if ($Config.vmStart.testVMNamePrefix) { [string]$Config.vmStart.testVMNamePrefix } else { "test-" }
        SweepPrefixes = Resolve-CleanupVMNamePrefix -VmStart $Config.vmStart
        PoolHostId    = if ($PoolCycle) { [string]$HostID } else { '' }
    }
}

function Invoke-CycleHostNetworkGate {
    <#
    .SYNOPSIS
        The cycle-start host guest-network gate: the total-loss streak, the
        degraded-host banner and record, and the refusal with its once-per-loss
        sweep of stranded VMs.
    .DESCRIPTION
        A function rather than inline preamble code so its state transitions
        (streak file, banner/record pair, sweep marker) can be exercised
        without a host. The behavior is the preamble's: see the comments on
        each part.
    .PARAMETER TotalLossCycles
        Consecutive total-loss observations required before refusing.
    .OUTPUTS
        [pscustomobject] Ok ($false: refuse this cycle), Streak, StateFile,
        BannerFile, RecordFile (the vSwitch repair after the gate clears them)
        and SweepOutput (the sweep's output lines, for the caller to print).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$HostPlatform,
        [Parameter(Mandatory)][string]$RuntimeDir,
        [Parameter(Mandatory)][string]$TestRoot,
        [Parameter(Mandatory)][string]$RepoRoot,
        [ValidateRange(1, 100)][int]$TotalLossCycles = 3
    )
    $sweepOutput = [System.Collections.Generic.List[string]]::new()
    $result = [pscustomobject]@{
        Ok = $true; Streak = 0; StateFile = ''; BannerFile = ''; RecordFile = ''; SweepOutput = $sweepOutput
    }
    # Persist total loss across cycle processes to tolerate link negotiation
    # after reboot. A degraded host with a usable path must reset this streak.
    # See https://yuruna.link/4213a0b3-001c
    $HostNetworkStateFile       = Join-Path $RuntimeDir "runner.hostNetwork.json"
    $hostNetwork                = Get-HostGuestNetworkHealth -HostPlatform $HostPlatform
    $hostNetworkStreak          = 0
    $hostNetworkSweptUtc        = ''
    if ($hostNetwork.Healthy) {
        Write-Verbose "Host guest-network: path '$($hostNetwork.Path)'. $($hostNetwork.Reason)"
        Remove-Item -LiteralPath $HostNetworkStateFile -Force -ErrorAction SilentlyContinue
    } else {
        if (Test-Path $HostNetworkStateFile) {
            try {
                $priorHostNetwork  = Get-Content -Raw -LiteralPath $HostNetworkStateFile | ConvertFrom-Json
                $hostNetworkStreak = [int]$priorHostNetwork.consecutiveTotalLoss
                if ($priorHostNetwork.PSObject.Properties['sweptUtc']) { $hostNetworkSweptUtc = [string]$priorHostNetwork.sweptUtc }
            } catch {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_a45d371d59f46ba6' -Arguments @{ hostNetworkStateFile = "$HostNetworkStateFile"; message = "$($_.Exception.Message)" })
            }
        }
        $hostNetworkStreak++
        [void](Write-YurunaStateFileJson -Path $HostNetworkStateFile -InputObject @{
            consecutiveTotalLoss = $hostNetworkStreak
            path                 = [string]$hostNetwork.Path
            reason               = [string]$hostNetwork.Reason
            observedUtc          = [DateTime]::UtcNow.ToString('o')
            sweptUtc             = $hostNetworkSweptUtc
        } -Confirm:$false)
    }
    if ($hostNetwork.Degraded -and $hostNetwork.Healthy) {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_cdaca8b5f8db383b' -Arguments @{ path = "$($hostNetwork.Path)"; reason = "$($hostNetwork.Reason)" })
    }

    # --- REGION: Degraded-host pair -> runtime/host-network.txt + host-network.json
    # See https://yuruna.link/4213a0b3-001d
    $HostNetworkBannerFile = Join-Path $RuntimeDir "host-network.txt"
    $HostNetworkRecordFile = Join-Path $RuntimeDir "host-network.json"
    $hostNetworkDegradedSwitch  = $null
    $hostNetworkDegradedVerdict = $null
    # Name order so a multi-switch host names the same switch every cycle instead
    # of whichever one enumeration happened to yield first -- a banner that
    # alternates between two broken switches reads as two separate faults.
    foreach ($verdictRecord in @($hostNetwork.Verdicts | Sort-Object -Property { "$($_.Switch)" })) {
        $switchVerdict = "$($verdictRecord.Verdict)"
        if ($switchVerdict -in @('healthy', 'unknown')) { continue }
        $hostNetworkDegradedSwitch  = "$($verdictRecord.Switch)"
        $hostNetworkDegradedVerdict = $switchVerdict
        break
    }
    # A transition (appeared, changed switch/verdict, or cleared) is the only case
    # worth re-advertising: the registration record was written before this gate
    # ran, so without this a repaired host keeps publishing the fault it no longer
    # has until the next cycle -- a quarter of an hour of wrong.
    $hostNetworkTransition = $false
    # A host with NO usable guest path at all reaches here with an empty verdict
    # list -- the External block is skipped entirely on an uplink Hyper-V will not
    # bridge, so there is no switch to name. That is the worst state this gate can
    # observe, and keying the banner solely on a named switch would clear it in the
    # same pass that arms the refusal streak, leaving the dashboard blank exactly
    # when it has the most to say.
    $hostNetworkNoPath = ("$($hostNetwork.Path)" -eq 'none')
    if ($hostNetworkDegradedSwitch -or $hostNetworkNoPath) {
        # Normalized to strings before any identity test: a no-switch observation
        # carries $null here, and `'' -eq $null` is false in PowerShell, so an
        # un-normalized compare would read every cycle as a fresh transition and
        # the count could never advance past one.
        $hostNetworkDegradedSwitch  = "$hostNetworkDegradedSwitch"
        $hostNetworkDegradedVerdict = "$hostNetworkDegradedVerdict"
        $hostNetworkSinceUtc = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
        $hostNetworkCycles   = 1
        if (Test-Path -LiteralPath $HostNetworkRecordFile) {
            try {
                $priorDegraded = Get-Content -Raw -LiteralPath $HostNetworkRecordFile | ConvertFrom-Json -ErrorAction Stop
                if ($priorDegraded.degraded -and
                    "$($priorDegraded.externalSwitch)" -eq $hostNetworkDegradedSwitch -and
                    "$($priorDegraded.verdict)"        -eq $hostNetworkDegradedVerdict) {
                    # Same switch, same verdict: one continuing condition, so the
                    # count advances and the first observation time is preserved.
                    # ConvertFrom-Json turns an ISO-8601 timestamp into a [datetime]
                    # in LOCAL time, so echoing it back with a plain string cast
                    # would rewrite the record with a locale-formatted, zone-less
                    # value that drifts one conversion further every cycle.
                    if ($priorDegraded.sinceUtc -is [DateTime]) {
                        $hostNetworkSinceUtc = ([DateTime]$priorDegraded.sinceUtc).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                    } elseif ($priorDegraded.sinceUtc) {
                        $hostNetworkSinceUtc = [string]$priorDegraded.sinceUtc
                    }
                    $hostNetworkCycles = [Math]::Max(1, [int]$priorDegraded.consecutiveCycles + 1)
                } else {
                    $hostNetworkTransition = $true
                }
            } catch {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_cc161913a057897a' -Arguments @{ hostNetworkRecordFile = "$HostNetworkRecordFile"; message = "$($_.Exception.Message)" })
                $hostNetworkTransition = $true
            }
        } else {
            $hostNetworkTransition = $true
        }
        # Which topology the guests actually get this cycle, taken from the same
        # record the verdict came from rather than assumed -- another External
        # switch, the Default Switch, or nothing at all are three different
        # instructions to whoever reads the banner.
        $hostNetworkFallbackText = switch ("$($hostNetwork.Path)") {
            'external'       { 'guests take another External switch this cycle.' }
            'default-switch' { 'guests run on the Default Switch (NAT + DHCP) and reach the LAN through host port-forwarders.' }
            default          { 'no usable guest-network path remains.' }
        }
        # The switch name is operator-chosen free text and the status page injects
        # this string with .innerHTML, so it is escaped at the writer.
        $switchHtml  = $hostNetworkDegradedSwitch  -replace '&', '&amp;' -replace '<', '&lt;' -replace '>', '&gt;'
        $verdictHtml = $hostNetworkDegradedVerdict -replace '&', '&amp;' -replace '<', '&lt;' -replace '>', '&gt;'
        $streakText  = if ($hostNetworkCycles -eq 1) { '1 cycle' } else { "$hostNetworkCycles cycles" }
        # No switch to name means the External block never ran, so the banner says
        # what was observed rather than quoting an empty switch name at the reader.
        $bannerHtml  = if ($hostNetworkDegradedSwitch) {
            'Host network: <strong>degraded</strong> -- External switch "' + $switchHtml +
            '" reports ' + $verdictHtml + ' (' + $streakText + '); ' + $hostNetworkFallbackText
        } else {
            'Host network: <strong>degraded</strong> -- no usable Hyper-V external switch (' +
            $streakText + '); ' + $hostNetworkFallbackText
        }
        [void](Write-YurunaStateFile -Path $HostNetworkBannerFile -Content $bannerHtml -Confirm:$false)
        [void](Write-YurunaStateFileJson -Path $HostNetworkRecordFile -InputObject ([ordered]@{
            externalSwitch    = $hostNetworkDegradedSwitch
            verdict           = $hostNetworkDegradedVerdict
            degraded          = $true
            sinceUtc          = $hostNetworkSinceUtc
            consecutiveCycles = $hostNetworkCycles
        }) -Confirm:$false)
        if ($hostNetworkDegradedSwitch) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_612dcd1868df2ca1' -Arguments @{ hostNetworkDegradedSwitch = "$hostNetworkDegradedSwitch"; hostNetworkDegradedVerdict = "$hostNetworkDegradedVerdict"; streakText = "$streakText"; hostNetworkFallbackText = "$hostNetworkFallbackText"; hostNetworkBannerFile = "$HostNetworkBannerFile" })
        } else {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_acea7366671e16ac' -Arguments @{ streakText = "$streakText"; hostNetworkFallbackText = "$hostNetworkFallbackText"; hostNetworkBannerFile = "$HostNetworkBannerFile" })
        }
    } elseif ("$($hostNetwork.Path)" -ne 'unknown') {
        # Only a host whose probe actually ran may clear the pair. 'unknown' is "no
        # opinion" -- not Windows, no Hyper-V cmdlets, no classifier loaded, a probe
        # that threw -- and clearing on no opinion silently retracts a real finding.
        if (Test-Path -LiteralPath $HostNetworkRecordFile) { $hostNetworkTransition = $true }
        Remove-Item -LiteralPath $HostNetworkBannerFile -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $HostNetworkRecordFile -Force -ErrorAction SilentlyContinue
    }
    if ($hostNetworkTransition -and (Get-Command Write-HostRegistrationRecord -ErrorAction SilentlyContinue)) {
        try {
            $null = Write-HostRegistrationRecord -HostPlatform $HostPlatform -RepoRoot $RepoRoot
        } catch {
            Write-Verbose "Registration refresh after a host-network transition: $($_.Exception.Message)"
        }
    }
    if (-not $hostNetwork.Healthy) {
        if ($hostNetworkStreak -lt $TotalLossCycles) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_8f0a9afe5b056fbf' -Arguments @{ reason = "$($hostNetwork.Reason)"; hostNetworkStreak = "$hostNetworkStreak"; hostNetworkTotalLossCycles = "$TotalLossCycles" })
        } else {
            Write-Warning "========"
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_ee4abed5e7b99f8a')
            Write-Warning " $($hostNetwork.Reason)"
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_cff5fb33306a5066' -Arguments @{ hostNetworkStreak = "$hostNetworkStreak" })
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_77a92c1797d58532')
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_7cca750082a38685')
            Write-Warning ""
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_c3f47c04f41d8b32')
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_937f393383f53958' -Arguments @{ hostNetworkStateFile = "$HostNetworkStateFile" })
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_371e8101f5a8b5d7')
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_622d686388181455')
            Write-Warning "========"
            # Refusal skips normal cleanup. Sweep once per loss, and only when
            # the host operation permits VM changes.
            # See https://yuruna.link/4213a0b3-001c
            if ($hostNetworkSweptUtc) {
                Write-Verbose "The stranded-VM sweep already ran during this loss of the guest network ($hostNetworkSweptUtc)."
            } elseif (Test-YurunaRunnerSpawnAllowed -RuntimeDir $RuntimeDir) {
                try {
                    $sweep = Invoke-BoundedNativeCommand -FilePath (Get-PwshApplicationPath) -TimeoutSeconds 300 `
                        -ArgumentList @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', (Join-Path (Split-Path -Parent (Split-Path -Parent $TestRoot)) 'operate/Remove-TestVM.ps1'), '-Quiet')
                    foreach ($line in @(Get-BoundedNativeOutputLine -Result $sweep -IncludeError)) { $sweepOutput.Add([string]$line) }
                    if ($sweep.TimedOut) {
                        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.host_network_sweep_timed_out' -Arguments @{ seconds = '300' })
                    } elseif ([int]$sweep.ExitCode -ne 0) {
                        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_80e0664397f67e27' -Arguments @{ value = "exit $($sweep.ExitCode)" })
                    }
                } catch {
                    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_80e0664397f67e27' -Arguments @{ value = "$_" })
                }
                [void](Write-YurunaStateFileJson -Path $HostNetworkStateFile -InputObject @{
                    consecutiveTotalLoss = $hostNetworkStreak
                    path                 = [string]$hostNetwork.Path
                    reason               = [string]$hostNetwork.Reason
                    observedUtc          = [DateTime]::UtcNow.ToString('o')
                    sweptUtc             = [DateTime]::UtcNow.ToString('o')
                } -Confirm:$false)
            }
            $result.Ok = $false
        }
    }
    $result.Streak = $hostNetworkStreak
    $result.StateFile = $HostNetworkStateFile
    $result.BannerFile = $HostNetworkBannerFile
    $result.RecordFile = $HostNetworkRecordFile
    return $result
}

function Invoke-CycleServiceVMRestore {
    <#
    .SYNOPSIS
        The cycle-start service-VM restore: start the service VMs a reboot left
        off, report what it found, and leave the host-repair evidence the outer
        loop reads.
    .DESCRIPTION
        A function rather than inline preamble code so its never-fatal contract
        and the evidence write can be exercised without a host. Nothing here
        stops the cycle: a host that cannot check its service VMs still runs it,
        and the gates after this report what is actually reachable.
    .OUTPUTS
        [pscustomobject] Attempted (the restore command exists), Results (what it
        returned; empty when it threw) and EvidenceWritten.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
        Justification = 'Reads the $global:__YurunaHostID identity channel the entry point sets.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$HostPlatform,
        [Parameter(Mandatory)][string]$RuntimeDir
    )
    $result = [pscustomobject]@{ Attempted = $false; Results = @(); EvidenceWritten = $false }
    if (-not (Get-Command Restore-YurunaServiceVM -ErrorAction SilentlyContinue)) { return $result }
    $result.Attempted = $true
    $serviceRestore = @()
    try {
        $serviceRestore = @(Restore-YurunaServiceVM -Confirm:$false)
        Write-YurunaServiceVMRestoreReport -Result $serviceRestore
    } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_96a9c1c4155d58e1' -Arguments @{ message = "$($_.Exception.Message)" })
    }
    $result.Results = $serviceRestore
    # Automatic host-repair evidence for the outer: the per-service probe
    # reasons of this restore, tagged with the generation the outer issued for
    # this cycle so the loop never counts a sidecar from another cycle. Written
    # even when the cycle later passes, and never allowed to change the cycle.
    if ($env:YURUNA_CYCLE_GENERATION) {
        try {
            if (-not (Get-Command Write-HostRepairAutoEvidence -ErrorAction SilentlyContinue)) {
                $triggerModule = Join-Path $PSScriptRoot 'Test.HostRepairTrigger.psm1'
                if (Test-Path -LiteralPath $triggerModule) { Import-Module $triggerModule -Global -ErrorAction SilentlyContinue }
            }
            if (Get-Command Write-HostRepairAutoEvidence -ErrorAction SilentlyContinue) {
                $null = Write-HostRepairAutoEvidence -RuntimeDir $RuntimeDir -Generation $env:YURUNA_CYCLE_GENERATION `
                    -Phase 'service-vm-restore' -ServiceRestoreResult $serviceRestore -HostPlatform $HostPlatform `
                    -HostID ([string]$global:__YurunaHostID) -Confirm:$false
                $result.EvidenceWritten = $true
            }
        } catch {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.host_repair_trigger_call_failed' -Arguments @{ site = 'service-vm-restore'; message = "$($_.Exception.Message)" })
        }
    }
    return $result
}

function Invoke-CycleExternalSwitchRepair {
    <#
    .SYNOPSIS
        The cycle-start Hyper-V external switch repair (Hyper-V only), and the clearing
        of a degraded-host record the repair made stale.
    .DESCRIPTION
        A function rather than inline preamble code so the clear-only contract can
        be exercised without Hyper-V. The repair exists only where the Hyper-V
        driver defines Repair-YurunaExternalSwitch.
    .PARAMETER StateFile
        The host guest-network gate's total-loss streak file.
    .PARAMETER BannerFile
        The gate's degraded-host banner.
    .PARAMETER RecordFile
        The gate's degraded-host record.
    .OUTPUTS
        [pscustomobject] Attempted, Repaired and Cleared.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$HostPlatform,
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$StateFile,
        [Parameter(Mandatory)][string]$BannerFile,
        [Parameter(Mandatory)][string]$RecordFile
    )
    $result = [pscustomobject]@{ Attempted = $false; Repaired = $false; Cleared = $false }
    if (-not (Get-Command Repair-YurunaExternalSwitch -ErrorAction SilentlyContinue)) { return $result }
    $result.Attempted = $true
    try { $result.Repaired = [bool](Repair-YurunaExternalSwitch -Confirm:$false) } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_c3f68b5f80163e1f' -Arguments @{ message = "$($_.Exception.Message)" })
    }
    # See https://yuruna.link/4213a0b3-0022
    if ($result.Repaired -and (Test-Path -LiteralPath $RecordFile)) {
        $afterRepair = Get-HostGuestNetworkHealth -HostPlatform $HostPlatform
        if ($afterRepair.Healthy -and -not $afterRepair.Degraded) {
            Remove-Item -LiteralPath $BannerFile -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $RecordFile -Force -ErrorAction SilentlyContinue
            # The total-loss streak was armed by the same stale observation.
            Remove-Item -LiteralPath $StateFile  -Force -ErrorAction SilentlyContinue
            $result.Cleared = $true
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_ebd1a9555df545ac' -Arguments @{ path = "$($afterRepair.Path)" }) -InformationAction Continue
            if (Get-Command Write-HostRegistrationRecord -ErrorAction SilentlyContinue) {
                try {
                    $null = Write-HostRegistrationRecord -HostPlatform $HostPlatform -RepoRoot $RepoRoot
                } catch {
                    Write-Verbose "Registration refresh after the vSwitch repair: $($_.Exception.Message)"
                }
            }
        }
    }
    return $result
}

function Invoke-CycleCachingProxyGate {
    <#
    .SYNOPSIS
        The cycle-start caching-proxy-service gate: resolve and publish the
        effective proxy endpoint, detect the proxy, and refresh this host's
        port maps toward it.
    .DESCRIPTION
        A function rather than inline preamble code so each port-map decision
        (external endpoint, bridged cache, a target that resolves to this host,
        forwarders, a missed probe) can be exercised without a hypervisor. Port
        maps go through the driver's Add-PortForwarding / Remove-PortForwarding under the
        'caching-proxy-service' owner; the console lines are returned in order
        for the caller to print.
    .PARAMETER Config
        The cycle's test.config.yml document (vmStart.cachingProxyIPAddress).
    .OUTPUTS
        [pscustomobject] CachingProxyUrl (the detected proxy URL, or empty) and
        Output (the console lines).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()]$Config,
        [Parameter(Mandatory)][string]$RuntimeDir
    )
    $output = [System.Collections.Generic.List[string]]::new()
    $envCacheIP    = if ($env:YURUNA_CACHING_PROXY_SERVICE_IP) { $env:YURUNA_CACHING_PROXY_SERVICE_IP.Trim() } else { '' }
    $configCacheIP = ''
    if ($Config -is [System.Collections.IDictionary] -and $Config.Contains('vmStart') -and
        $Config.vmStart -is [System.Collections.IDictionary] -and $Config.vmStart.Contains('cachingProxyIPAddress')) {
        $configCacheIP = "$($Config.vmStart.cachingProxyIPAddress)".Trim()
    }
    if ($envCacheIP -or $configCacheIP) {
        # Shared probe-and-clear (Test.CachingProxy) so Debug-TestSequence applies
        # the identical acceptance policy, not a weaker Test-IpAddress-only
        # promotion. The resolver returns its console lines so it stays
        # side-effect-free apart from the env write below.
        $endpoint = Resolve-CachingProxyEndpoint -EnvIP $envCacheIP -ConfigIP $configCacheIP
        foreach ($line in $endpoint.Lines) { $output.Add([string]$line) }
        # Publish the effective IP (or clear if no candidate had a reachable
        # :3128) so the rest of the cycle sees a coherent view via
        # $env:YURUNA_CACHING_PROXY_SERVICE_IP. A reachable config IP therefore
        # overwrites an operator-exported env IP for the rest of THIS cycle;
        # the outer runner re-asserts the launch-shell value before the next
        # cycle, so the env candidate is re-offered as fallback every cycle.
        $env:YURUNA_CACHING_PROXY_SERVICE_IP = $endpoint.EffectiveIP
    }

    # Proxy-cache detection lives in Test.CachingProxy.psm1 so Start-HostService
    # shares the same probe -- console banner here and the status-page banner
    # (via $env:YURUNA_RUNTIME_DIR/caching-proxy-service.txt) stay in lockstep with the
    # URL injected into autoinstall user-data by guest.ubuntu.server.24/New-GuestVM.ps1.
    $cachingProxyUrl = Resolve-CachingProxyUrl

    # See https://yuruna.link/4213a0b3-0024
    $cpPortLock = if (Get-Command Enter-CachingProxyLock -ErrorAction SilentlyContinue) {
        Enter-CachingProxyLock -RuntimeDir $RuntimeDir -Role 'portmap' -TimeoutSeconds 0
    } else { @{ Acquired = $true; PidPath = $null } }
    if (-not $cpPortLock.Acquired) {
        $output.Add((Format-YurunaOperatorMessage -Key 'runner.operator_f5d13a74fd026605'))
        return [pscustomobject]@{ CachingProxyUrl = $cachingProxyUrl; Output = $output }
    }
    try {
        # See https://yuruna.link/4213a0b3-0025
        if ($cachingProxyUrl) {
            $vmIP = if ($cachingProxyUrl -match '^http://([0-9.]+):') { $matches[1] } else { $null }
            $isExternal = [bool]$Env:YURUNA_CACHING_PROXY_SERVICE_IP
            if ($isExternal -and $vmIP) {
                # See https://yuruna.link/4213a0b3-0026
                $ownVerdict = Get-HostOwnIPVerdict -IPAddress $vmIP
                if ($ownVerdict -ne 'nonlocal') {
                    $output.Add((Format-YurunaOperatorMessage -Key 'runner.operator_76d8c741d7d223ad' -Arguments @{ vmIP = "$vmIP"; ownVerdict = "$ownVerdict" }))
                    $isExternal = $false
                }
            }
            $mapOk  = $false
            $bestIP = $null
            if ($isExternal) {
                [void](Remove-PortForwarding -Owner 'caching-proxy-service' -Confirm:$false)
                $mapOk  = $true
                $bestIP = $vmIP
            } elseif ($vmIP) {
                # On macOS the detection URL is the VZ gateway (192.168.64.1),
                # not the cache VM's real IP. Get-CacheVMIP reads the
                # yuruna-caching-proxy-service state file for the real IP so forwarders
                # tunnel to squid rather than looping back. On Windows the URL
                # already carries the cache VM IP.
                $portMapIP = Get-CacheVMIP
                if (-not $portMapIP) { $portMapIP = $vmIP }

                $cacheOnExternalSwitch = [bool](Test-CacheVMOnExternalNetwork -VMName (Get-CacheVMName))
                if ($cacheOnExternalSwitch) {
                    [void](Remove-PortForwarding -Owner 'caching-proxy-service' -Confirm:$false)
                    $mapOk  = $true
                    $bestIP = $vmIP
                } elseif (Test-HostOwnIPAddress -IPAddress $portMapIP) {
                    # The target resolved no further than one of this host's own
                    # addresses (no recorded cache-VM IP to tunnel to): a forwarder
                    # aimed there would loop each port back onto its own listener.
                    # Keep the port map that is currently serving traffic instead
                    # of replacing it with a loop.
                    $mapOk  = $true
                    $bestIP = Get-BestHostIP
                    if (-not $bestIP) { $bestIP = $vmIP }
                } else {
                    $cacheHttpPort  = Get-CachingProxyServicePort -Scheme http
                    $cacheHttpsPort = Get-CachingProxyServicePort -Scheme https
                    # See https://yuruna.link/4213a0b3-0027
                    $exposedPorts = if ($IsMacOS) { @(80, 3000) } else { Get-CachingProxyServiceExposedPort -HttpPort $cacheHttpPort -HttpsPort $cacheHttpsPort }
                    $portMapArgs = @{
                        VMIP      = $portMapIP
                        Port      = $exposedPorts
                        PortRemap = @{ 8022 = 22 }
                    }
                    if ($IsMacOS) {
                        $portMapArgs.PortRemap[$cacheHttpPort]  = 3138
                        $portMapArgs.PortRemap[$cacheHttpsPort] = 3139
                        $portMapArgs.ProxyProtocolPort          = @($cacheHttpPort, $cacheHttpsPort)
                    }
                    $mapResult = Add-PortForwarding -Owner 'caching-proxy-service' @portMapArgs -Confirm:$false
                    $mapOk     = [bool]$mapResult
                    $bestIP    = Get-BestHostIP
                    if (-not $bestIP) { $bestIP = $vmIP }  # no routable iface -- fall back
                }
            }
            if ($mapOk) {
                $dashboardUrl   = "http://${bestIP}:3000/d/yuruna-squid/caching-proxy-service-yuruna?orgId=1&from=now-2h&to=now&timezone=browser&refresh=1m"
                $esc            = [char]27
                $label          = if ($isExternal) { "detected (external: $vmIP)" } else { "detected" }
                $linkedDetected = "${esc}]8;;${dashboardUrl}${esc}\${label}${esc}]8;;${esc}\"
                $output.Add((Format-YurunaOperatorMessage -Key 'runner.operator_39426f6aa7b04537' -Arguments @{ linkedDetected = "$linkedDetected" }))
            } else {
                $output.Add((Format-YurunaOperatorMessage -Key 'runner.operator_1d66dd0d87cb6777'))
            }
        } else {
            $output.Add((Format-YurunaOperatorMessage -Key 'runner.operator_fe40f9dec8593d1a'))
            # A probe can miss for one cycle (cold socket-activated forwarder,
            # momentary host contention) while the cache behind this host's own
            # forwarders is perfectly healthy. When the operator's env still
            # names this host (or the ownership can't be positively ruled out),
            # removing the port map here strands guests on refused proxy ports
            # until a later cycle rebuilds it -- keep the forwarders instead.
            $envProxyIP = [string]$Env:YURUNA_CACHING_PROXY_SERVICE_IP
            if ($envProxyIP -and ((Get-HostOwnIPVerdict -IPAddress $envProxyIP) -ne 'nonlocal')) {
                $output.Add((Format-YurunaOperatorMessage -Key 'runner.operator_32de3de6b68e1ac1' -Arguments @{ envCacheIp = "$envProxyIP" }))
            } else {
                [void](Remove-PortForwarding -Owner 'caching-proxy-service' -Confirm:$false)
            }
        }
    } finally {
        if (Get-Command Exit-CachingProxyLock -ErrorAction SilentlyContinue) { [void](Exit-CachingProxyLock -Handle $cpPortLock) }
    }
    return [pscustomobject]@{ CachingProxyUrl = $cachingProxyUrl; Output = $output }
}

function Initialize-CycleGatingState {
    <#
    .SYNOPSIS
        Load the cycle counter (status.json and its sidecar) and the notification-gating
        counters (from runner.gating.json, with a parse fallback) that must survive
        the single-cycle inner respawn.
    .DESCRIPTION
        The crash counter drives the escalating auto-retry backoff and the hard
        MaxConsecutiveCrashes abort; the failure/success counters + Armed latch drive
        the notification gate (Armed -> N failures -> Fired -> M successes -> Armed).
        A process-local counter would reset to 0 on every respawn, so the backoff
        could never escalate and a flapping host would email every cycle -- hence the
        load from runner.gating.json. FailuresBeforeAlert / SuccessesBeforeRearm come
        from the config's notification block (defaulting to 1). A read/parse failure
        on either file is soft: the counter keeps its seeded default.
    .OUTPUTS
        [hashtable] with CycleCount, ConsecutiveCrashes, FailuresBeforeAlert,
        SuccessesBeforeRearm, ConsecutiveFailures, ConsecutiveSuccesses, AlertArmed,
        GatingFile.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$StatusFile,
        [AllowNull()]$Config,
        [Parameter(Mandatory)][string]$RuntimeDir
    )
    $CycleCount = 0
    try {
        # status.json or, when that is unreadable, the counter kept beside it.
        $CycleCount = Read-StatusCycleCounter -StatusFilePath $StatusFile
    } catch { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_9ddc89743b60da78' -Arguments @{ value = "$_" }) }

    $ConsecutiveCrashes   = 0
    $FailuresBeforeAlert  = [int]($Config.notification.failuresBeforeAlert  ?? 1)
    $SuccessesBeforeRearm = [int]($Config.notification.successesBeforeRearm ?? 1)
    $ConsecutiveFailures  = 0
    $ConsecutiveSuccesses = 0
    $AlertArmed           = $true
    $GatingFile = Join-Path $RuntimeDir 'runner.gating.json'
    if (Test-Path -LiteralPath $GatingFile) {
        try {
            $gating = Get-Content -Raw $GatingFile -ErrorAction Stop | ConvertFrom-Json
            if ($null -ne $gating.consecutiveFailures)  { $ConsecutiveFailures  = [int]$gating.consecutiveFailures }
            if ($null -ne $gating.consecutiveSuccesses) { $ConsecutiveSuccesses = [int]$gating.consecutiveSuccesses }
            if ($null -ne $gating.alertArmed)           { $AlertArmed           = [bool]$gating.alertArmed }
            if ($null -ne $gating.consecutiveCrashes)   { $ConsecutiveCrashes   = [int]$gating.consecutiveCrashes }
        } catch {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_f0fa34c4f6e00a60' -Arguments @{ gatingFile = "$GatingFile"; message = "$($_.Exception.Message)" })
        }
    }
    return @{
        CycleCount           = $CycleCount
        ConsecutiveCrashes   = $ConsecutiveCrashes
        FailuresBeforeAlert  = $FailuresBeforeAlert
        SuccessesBeforeRearm = $SuccessesBeforeRearm
        ConsecutiveFailures  = $ConsecutiveFailures
        ConsecutiveSuccesses = $ConsecutiveSuccesses
        AlertArmed           = $AlertArmed
        GatingFile           = $GatingFile
    }
}

function Get-CycleAdmissionStoppedVM {
    <#
    .SYNOPSIS
        The readings this process's cycle-start admission took of the guests
        it stopped, by VM name; empty when there are none.
    .DESCRIPTION
        Admission force-stops every running guest before the cycle-start sweep
        runs, so by then a guest the hypervisor had restored and running reads
        as off. Admission reads each one first and keeps the readings in
        vm-admission.json (stoppedVms). Only a record written since this
        process started is this cycle's: the file outlives the process, and
        Debug-TestSequence.ps1 writes it too without ever sweeping. A missing,
        older or unreadable record yields nothing, and the sweep's own reads
        stand.
    .OUTPUTS
        [hashtable] VM name -> its reading (name, state, uptimeSeconds,
        createdUtc, and reason when the state is 'unknown').
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowNull()][AllowEmptyString()][string]$RuntimeDir = $env:YURUNA_RUNTIME_DIR)
    $byName = @{}
    if ([string]::IsNullOrWhiteSpace($RuntimeDir)) { return $byName }
    $path = Join-Path $RuntimeDir 'vm-admission.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $byName }
    try {
        # ConvertFrom-Json turns ISO-8601-looking strings into [DateTime]
        # unless told not to; a reading's createdUtc must stay the string
        # admission wrote.
        $jsonOption = @{}
        if ((Get-Command -Name ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $jsonOption.DateKind = 'String' }
        $doc = [IO.File]::ReadAllText($path) | ConvertFrom-Json -AsHashtable @jsonOption -ErrorAction Stop
        if ($doc -isnot [System.Collections.IDictionary]) { return $byName }
        $observed = [datetime]::MinValue
        $styles = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
        if (-not [datetime]::TryParse([string]$doc['observedUtc'], [Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$observed)) { return $byName }
        $started = Get-YurunaProcessStartUtc -ProcessID $PID
        if ($null -eq $started -or $observed -lt $started) { return $byName }
        foreach ($reading in @($doc['stoppedVms'])) {
            if ($reading -is [System.Collections.IDictionary] -and [string]$reading['name']) { $byName[[string]$reading['name']] = $reading }
        }
    } catch {
        Write-Verbose "The admission record is unreadable; the sweep's own reads stand: $($_.Exception.Message)"
    }
    return $byName
}

function Save-CycleLeftoverVMRecord {
    <#
    .SYNOPSIS
        Record each VM the cycle-start sweep is about to delete, in
        <cycle folder>/leftover-vms.json and on one leftover_vms_found event.
    .DESCRIPTION
        The sweep deletes what a killed or restarted cycle left behind, and
        with it the only evidence of what became of those VMs while no runner
        watched them: whether the hypervisor restored and ran them, or left
        them saved, suspended or off. Cycle-start admission has already
        stopped every one of them that was running, so a VM it stopped is
        recorded as admission read it just before the stop
        (Get-CycleAdmissionStoppedVM), with stoppedByAdmission and the state
        read here as stateAtSweep; any other VM is recorded as read here.

        Nothing is recorded when nothing is left over. When this function's
        own inventory read fails, the event carries no VMs and that failure as
        its reason: Remove-TestVM.ps1 reads the inventory again and
        refuses to delete only when its own read fails, so a listing that
        fails here and answers there is swept with no other record.

        A cycle with no folder yet (an orchestration cycle opens its own later
        in this process) gets no file. Its event waits in the runtime
        directory's pending queue, and Start-LogFile writes it into the stream
        of the cycle that opens next, ahead of cycle_start. Every read and
        write here is best-effort, so nothing here can stop the sweep.
    .OUTPUTS
        [object[]] the records, one per leftover VM; empty when none.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][string[]]$Prefix)
    if (-not (Get-Command Get-VMName -ErrorAction SilentlyContinue) -or -not (Get-Command Get-VMPlatformState -ErrorAction SilentlyContinue)) { return @() }
    $recordedUtc = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    $folder = [string](Get-Variable -Name __YurunaCycleFolder -Scope Global -ValueOnly -ErrorAction SilentlyContinue)
    $cycleOpen = $folder -and (Test-Path -LiteralPath $folder -PathType Container)
    $leftoverEvent = @{ timestamp = $recordedUtc; event = 'leftover_vms_found' }
    $records = @()
    $names = $null
    try {
        $names = @(Get-VMName -Prefix $Prefix)
    } catch {
        $leftoverEvent.reason = "inventory-unreadable: $($_.Exception.Message)"
    }
    if ($null -ne $names) {
        if ($names.Count -eq 0) { return @() }
        $admissionReading = Get-CycleAdmissionStoppedVM
        $records = @(foreach ($name in $names) {
            $atSweep = Get-VMPlatformState -VMName $name
            $beforeStop = $admissionReading[[string]$name]
            if ($null -eq $beforeStop) {
                $atSweep.stoppedByAdmission = $false
                $atSweep
            } else {
                $record = [ordered]@{ name = [string]$name; state = [string]$beforeStop['state']; uptimeSeconds = $beforeStop['uptimeSeconds']; createdUtc = $beforeStop['createdUtc'] }
                if ($beforeStop['reason']) { $record.reason = [string]$beforeStop['reason'] }
                $record.stoppedByAdmission = $true
                $record.stateAtSweep = [string]$atSweep.state
                $record
            }
        })
        if ($cycleOpen) {
            try {
                $document = [ordered]@{ schema = 'yuruna.leftover-vms/v1'; recordedUtc = $recordedUtc; prefixes = @($Prefix); vms = $records }
                [System.IO.File]::WriteAllText((Join-Path $folder 'leftover-vms.json'), ($document | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))
            } catch { Write-Verbose "leftover-vms.json write failed: $($_.Exception.Message)" }
        }
    }
    $leftoverEvent.leftoverVmCount = $records.Count
    $leftoverEvent.leftoverVms = $records
    # Without an open cycle the event would fall back to the log-root stream,
    # which nothing collects; queued, it joins the next cycle's stream.
    if (-not $cycleOpen -and (Get-Command Add-PendingCycleEvent -ErrorAction SilentlyContinue) -and
        (Add-PendingCycleEvent -EventRecord $leftoverEvent)) { return $records }
    if (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue) { Send-CycleEventSafely -EventRecord $leftoverEvent }
    return $records
}

function Remove-CycleStartOrphanVM {
    <#
    .SYNOPSIS
        Cycle-start sweep: remove every test-<prefix>* VM left over from a prior
        cycle killed before its teardown ran, soft-failing so cleanup can't fail
        the cycle.
    .DESCRIPTION
        The per-guest "Cleanup previous VM" inside the loop only clears the SAME-
        named VM, so a leftover guest from cycle N-1 (12 GB Startup, dynamic memory
        disabled) could starve cycle N's first guests with 0x800705AA before its own
        iteration evicted it. Running Remove-TestVM.ps1 here makes the cycle
        start from a clean slate without relying on the previous cycle's teardown.
        The child script still runs nested in this module's session state, so the
        caller's post-sweep Initialize-YurunaHost re-assert restores the global host
        contract exactly as before. Each VM it is about to delete is recorded first
        (Save-CycleLeftoverVMRecord).
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Delegates to Remove-TestVM.ps1 -- the same best-effort sweep the cycle body already ran; the child script owns its own confirmation surface.')]
    param(
        [Parameter(Mandatory)][string]$TestRoot,
        [Parameter(Mandatory)][string[]]$Prefix
    )
    # try/catch + EAP scoping mirrors the teardown invocation at end of cycle:
    # cleanup is best-effort, the cycle's pass/fail drives the exit code.
    Write-Output ""
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_4e76f60a2b0b1f0e' -Arguments @{ join = "$($Prefix -join "', '")" })
    # Zero the release tally here rather than at the teardown that reports it:
    # the count belongs to the cycle that asked, and the runner process outlives
    # the cycle, so a tally left standing would report the previous cycle's work
    # as this one's.
    if (Get-Command Reset-GuestDhcpReleaseTally -ErrorAction SilentlyContinue) {
        Reset-GuestDhcpReleaseTally -Confirm:$false
    }
    if (Get-Command Reset-GuestAddressFootprintTally -ErrorAction SilentlyContinue) {
        Reset-GuestAddressFootprintTally -Confirm:$false
    }
    # -Quiet suppresses the per-VM Stopping/Removed chatter + the Remove-
    # OrphanedVMFiles dump. Only a single line --
    #   "Running orphaned VM file cleanup: <path>"
    # -- still prints, proving the sweep ran. Direct invocation of
    # Remove-TestVM.ps1 (without -Quiet) keeps the full operator-
    # facing transcript. Warnings/errors remain visible either way.
    $null = Save-CycleLeftoverVMRecord -Prefix $Prefix
    try {
        & (Join-Path (Split-Path -Parent (Split-Path -Parent $TestRoot)) 'operate/Remove-TestVM.ps1') -Prefix $Prefix -Quiet
    } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_7732a27037630589' -Arguments @{ value = "$_" })
    }
}

function Remove-CycleTeardownOrphanVM {
    <#
    .SYNOPSIS
        Remove temporary VMs and record the result of the inventory check.
    .DESCRIPTION
        Remove-TestVM.ps1 sets EAP='Stop' in its own scope, so a Hyper-V
        non-terminating error (from it or its Remove-OrphanedVMArtifact.ps1 callee) can
        become terminating. Without the catch, such an error escapes past the loop's
        break and aborts the inner before its exit-code line -- the script exits 1
        even though status.json finalized the cycle as 'pass', dropping the outer
        into a 60-minute "new commits" wait. A cleanup error prevents pause confirmation.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Delegates to Remove-TestVM.ps1 -- the same best-effort teardown sweep the cycle body already ran; the child script owns its own confirmation surface.')]
    param(
        [Parameter(Mandatory)][int]$CycleCount,
        [Parameter(Mandatory)][string]$TestRoot,
        [Parameter(Mandatory)][string[]]$Prefix,
        [Parameter(Mandatory)][hashtable]$Result
    )
    $Result.Verified = $false
    # Cycle work is done -- everything from here is teardown the operator
    # should be able to watch from the same window. The explicit boundary
    # marker lets the operator (and any downstream log scraper) tell
    # cycle-work output from teardown output, and pins the moment we
    # transition into the cleanup + delay phase.
    Write-Output ""
    Write-Output "========"
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_882811c4bc2ae525' -Arguments @{ cycleCount = "$CycleCount" })
    Write-Output "========"

    # One line, every cycle, whatever the number. A release that silently never
    # happens is indistinguishable in the log from one that worked, which is how
    # a teardown path missing its guest key ran for as long as it did -- so the
    # count is stated even when it is perfect, because a reader who only ever
    # sees this line when something is wrong learns nothing from its absence.
    if (Get-Command Get-GuestDhcpReleaseTally -ErrorAction SilentlyContinue) {
        $releaseTally = Get-GuestDhcpReleaseTally
        if ($releaseTally.attempted -gt 0) {
            $note = if ($releaseTally.succeeded -lt $releaseTally.attempted) {
                ' The rest keep their address until the lease expires; a guest already unreachable at teardown is the ordinary reason.'
            } else { '' }
            Write-Output ((Format-YurunaOperatorMessage -Key 'runner.operator_d602430381e0ea54' -Arguments @{ succeeded = "$($releaseTally.succeeded)"; attempted = "$($releaseTally.attempted)"; note = "$note" }))
        } else {
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_3731b7cf783246dc')
        }
    }

    # --- REGION: https://yuruna.link/4220a755-000b
    # Stated every cycle, like the release line above and for the same reason:
    # "checked nine, all bounded" and "could check none" are wildly different
    # facts, and a line that appears only on violation reports them identically
    # by saying nothing. The count of guests CHECKED is printed first because it
    # is the one that says how much the verdict is worth.
    if (Get-Command Get-GuestAddressFootprintTally -ErrorAction SilentlyContinue) {
        $addressTally = Get-GuestAddressFootprintTally
        if ($addressTally.checked -gt 0) {
            Write-Output ((Format-YurunaOperatorMessage -Key 'runner.operator_c73196311e501c79' -Arguments @{ unbounded = "$($addressTally.checked - $addressTally.unbounded)"; checked = "$($addressTally.checked)" }))
            foreach ($move in @($addressTally.moves)) {
                Write-Output ((Format-YurunaOperatorMessage -Key 'runner.operator_42d2c6ca71d39f33' -Arguments @{ identity = "$($move.identity)"; previous = "$($move.previous)"; current = "$($move.current)" }))
            }
        } else {
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_48a3f144528d5b44')
        }
    }

    try {
        & (Join-Path (Split-Path -Parent (Split-Path -Parent $TestRoot)) 'operate/Remove-TestVM.ps1') -Prefix $Prefix -Quiet
        $Result.Verified = $? -and $LASTEXITCODE -eq 0
        if (-not $Result.Verified) { Write-Warning "Remove-TestVM.ps1 [exitCode=$LASTEXITCODE]" }
    } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.vm_cleanup_terminating_error' -Arguments @{ detail = "$_" })
        if ($_.InvocationInfo -and $_.InvocationInfo.PositionMessage) {
            foreach ($line in ($_.InvocationInfo.PositionMessage -split "`n")) {
                Write-Warning "  $line"
            }
        }
        if ($_.ScriptStackTrace) {
            foreach ($line in ($_.ScriptStackTrace -split "`n")) {
                Write-Warning "  $line"
            }
        }
    }
}

function Initialize-CycleAuthVault {
    <#
    .SYNOPSIS
        Import the authentication extension and open the vault connection for the
        cycle, soft-failing so a missing/broken auth provider defers to the
        per-guest credential ops rather than aborting the cycle here.
    .DESCRIPTION
        Initialize-VaultConnection creates an empty vault.yml if missing and is a
        no-op when one already exists. Nothing in the harness ever removes that
        file: the external-auth simulation only holds if user state outlives the
        cycle, so the vault and every plaintext guest password in it survive every
        cycle, pass or fail, until an operator deletes it by hand. A password read
        here may have been minted many cycles ago, and a retired guest's
        credential stays readable on disk long after the VM is gone.
        On any init error the underlying message is surfaced as
        a warning and the cycle continues -- the per-guest credential lookups will
        re-surface the real error at the point they need a secret.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Delegates to Import-Extension / Initialize-VaultConnection -- the same auth bootstrap the cycle body already performed; those callees own their own confirmation surface.')]
    param()
    try {
        [void](Import-Extension -Area 'authentication' -RequireSingle)
        Initialize-VaultConnection
    } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_7d810c19cbdcdd72' -Arguments @{ message = "$($_.Exception.Message)" })
    }
}

function Get-CycleGuestAndSequenceList {
    <#
    .SYNOPSIS
        Derive the cycle's GuestList and per-sequence SequenceList from the resolved
        cycle plan, falling back to the legacy guestSequence config list.
    .DESCRIPTION
        A planner-fatal cycle runs zero guests (empty lists so the guest loop is a
        no-op). A resolved plan yields the deduped guest list plus the ordered
        top-level sequence list the dashboard's per-sequence cards render. The legacy
        path (no plan) reads guestSequence from the config and leaves SequenceList
        empty, where the dashboard falls back to a flat per-guest list. Reads only
        the plan + config, never guest-loop state.
    .OUTPUTS
        [hashtable] with GuestList, SequenceList, and Source -- which input
        produced GuestList: 'plan', 'guestSequence' or 'none'.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Reads the plan/config and returns two in-memory lists; changes no system state, so ShouldProcess would not fit.')]
    param(
        [Parameter(Mandatory)][bool]$PlannerFatal,
        [AllowNull()]$CyclePlan,
        [AllowNull()]$Config
    )
    if ($PlannerFatal) {
        $GuestList    = @()
        $SequenceList = @()
        $Source       = 'none'
    } elseif ($CyclePlan -and $CyclePlan.Count -gt 0) {
        $GuestList    = Get-CyclePlanGuestList -Plan $CyclePlan
        # Ordered top-level sequences (test.runner.yml entries) -> guest(s),
        # for the dashboard's per-sequence cards. Empty on the legacy
        # guestSequence path below, where the dashboard falls back to a flat
        # per-guest list.
        $SequenceList = Get-CyclePlanSequenceList -Plan $CyclePlan
        $Source       = 'plan'
        # See https://yuruna.link/4213a0b3-00ec
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_f6a1e5218fec9db1' -Arguments @{ count = "$($CyclePlan.Count)"; count2 = "$($GuestList.Count)" }) -InformationAction Continue
    } else {
        $GuestList    = Get-GuestList -Config $Config
        $SequenceList = @()
        $Source       = 'guestSequence'
    }
    return @{
        GuestList    = $GuestList
        SequenceList = $SequenceList
        # Which input the guest set came from, so the transcript can name the
        # file that decided the cycle instead of leaving a reader to infer it
        # from a guestSequence key the cycle may never have read.
        Source       = $Source
    }
}

function Register-CycleGuestSshUserOverride {
    <#
    .SYNOPSIS
        Cascade each guest's planner-effective username into Test.Ssh's
        Get-GuestSshUser override registry so $vars-less SSH code paths target the
        cascaded account instead of the hard-coded default.
    .DESCRIPTION
        The planner threads `variables.username:` through New-YurunaVM (cloud-init) and
        Invoke-Sequence's $vars scope, but Get-GuestSshUser is the lookup point for
        code that does NOT receive $vars: Save-GuestDiagnostic (the baseline's
        saveSystemDiagnostic), the host driver Send-VMText/Send-VMKey SSH-mode
        dispatchers, and the inner runner's own fetchAndExecute SSH path. Without
        this registration the VM is created with the cascaded user but the harness's
        SSH probes target a default that no longer exists on the VM. Test.Ssh is
        loaded ad-hoc later in the cycle body; the override helpers are ensured
        present first. The registry is cleared before re-seeding so a prior cycle's
        override never leaks forward. No-op on a planner-fatal or plan-less cycle.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Delegates to Clear-/Set-GuestSshUserOverride -- the same in-memory registry seeding the cycle body already performed; those callees own their own confirmation surface.')]
    param(
        [Parameter(Mandatory)][bool]$PlannerFatal,
        [AllowNull()]$CyclePlan,
        [AllowEmptyCollection()]$GuestList,
        [Parameter(Mandatory)][string]$ModulesDir
    )
    if (-not (Get-Command Set-GuestSshUserOverride -ErrorAction SilentlyContinue)) {
        Import-Module (Join-Path $ModulesDir 'Test.Ssh.psm1') -Force -Global -ErrorAction SilentlyContinue
    }
    if (Get-Command Clear-GuestSshUserOverride -ErrorAction SilentlyContinue) {
        Clear-GuestSshUserOverride
    }
    if (-not $PlannerFatal -and $CyclePlan -and $CyclePlan.Count -gt 0 -and
        (Get-Command Set-GuestSshUserOverride -ErrorAction SilentlyContinue)) {
        foreach ($_gk in $GuestList) {
            $_merged = Get-CyclePlanSequencesForGuest -Plan $CyclePlan -GuestKey $_gk
            if ($_merged -and $_merged.effectiveUsername) {
                Set-GuestSshUserOverride -GuestKey $_gk -Username ([string]$_merged.effectiveUsername)
            }
        }
    }
}

function Set-CycleGuestProvenance {
    <#
    .SYNOPSIS
        Seed each guest's base-image provenance (actual ISO filename + source URL)
        onto the status doc so the UI shows e.g.
        "ubuntu-24.04.4-live-server-amd64.iso" instead of the guest key.
    .DESCRIPTION
        Each Initialize-GuestImage.ps1 writes a two-line sidecar (filename + source URL);
        Get-BaseImageProvenance reads it. A missing sidecar or blank URL leaves
        provenance empty and the UI falls back to the guest key. Per-cycle, so
        deleting the ISO + re-running Save-YurunaVMImage reflects on the next cycle. Pure
        side-effect over the guest list; reads no guest-loop state.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Delegates to Set-GuestProvenance -- the same status-doc seeding the cycle body already performed; that callee owns its own confirmation surface.')]
    param([AllowEmptyCollection()]$GuestList)
    foreach ($gk in $GuestList) {
        $imgPath = Get-YurunaVMImagePath -GuestKey $gk
        if ($imgPath) {
            $prov = Get-BaseImageProvenance -BaseImagePath $imgPath
            Set-GuestProvenance -GuestKey $gk -Filename $prov.Filename -Url $prov.Url
        }
    }
}

function Invoke-BoundedHostSystemDiagnostic {
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'ScriptPath is captured by the background job through using scope.')]
    param([Parameter(Mandatory)][string]$ScriptPath, [Parameter(Mandatory)][string]$OutFile,
        [ValidateRange(1, 3600)][int]$TimeoutSeconds = 120)
    $pwshPath = [Environment]::ProcessPath
    $job = Start-Job -ScriptBlock {
        & $using:pwshPath -NoProfile -NonInteractive -File $using:ScriptPath -OutFile $using:OutFile | Out-Null
    }
    try {
        if (Wait-Job -Job $job -Timeout $TimeoutSeconds) { Receive-Job -Job $job | Out-Null }
        else {
            Stop-Job -Job $job
            $timeoutLine = Format-YurunaOperatorMessage -Key 'runner.host_diagnostic_timeout'
            Add-Content -LiteralPath $OutFile -Value $timeoutLine
            # A diagnostic stopped here never writes its problem sidecar, so the
            # cycle report would carry no problem tally at all, and a host whose
            # diagnostic never finishes would look like one that found nothing.
            # The timeout is recorded as the one problem known, in the sidecar's
            # own shape; the sidecar feeds the report's tally line and no gate.
            $sidecar = [ordered]@{
                schema   = 'yuruna.diagnostic.problems/v1'
                count    = 1
                byClass  = [ordered]@{ 'DIAG.host-timeout' = 1 }
                problems = @([ordered]@{ class = 'DIAG.host-timeout'; message = $timeoutLine })
            }
            [IO.File]::WriteAllText("$OutFile.json", ($sidecar | ConvertTo-Json -Depth 5 -Compress), [Text.UTF8Encoding]::new($false))
        }
    } finally { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue }
}

function Start-CycleLogFile {
    <#
    .SYNOPSIS
        Read the incremented cycle number and open the per-cycle transcript,
        returning both so the caller can name artifacts and link the cycle folder.
    .DESCRIPTION
        CycleNumber is read (via Get-CycleNumber) AFTER Initialize-StatusDocument so
        it sees the incremented value (1, 2, 3, ...); it drives the 6-digit prefix in
        the cycleFolder name. Start-LogFile also publishes the folder URL onto the
        status doc (Set-CycleFolderUrl) so the dashboard can build per-guest tile
        links from it.
    .OUTPUTS
        [hashtable] with CycleNumber and LogFile.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Delegates to Start-LogFile -- the same transcript-open the cycle body already performed; that callee owns its own confirmation surface.')]
    param(
        [Parameter(Mandatory)][string]$TestRoot,
        [Parameter(Mandatory)][string]$CycleStartTimeUtc,
        [Parameter(Mandatory)][string]$Hostname,
        # The commits this cycle runs, framework entry first, passed through to
        # the cycle-opening event so the stream says which code produced it.
        [AllowNull()][AllowEmptyCollection()]$GitCommits
    )
    $CycleNumber = Get-CycleNumber
    $LogFile = Start-LogFile -TestRoot $TestRoot -CycleStartTimeUtc $CycleStartTimeUtc -Hostname $Hostname -CycleNumber $CycleNumber -GitCommits $GitCommits
    Write-Information -MessageData (Format-YurunaOperatorMessage -Key 'runner.operator_e8572ec44a49561c' -Arguments @{ logFile = "$LogFile" }) -InformationAction Continue
    return @{
        CycleNumber = $CycleNumber
        LogFile     = $LogFile
    }
}

function Save-CycleHostDiagnostic {
    <#
    .SYNOPSIS
        Capture cycle-start host state to host.diagnostic.txt at the root of the
        cycle folder, returning that path ($null when no cycle folder is open).
    .DESCRIPTION
        The host diagnostic (docker/kubectl state, disk pressure, listening sockets,
        recent kernel events, top processes) is written at the cycle ROOT so it sits
        alongside the cycle HTML log -- separate from the per-guest failure-time host
        diagnostic. Forked into a child pwsh so the diagnostic's Start-Transcript and
        global $script:Problems list don't leak into the runner. Soft-failing: a
        missing script or a failed capture is a warning, never a cycle failure, and
        the returned path then names a file that may not exist.

        Every runner cycle takes it: Start-CycleHostDiagnostic when the runner opens
        the cycle, Invoke-OrchestrationSequence -CaptureHostDiagnostic when an
        orchestration does. The orchestrator returns its exit code on the success
        stream, so the lines reporting the capture go to the information stream and
        the path is the only value this function emits.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
        Justification = '$global:__YurunaCycleFolder is the cross-module per-cycle folder handle the inner runner threads through its helpers; the cycle-start host diagnostic is written at its root.')]
    param([Parameter(Mandatory)][string]$RepoRoot)
    # Init null so a throw before assignment (e.g. a null cycle-folder global)
    # still yields a well-defined return.
    $cycleHostDiagOut = $null
    try {
        $hostDiagScript    = Join-Path $RepoRoot 'framework/automation/Get-SystemDiagnostic.ps1'
        $cycleHostDiagOut  = Join-Path $global:__YurunaCycleFolder 'host.diagnostic.txt'
        if (Test-Path -LiteralPath $hostDiagScript) {
            Invoke-BoundedHostSystemDiagnostic -ScriptPath $hostDiagScript -OutFile $cycleHostDiagOut
            if (Test-Path -LiteralPath $cycleHostDiagOut) {
                # Log line uses the cycle's stable identity so the
                # URL resolves to the post-rename location once Stop-
                # LogFile moves the folder to <base>/.
                $cycleBaseName = Get-StableCycleBaseName
                Write-Information -MessageData (Format-YurunaOperatorMessage -Key 'runner.operator_129990a926a40e2a' -Arguments @{ cycleBaseName = "$cycleBaseName" }) -InformationAction Continue
                # See https://yuruna.link/4213a0b3-00ed
                $hostDiagSidecar = "$cycleHostDiagOut.json"
                if (Test-Path -LiteralPath $hostDiagSidecar) {
                    try {
                        $diagDoc = Get-Content -Raw -LiteralPath $hostDiagSidecar -ErrorAction Stop |
                            ConvertFrom-Json -AsHashtable -ErrorAction Stop
                        if ($diagDoc -is [System.Collections.IDictionary]) {
                            $diagCount = if ($diagDoc.Contains('count')) { [int]$diagDoc['count'] } else { 0 }
                            if ($diagCount -gt 0) {
                                $diagByClass = if ($diagDoc['byClass'] -is [System.Collections.IDictionary]) { $diagDoc['byClass'] } else { @{} }
                                $diagTally = (@($diagByClass.Keys | Sort-Object | ForEach-Object { "$_=$($diagByClass[$_])" }) -join ', ')
                                Write-Information -MessageData (Format-YurunaOperatorMessage -Key 'runner.operator_5d4003f8fdb37099' -Arguments @{ diagCount = "$diagCount"; diagTally = "$diagTally" }) -InformationAction Continue
                            } else {
                                Write-Information -MessageData (Format-YurunaOperatorMessage -Key 'runner.operator_2f2b89b8229b6a83') -InformationAction Continue
                            }
                        }
                    } catch {
                        Write-Verbose "Cycle-start host diagnostic problem sidecar unreadable: $($_.Exception.Message)"
                    }
                }
            }
        } else {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_b7880bb57e65b573' -Arguments @{ hostDiagScript = "$hostDiagScript" })
        }
    } catch {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_c458b9ad926bc49e' -Arguments @{ message = "$($_.Exception.Message)" })
    }
    return $cycleHostDiagOut
}

function Start-CycleHostDiagnostic {
    <#
    .SYNOPSIS
        Capture cycle-start host state to the cycle folder (Save-CycleHostDiagnostic)
        and open the per-step perf log over it.
    .DESCRIPTION
        Start-PerfCycle is initialized AFTER the write so its hostInfoHash points at
        the fresh dump; when there is none (script missing / capture failed)
        Start-PerfCycle leaves the hash null and downstream rows lose that one
        dimension. Both rungs are soft-failing -- a diagnostic/perf error never fails
        the cycle. The captured path is consumed entirely here (it feeds
        Start-PerfCycle's hostInfoHash) and is not read downstream, so it is not
        returned -- only the "Host diagnostic (cycle start): ..." log line surfaces.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Delegates to Save-CycleHostDiagnostic / Start-PerfCycle -- the same soft-failing capture the cycle body already performed; those callees own their own confirmation surface.')]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$CycleStartTimeUtc,
        [Parameter(Mandatory)][string]$HostPlatform,
        [Parameter(Mandatory)][string]$Hostname,
        [AllowNull()][string]$GitCommit,
        [AllowNull()][string]$ProjectGitCommit
    )
    $cycleHostDiagOut = Save-CycleHostDiagnostic -RepoRoot $RepoRoot

    # Per-step structured perf log (Test.Performance.psm1). Initialized AFTER
    # the host diagnostic write so hostInfoHash points at the freshly
    # captured dump; cycleHostDiagOut may not exist (script missing /
    # capture failed), in which case Start-PerfCycle leaves the hash
    # null and downstream rows just lose that one dimension.
    if (Get-Command -Name Start-PerfCycle -ErrorAction SilentlyContinue) {
        try {
            Start-PerfCycle `
                -CycleStartTimeUtc            $CycleStartTimeUtc `
                -HostPlatform       $HostPlatform `
                -Hostname           $Hostname `
                -HarnessCommit      $GitCommit `
                -ProjectCommit      $ProjectGitCommit `
                -HostDiagnosticPath $cycleHostDiagOut
        } catch {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_99ba6b1738ddcff9' -Arguments @{ message = "$($_.Exception.Message)" })
        }
    }
}

function Get-GitHubConnectivityDiagnostic {
    <#
    .SYNOPSIS
        Probe DNS + TCP:443 reachability of github.com so a failed cycle-start
        `git pull` can be told apart from a local branch divergence.
    .DESCRIPTION
        Two probes: DNS resolution of github.com (catches NIC-down / no-DNS /
        Wi-Fi-off -- the observed symptom was literally "Could not resolve host:
        github.com") then a 3s TCP connect to :443 (catches firewall/proxy states
        where DNS resolves but HTTPS does not). The caller emits a network-specific
        operator message and suppresses the divergence/auth causes when either
        probe fails, and classifies the infra failure as network_timeout vs
        bootstrap_sync off the two flags. YURUNA_GITHUB_PROBE_ENDPOINT redirects
        the diagnostic for controlled outage qualification; the chosen endpoint
        is returned with the evidence. Both probes are try-guarded.
    .OUTPUTS
        [hashtable] with DnsResolved, TcpConnected (both [bool]) and Message ([string], '' when
        both probes pass).
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    $dnsResolved = $false; $tcpConnected = $false; $msg = ''
    $probeHost = 'github.com'; $probePort = 443
    try {
        if ($env:YURUNA_GITHUB_PROBE_ENDPOINT) {
            $endpoint = $null
            if (-not [uri]::TryCreate($env:YURUNA_GITHUB_PROBE_ENDPOINT, [UriKind]::Absolute, [ref]$endpoint) -or
                $endpoint.Scheme -notin @('http', 'https') -or -not $endpoint.Host) {
                throw [FormatException]::new('Invalid YURUNA_GITHUB_PROBE_ENDPOINT.')
            }
            $probeHost = $endpoint.Host; $probePort = $endpoint.Port
        }
        [void][System.Net.Dns]::GetHostAddresses($probeHost)
        $dnsResolved = $true
    } catch {
        $msg = "DNS resolution of $probeHost failed: $($_.Exception.Message)"
    }
    if ($dnsResolved) {
        try {
            $tcp = New-Object System.Net.Sockets.TcpClient
            $async = $tcp.BeginConnect($probeHost, $probePort, $null, $null)
            $tcpConnected = $async.AsyncWaitHandle.WaitOne(3000) -and $tcp.Connected
            $tcp.Close()
            if (-not $tcpConnected) { $msg = "TCP connect to ${probeHost}:$probePort did not connect (DNS resolved but HTTPS unreachable)" }
        } catch {
            $msg = "TCP connect to ${probeHost}:$probePort threw: $($_.Exception.Message)"
        } finally {
            if ($tcp) { $tcp.Dispose() }
        }
    }
    return @{ DnsResolved = $dnsResolved; TcpConnected = $tcpConnected; Message = $msg; HostName = $probeHost; Port = $probePort; EndpointOverride = [bool]$env:YURUNA_GITHUB_PROBE_ENDPOINT }
}

function Write-GitPullFailureBanner {
    <#
    .SYNOPSIS
        Print the cycle-start git-sync failure banner, steering the operator to
        host-side network causes (unplugged NIC, dropped Wi-Fi, dead DNS) when a
        DNS/TCP probe failed, or git-side causes (divergence/uncommitted/auth)
        when the network is fine. Pure output; the probe result comes from
        Get-GitHubConnectivityDiagnostic.
    #>
    [CmdletBinding()]
    param([bool]$DnsResolved, [bool]$TcpConnected, [string]$NetDiag, [string]$ErrorMessage)
    Write-Output ""
    Write-Output "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_d63204d143ea3d13')
    if ($ErrorMessage) {
        Write-Output $ErrorMessage
    } elseif (-not $DnsResolved -or -not $TcpConnected) {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_137d30041e9fa016' -Arguments @{ netDiag = "$NetDiag" })
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_26e46bcd3899a7d0')
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_6104479e2632e4fe')
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_f9fad05d7af1ebdb')
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_9800331c5d965a39')
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_7883b802e36302a6')
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_23dbec8c48c57844')
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_e7ccc3250e90b5a0')
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_bbd0a338c354d649')
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_4603e7553feb36e3')
        Write-Output "    macOS   : ifconfig ; ping -c 3 8.8.8.8 ; ping -c 3 github.com"
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_b183d4809d9dad1d')
    } else {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_2b7566bc6087dcaa')
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_2e7eb677b607c67e')
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_0d2bb1e23a0f67d7')
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_a3a2127faa06053b')
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_85f4b92d0b8d1787')
    }
    Write-Output "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    Write-Output ""
}

function Write-CapabilityGateFailureBanner {
    <#
    .SYNOPSIS
        Print the capability-gate failure banner: the cycle plan references a host
        I/O action no backend on this host registered, has a step whose handler
        runs a host command or calls an OCR engine this host does not have, or
        requires OCR with no provider available. Pure output; $Cap is a Test-CyclePlanCapabilityFromPlan
        result. The caller still zeroes the guest list + writes the infra record.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Cap)
    Write-Output ""
    Write-Output "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_c8888c363a0fb388' -Arguments @{ hostPlatform = "$($Cap.hostPlatform)" })
    if ($Cap.missingHostIO.Count) {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_d2c6af70339c9e86')
        foreach ($a in $Cap.missingHostIO) { Write-Output "    - $a" }
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_802a4b0de5d5f942')
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_e44d1c53aa9fba0b')
    }
    if ($Cap.missingHostCommand.Count) {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.capability_gate_host_command_missing')
        foreach ($missing in $Cap.missingHostCommand) {
            Write-Output "    - $($missing.command)"
            foreach ($step in $missing.steps) {
                Write-Output (Format-YurunaOperatorMessage -Key 'runner.capability_gate_host_command_step' -Arguments @{ sequence = "$($step.sequence)"; step = [int]$step.step; action = "$($step.action)" })
            }
        }
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.capability_gate_host_command_remedy')
    }
    if ($Cap.missingOcrEngine.Count) {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.capability_gate_ocr_engine_missing')
        foreach ($missing in $Cap.missingOcrEngine) {
            Write-Output "    - $($missing.engine)"
            foreach ($step in $missing.steps) {
                Write-Output (Format-YurunaOperatorMessage -Key 'runner.capability_gate_ocr_engine_step' -Arguments @{ sequence = "$($step.sequence)"; step = [int]$step.step; action = "$($step.action)" })
            }
        }
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.capability_gate_ocr_engine_remedy')
    }
    if ($Cap.ocrRequired -and -not $Cap.ocrAvailable) {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_02d1fa76ed2f0ae2')
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_20c8d607a6fb6e96')
    }
    Write-Output "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
}

function Get-CapabilityGateFailureMessage {
    <#
    .SYNOPSIS
        The error message of the capability gate's plan_invalid record: the
        missing host I/O actions, each missing host command with the steps that
        run it, the OCR verdict, and each missing OCR engine with the steps
        that call it. $Cap is a Test-CyclePlanCapabilityFromPlan result.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)]$Cap)
    $commands = foreach ($missing in $Cap.missingHostCommand) {
        $steps = @(foreach ($step in $missing.steps) { "$($step.sequence) step $($step.step) $($step.action)" }) -join ', '
        "$($missing.command) ($steps)"
    }
    $message = "Missing host I/O: $($Cap.missingHostIO -join ', '); Missing host commands: $(@($commands) -join '; '); ocrRequired=$($Cap.ocrRequired) ocrAvailable=$($Cap.ocrAvailable)"
    if ($Cap.missingOcrEngine.Count) {
        $engines = foreach ($missing in $Cap.missingOcrEngine) {
            $steps = @(foreach ($step in $missing.steps) { "$($step.sequence) step $($step.step) $($step.action)" }) -join ', '
            "$($missing.engine) ($steps)"
        }
        $message += "; Missing OCR engines: $(@($engines) -join '; ')"
    }
    return $message
}

function Test-CycleHostNetworkDegraded {
    <#
    .SYNOPSIS
        Does THIS host currently offer no working bridged path for its guests --
        i.e. does it own External virtual switches and does every one of them
        classify as broken?
    .DESCRIPTION
        A virtual switch object outlives its uplink binding across a host reboot:
        the switch is still enumerable, still named, still marked External, and
        nothing it carries forwards. That is why this is probed live every cycle
        rather than read from a state file -- and why the answer must be re-derived
        for the CURRENT cycle, so a recovered host stops relabeling genuine guest
        faults the moment it recovers.

        The classifier is private to the Hyper-V host driver, so it is resolved
        through Get-Command and its absence (KVM/UTM hosts, an operator session
        with no driver imported) reads as "not degraded". Fail-open throughout:
        only a switch that POSITIVELY classifies unhealthy counts, and the host is
        called degraded only when it has External switches and none of them is
        usable -- with one usable bridge left the guests still land on a segment
        that forwards. Evaluated at most once per process, which for the inner
        runner (one cycle per process) is exactly once per cycle.
    .OUTPUTS
        [bool] $true only when every External switch on this host is unusable.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()
    if ($null -ne $script:CycleHostNetworkDegraded) { return [bool]$script:CycleHostNetworkDegraded }
    $degraded = $false
    $verdictText = 'unknown'
    $recordField = $null
    try {
        $classifier = Get-Command Test-YurunaExternalSwitchUplink -ErrorAction SilentlyContinue
        if ($classifier -and (Get-Command Get-VMSwitch -ErrorAction SilentlyContinue)) {
            $externalSwitches = @(Get-VMSwitch -ErrorAction SilentlyContinue | Where-Object { "$($_.SwitchType)" -eq 'External' })
            if ($externalSwitches.Count -gt 0) {
                # -SwitchName ONLY: binding any record parameter puts the
                # classifier in injected mode for all of them at once, so a
                # switch record passed without the adapter and host-IP records
                # would be judged against no adapters and always read 'unknown'.
                $verdicts = @(foreach ($sw in $externalSwitches) {
                    [string](& $classifier -SwitchName ([string]$sw.Name))
                })
                $usable = @($verdicts | Where-Object { $_ -in @('healthy', 'unknown') })
                $degraded = ($usable.Count -eq 0)
                if ($degraded) {
                    $verdictText = (@(for ($i = 0; $i -lt $externalSwitches.Count; $i++) {
                        "$($externalSwitches[$i].Name)=$($verdicts[$i])"
                    }) -join ', ')
                    # The host_network_degraded handler quotes these two fields
                    # from the record a degraded cycle files.
                    $recordField = [ordered]@{
                        hostNetworkSwitch  = (@($externalSwitches | ForEach-Object { [string]$_.Name }) -join ', ')
                        hostNetworkVerdict = ($verdicts -join ', ')
                    }
                }
            }
        }
    } catch {
        # Unevaluable is never degraded -- a probe that throws must not demote a
        # working host or relabel a real guest fault as somebody else's problem.
        Write-Verbose "Host-network verdict unevaluable, treating as healthy: $($_.Exception.Message)"
        $degraded = $false
    }
    $script:CycleHostNetworkDegraded = $degraded
    $script:CycleHostNetworkVerdict  = $verdictText
    $script:CycleHostNetworkRecordField = $recordField
    return $degraded
}

function Resolve-HostNetworkFailureClass {
    <#
    .SYNOPSIS
        Re-file a per-guest network symptom against the host when this cycle's
        guest-network path is degraded; return every other class untouched.
    .DESCRIPTION
        A host whose bridge carries nothing makes each network-touching guest fail
        with its own local symptom -- network_timeout or provisioning_failure --
        and both of those sit in the transient fast-retry allow-lists shared by
        warm resume and the outer runner's automatic repair pause-skip. Filed as the
        symptom, the record therefore steers two independent retry mechanisms at a
        fault no guest can influence; filed against the host it routes to the
        operator instead. host_network_degraded is deliberately absent from both
        allow-lists, which is the load-bearing part.

        Bootstrap and planner stages are left alone: they use parenthesized pseudo
        guest keys and their network is the runner's own reach to git/the project
        repo over the physical NIC, not the guest bridge.
    .OUTPUTS
        [string] the class to file.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][string]$FailureClass,
        [string]$GuestKey = ''
    )
    $class = [string]$FailureClass
    if ($class -notin @('network_timeout', 'provisioning_failure')) { return $class }
    if ([string]::IsNullOrWhiteSpace($GuestKey) -or $GuestKey.StartsWith('(')) { return $class }
    if (-not (Test-CycleHostNetworkDegraded)) { return $class }
    return 'host_network_degraded'
}

function Write-CycleHostNetworkReclassification {
    <#
    .SYNOPSIS
        Re-file the engine-written last_failure.json against the host when this
        cycle's guest-network path is degraded, at the point the record lives.
    .DESCRIPTION
        The sequence engine classifies what the GUEST saw, so a fetch that never
        completed lands as network_timeout. Both consumers that decide whether to
        retry -- warm resume (Read-WarmResumeCheckpoint) and the outer runner's
        automatic repair pause-skip (Get-OuterLastFailureClass) -- read that same
        file, so overriding the class anywhere else leaves them retrying against a
        bridge that cannot carry the retry either. Rewriting the record itself is
        what actually starves both.

        Only the class field is rewritten; the engine's richer step / sequence /
        repro fields are preserved, and a record whose class is not a guest-network
        symptom is never touched. Best-effort by contract: an unreadable or
        unwritable record is left exactly as the engine wrote it. Writes its status
        line straight to the pipeline -- do not capture this function's output.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$GuestKey)
    if (-not $env:YURUNA_LOG_DIR) { return }
    if (-not (Test-CycleHostNetworkDegraded)) { return }
    $failFile = Join-Path $env:YURUNA_LOG_DIR 'last_failure.json'
    if (-not (Test-Path -LiteralPath $failFile)) { return }
    if (-not (Get-Command Write-YurunaStateFile -ErrorAction SilentlyContinue)) { return }
    try {
        $rec = Get-Content -Raw -LiteralPath $failFile -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if ($rec -isnot [System.Collections.IDictionary] -or -not $rec.Contains('failureClass')) { return }
        $current = [string]$rec['failureClass']
        $reclassified = Resolve-HostNetworkFailureClass -FailureClass $current -GuestKey $GuestKey
        if ($reclassified -eq $current) { return }
        $rec['failureClass'] = $reclassified
        if ($reclassified -eq 'host_network_degraded' -and $script:CycleHostNetworkRecordField) {
            foreach ($name in $script:CycleHostNetworkRecordField.Keys) { $rec[$name] = $script:CycleHostNetworkRecordField[$name] }
        }
        $null = Write-YurunaStateFile -Path $failFile -Content ($rec | ConvertTo-Json -Depth 12) -WarnOnFailure -Confirm:$false
        # Re-mirror so the cycle folder's copy carries the re-filed class the
        # retry consumers route on rather than the symptom it replaced.
        if (Get-Command Copy-CycleFailureRecord -ErrorAction SilentlyContinue) {
            $null = Copy-CycleFailureRecord
        }
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_5b83be1d49000cd4' -Arguments @{ cycleHostNetworkVerdict = "$script:CycleHostNetworkVerdict"; reclassified = "$reclassified"; current = "$current" })
    } catch {
        Write-Verbose "Host-network reclassification of $failFile skipped: $($_.Exception.Message)"
    }
}

function Write-CycleFailureExecutionTail {
    <#
    .SYNOPSIS
        Attach a matching execution-log tail or an explicit attribution verdict.
    .DESCRIPTION
        The engine classifies from what the screen showed, so the cause it stores
        is OCR output -- text that has been through a camera. A URL comes back as
        `https://192Z.168.7.42`, `awaiting` as `auaiting`, `daemon` as `daenon`.
        That is enough to send a reader hunting a host that does not exist and
        enough to defeat a search for the error text. The same output exists on
        the guest as bytes, written by the wrapper that ran the script, and it is
        already being collected next to this record.

        The guest reuses one log path, and a download failure on an older wrapper
        leaves the preceding invocation there. Only a complete header identifying
        the failed script and both invocation IDs can supply this failure's tail.
        Missing or mismatched identity stays explicit without replacing ocrTail.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowNull()]$ExecutionLog,
        [Parameter(Mandatory)][string]$LogPath,
        [string]$VMName,
        [string]$GuestKey,
        [ValidatePattern('^[a-z0-9-]+$')][string]$UnavailableReasonCode = 'execution-log-absent'
    )
    if (-not $env:YURUNA_LOG_DIR) { return }
    # Normalized rather than typed to [string]: the SSH rung hands this a single
    # string today, but a cast of a line ARRAY joins on spaces and would flatten
    # the log into one unreadable line -- a corruption that looks like data.
    $executionText = if ($ExecutionLog -is [System.Array]) {
        (@($ExecutionLog) | ForEach-Object { [string]$_ }) -join "`n"
    } else {
        [string]$ExecutionLog
    }
    $failFile = Join-Path $env:YURUNA_LOG_DIR 'last_failure.json'
    if (-not (Test-Path -LiteralPath $failFile)) { return }
    if (-not (Get-Command Write-YurunaStateFile -ErrorAction SilentlyContinue)) { return }
    try {
        $rec = Get-Content -Raw -LiteralPath $failFile -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if ($rec -isnot [System.Collections.IDictionary]) { return }
        if (($VMName -and $rec.vmName -cne $VMName) -or ($GuestKey -and $rec.guestKey -cne $GuestKey)) { return }
        if (-not $rec.Contains('context') -or $rec['context'] -isnot [System.Collections.IDictionary]) { return }
        $ctx = $rec['context']
        # Only a record that already carries a cause block gets one: a crash
        # record deliberately has none, and inventing one here would hand every
        # consumer a shape the schema does not promise.
        if (-not $ctx.Contains('causeDetail') -or $ctx['causeDetail'] -isnot [System.Collections.IDictionary]) { return }
        $expected = Get-FailureExecutionLogContext -Record $rec -VMName ([string]$rec.vmName) -GuestKey ([string]$rec.guestKey)
        if (-not (Get-Command Get-GuestExecutionLogVerdict -ErrorAction SilentlyContinue)) {
            Import-Module (Join-Path $PSScriptRoot 'Test.Diagnostic.psm1') -Global -ErrorAction Stop
        }
        $verdict = Get-GuestExecutionLogVerdict -ExecutionLog $executionText @expected
        if ([string]::IsNullOrWhiteSpace($executionText)) { $verdict.reasonCode=$UnavailableReasonCode }
        $cause = $ctx['causeDetail']
        $null = $cause.Remove('executionTail')
        $null = $cause.Remove('executionLogPath')
        $null = $cause.Remove('retryExhausted')
        $cause['executionLog'] = $verdict
        # Bounded like the OCR tail beside it. This record gets read in a
        # terminal and pasted into reports; an unbounded script log would bury
        # every other field in it.
        if ($verdict.state -eq 'current') {
            $tailLines = @($executionText -split "`r?`n") | Select-Object -Last 40
            $cause['executionTail']    = ($tailLines -join "`n")
            $cause['executionLogPath'] = $LogPath
            # The bytes name the sources a stalled apt-get update waited on,
            # which the screen reading the record started from cannot.
            if (Get-Command Get-GuestAptUpdateStall -ErrorAction SilentlyContinue) {
                $aptUpdateStall = Get-GuestAptUpdateStall -Output $executionText
                if ($aptUpdateStall) { $cause['aptUpdateStall'] = $aptUpdateStall }
            }
            # The last guest retry that gave up during the step, from the
            # record its library wrote: the URL and status the OCR tail can
            # only show mangled. The payload may have tolerated it and failed
            # on something else; atSeconds beside logEndSeconds tells.
            if (Get-Command Get-GuestRetryExhausted -ErrorAction SilentlyContinue) {
                $retryExhausted = Get-GuestRetryExhausted -ExecutionLog $executionText
                if ($retryExhausted) { $cause['retryExhausted'] = $retryExhausted }
            }
        }
        $null = Write-YurunaStateFile -Path $failFile -Content ($rec | ConvertTo-Json -Depth 12) -WarnOnFailure -Confirm:$false
        # Re-mirror so the cycle folder's copy carries the verbatim tail too.
        if (Get-Command Copy-CycleFailureRecord -ErrorAction SilentlyContinue) {
            $null = Copy-CycleFailureRecord
        }
        if ($verdict.state -eq 'current') {
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_41ccadccc24c8f1c' -Arguments @{ count = "$(@($tailLines).Count)" })
        }
    } catch {
        Write-Verbose "Execution-tail enrichment of $failFile skipped: $($_.Exception.Message)"
    }
}

function Test-InfraFailureRecordReplaceable {
    <#
    .SYNOPSIS
        $true when an infra-failure record may replace the record at -Path.
    .DESCRIPTION
        A record written before the current guest iteration began belongs to an
        earlier failure -- another guest's, or this guest's from an earlier
        iteration -- and keeping it would file this failure under that one's
        class. A record written since then is this iteration's own: the engine's
        richer account of the same failure, or the record of the dependency whose
        failure an orchestration stage inherits, so it is kept. Outside a guest
        iteration nothing shows a record to be stale, and it is kept.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $true }
    if (-not $script:GuestIterationStartedUtc) { return $false }
    return ([IO.File]::GetLastWriteTimeUtc($Path) -lt [datetime]$script:GuestIterationStartedUtc)
}

function Write-CycleInfraFailure {
    <#
    .SYNOPSIS
        Land a schema-v2 infra-failure record (on disk + the event stream + the
        dashboard) for a cycle stage that fails OUTSIDE the sequence engine (git
        sync, project clone, plan, image, VM provisioning). Those stages never
        write last_failure.json or a step_failure event on their own, leaving the
        remediation loop blind to half the failure surface.
    .DESCRIPTION
        Writes to the LOG ROOT ($env:YURUNA_LOG_DIR) when set -- where the engine
        writes last_failure.json and where the routing consumers (Get-Outer-
        LastFailureClass, Invoke-Remediation) read it -- else the per-cycle folder
        (bootstrap stages before Start-LogFile). An existing last_failure.json
        is replaced only when it was written before the current guest iteration
        began -- another guest's, or this guest's from an earlier iteration --
        so this failure is not filed under that one's class; a record from the
        current iteration is the richer account of the same failure and is kept
        (Test-InfraFailureRecordReplaceable). It is fully guarded (every builder call gated on Get-Command; one catch) so
        telemetry can never fail the cycle. The builders (New-InfraFailureRecord,
        Write-YurunaStateFile, Send-CycleEventSafely, Set-LastFailureSummary) are
        imported -Global by the runner and resolved from the global scope; if none
        is resolvable this is a no-op -- Test.InnerRunner's
        'Write-CycleInfraFailure' Pester test asserts the record IS written when the
        builders are present, so a resolution break fails loudly instead of
        silently dropping infra records. $HostPlatform is passed explicitly rather
        than captured from an enclosing scope.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
        Justification = '$global:__YurunaCycleFolder is the cross-module per-cycle folder handle; used only as the fallback record directory when $env:YURUNA_LOG_DIR is unset.')]
    param(
        [Parameter(Mandatory)][string]$Stage,
        [Parameter(Mandatory)][string]$FailureClass,
        [string]$Severity = 'hard',
        [string]$GuestKey = '',
        [string]$VMName = '',
        [string]$ErrorMessage = '',
        [Parameter(Mandatory)][string]$HostPlatform,
        # Passed straight through to the record builder: only the host driver
        # that made the failing call can measure the machine at the instant it
        # failed, so the stage forwards what it was handed rather than taking a
        # reading of its own here, seconds and one teardown later.
        [AllowNull()][hashtable]$HostMemory,
        [AllowNull()][hashtable]$HostStorage,
        [hashtable[]]$DependencyFailures = @(),
        # Top-level record fields the class's recovery handler quotes, such as
        # the two addresses of a dhcp_identity_unbounded move.
        [AllowNull()][hashtable]$ClassDetail,
        # When the failing stage began, from a caller whose stage runs the
        # engine: the event then names the VM and step of an engine record
        # kept since then, rather than only the stage.
        [Nullable[datetime]]$SinceUtc = $null
    )
    try {
        $dir = if ($env:YURUNA_LOG_DIR) { $env:YURUNA_LOG_DIR }
               elseif ($global:__YurunaCycleFolder) { $global:__YurunaCycleFolder }
               else { $null }
        if (-not $dir) { return }
        if (-not (Get-Command New-InfraFailureRecord -ErrorAction SilentlyContinue)) { return }
        # Re-file a per-guest network symptom against the host at the point the
        # record is PRODUCED, so the on-disk record, the event stream and the
        # dashboard summary all carry one class. Overriding downstream (in the
        # quarantine fold alone) would leave the retry consumers reading the
        # symptom and retrying a fault no guest can influence.
        $effectiveClass = Resolve-HostNetworkFailureClass -FailureClass $FailureClass -GuestKey $GuestKey
        $rec = New-InfraFailureRecord -Stage $Stage -FailureClass $effectiveClass -Severity $Severity `
            -GuestKey $GuestKey -VMName $VMName -HostPlatform $HostPlatform -ErrorMessage $ErrorMessage `
            -HostMemory $HostMemory -HostStorage $HostStorage -DependencyFailures $DependencyFailures
        $detailSets = @(
            if ($effectiveClass -eq 'host_network_degraded' -and $script:CycleHostNetworkRecordField) { $script:CycleHostNetworkRecordField }
            if ($ClassDetail) { $ClassDetail }
        )
        foreach ($set in $detailSets) { foreach ($name in $set.Keys) { $rec.File[$name] = $set[$name] } }
        $failFile = Join-Path $dir 'last_failure.json'
        if ((Test-InfraFailureRecordReplaceable -Path $failFile) -and (Get-Command Write-YurunaStateFile -ErrorAction SilentlyContinue)) {
            $null = Write-YurunaStateFile -Path $failFile -Content ($rec.File | ConvertTo-Json -Depth 12) -WarnOnFailure -Confirm:$false
            # Mirror into the cycle folder at classification time: the record
            # above sits at the shared log root, which the next guest's first
            # sequence start clears, so an infra failure on a non-final guest
            # otherwise leaves the cycle with no record of it. Only on the branch
            # that actually wrote -- a suppressed write has nothing new to mirror
            # and would overwrite the richer record it just declined to replace.
            if (Get-Command Copy-CycleFailureRecord -ErrorAction SilentlyContinue) {
                $null = Copy-CycleFailureRecord -LogDir $dir
            }
        } elseif (Test-Path -LiteralPath $failFile) {
            # A stage's sequence runs apart from the cycle's event stream, so
            # this event is all the pool ever sees of the record the run kept.
            try {
                $kept = Get-Content -Raw -LiteralPath $failFile | ConvertFrom-Json -Depth 12
                $installerFailure = $kept.context.causeDetail.installerFailure
                if ($installerFailure.kind) {
                    $rec.Event.causeInstallerFailure = "$($installerFailure.kind): $($installerFailure.summary)".TrimEnd(' ', ':')
                }
                # The VM, sequence, step and nested run that failed, which a host
                # action leaves empty, and the stall read inside that run. Only
                # a record the engine wrote since the stage began is that run's:
                # one kept from before it names another failure, an infra record
                # names only the stage that wrote it, and the orchestrator
                # inherits the stage's class from no older record either.
                if ($null -ne $SinceUtc -and [string]$kept.reason -cin @('step', 'crash') -and
                    [IO.File]::GetLastWriteTimeUtc($failFile) -ge $SinceUtc) {
                    if (-not $rec.Event.vmName -and $kept.vmName) { $rec.Event.vmName = [string]$kept.vmName }
                    if (-not $rec.Event.sequenceName -and $kept.sequenceName) { $rec.Event.sequenceName = [string]$kept.sequenceName }
                    if ($kept.action) { $rec.Event.action = [string]$kept.action }
                    if ($kept.context.nestedNode) { $rec.Event.nestedNode = [string]$kept.context.nestedNode }
                    if ($kept.context.causeDetail.aptUpdateStall.summary) {
                        $rec.Event.causeAptUpdateStall = [string]$kept.context.causeDetail.aptUpdateStall.summary
                    }
                }
            } catch { Write-Verbose "kept failure record unreadable: $($_.Exception.Message)" }
        }
        if (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue) {
            Send-CycleEventSafely -EventRecord $rec.Event
        }
        if (Get-Command Set-LastFailureSummary -ErrorAction SilentlyContinue) {
            Set-LastFailureSummary -FailureClass $effectiveClass -Severity $Severity `
                -SequenceName $Stage -GuestKey $GuestKey -StepName $Stage `
                -ErrorMessage $ErrorMessage -VMName $VMName -ClassificationSource 'infra-stage' -Reason 'infra' -Confirm:$false
        }
    } catch { $null = $_ }
}

function Invoke-RunnerBootstrapFailureGate {
    <#
    .SYNOPSIS
        Route a bootstrap-stage failure (git pull / project clone -- the stages
        that fail before a cycle plan exists) through the SAME consecutive-failure
        notification gating as an in-cycle failure, so a persistent bootstrap
        problem alerts once per streak instead of once per cycle.
    .DESCRIPTION
        Bumps the streak counters and, when armed AND the failure count has reached
        the alert threshold, sends one Send-CycleFailureNotification and disarms
        until the streak clears. The caller owns the cycle outcome: it sets
        $OverallPassed=$false and `break` so the carry-back persists the gating
        counters across the single-cycle respawn and the process exits non-zero
        (the outer then enters its failure-pause). A bootstrap failure is not a
        code crash, so $ConsecutiveCrashes is left untouched -- a persistent outage
        is throttled by the outer failure-pause, not the MaxConsecutiveCrashes
        abort. The GitPull and ProjectClone paths share this block; only Stage /
        ErrorMessage / GitCommit / FailureClass differ.

        Mutates $GatingState IN PLACE (ConsecutiveFailures / ConsecutiveSuccesses /
        AlertArmed; reads FailuresBeforeAlert / SuccessesBeforeRearm) and writes its
        status lines straight to the pipeline. Do NOT capture this function's output
        -- doing so would swallow the console lines (and the mutation is the
        contract, not a return value).
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Mutates the passed gating-state bag and sends one notification for an already-decided failure; the caller owns the cycle-outcome flag + break, so ShouldProcess would not fit.')]
    param(
        [Parameter(Mandatory)][hashtable]$GatingState,
        [Parameter(Mandatory)][string]$Stage,
        [string]$ErrorMessage = '',
        [AllowNull()][string]$GitCommit,
        [Parameter(Mandatory)][string]$FailureClass,
        [Parameter(Mandatory)][string]$HostPlatform
    )
    $GatingState.ConsecutiveSuccesses = 0
    $GatingState.ConsecutiveFailures++
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.failure_alert_state' -Arguments @{ failures = $GatingState.ConsecutiveFailures; threshold = $GatingState.FailuresBeforeAlert; state = $(if ($GatingState.AlertArmed) { 'armed' } else { 'suppressed' }) })
    if ($GatingState.AlertArmed -and $GatingState.ConsecutiveFailures -ge $GatingState.FailuresBeforeAlert) {
        Send-CycleFailureNotification `
            -HostPlatform            $HostPlatform `
            -SubjectSuffix       $Stage `
            -GuestKey            '(bootstrap)' `
            -StepName            $Stage `
            -ErrorMessage        $ErrorMessage `
            -CycleStartTimeUtc             '(not yet assigned)' `
            -GitCommit           $GitCommit `
            -DefaultFailureClass $FailureClass `
            -DefaultSeverity     'hard'
        $GatingState.AlertArmed = $false
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_a48765c7df8045c2' -Arguments @{ successesBeforeRearm = "$($GatingState.SuccessesBeforeRearm)" })
    } else {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_6527df681ce06de1' -Arguments @{ consecutiveFailures = "$($GatingState.ConsecutiveFailures)"; failuresBeforeAlert = "$($GatingState.FailuresBeforeAlert)"; alertArmed = "$($GatingState.AlertArmed)" })
    }
}


function Invoke-RunnerTempHousekeeping {
    <#
    .SYNOPSIS
        Remove what killed processes and killed cycles left in the temp
        folders, and say how much, once per cycle.
    .DESCRIPTION
        Two sweeps, each owned by the module that knows the shapes it removes:
        Remove-YurunaOrphanedRuntimeIpc (the .NET runtime entries of processes
        that are gone) and Remove-YurunaStaleTempEntry (the harness's own temp
        names, past their age). Both are bounded and never throw; a failure
        here costs a line in the log, never the cycle.
    .OUTPUTS
        [pscustomobject] RuntimeIpc, HarnessTemp (the two sweep summaries, or
        $null for a sweep that was not available).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()
    $result = [ordered]@{ RuntimeIpc = $null; HarnessTemp = $null }
    foreach ($sweep in @(
            @{ Name = 'RuntimeIpc'; Command = 'Remove-YurunaOrphanedRuntimeIpc' }
            @{ Name = 'HarnessTemp'; Command = 'Remove-YurunaStaleTempEntry' })) {
        if (-not (Get-Command -Name $sweep.Command -ErrorAction SilentlyContinue)) { continue }
        try {
            $summary = & $sweep.Command -Confirm:$false
            $result[$sweep.Name] = $summary
            if ($summary -and [int]$summary.Removed -gt 0) {
                $line = Format-YurunaOperatorMessage -Key 'runner.temp_housekeeping_removed' -Arguments @{
                    removed = "$($summary.Removed)"; sweep = "$($sweep.Name)"; roots = "$(@($summary.Roots) -join ', ')"
                }
                Write-Information $line -InformationAction Continue
                if (Get-Command Write-InnerLog -ErrorAction SilentlyContinue) { Write-InnerLog $line }
            }
        } catch {
            Write-Verbose "Invoke-RunnerTempHousekeeping: $($sweep.Command) failed: $($_.Exception.Message)"
        }
    }
    return [pscustomobject]$result
}

function Test-RunnerHypervisorControlGate {
    <#
    .SYNOPSIS
        Ask the host driver, before the cycle builds anything, whether the
        hypervisor still acts on lifecycle verbs.
    .DESCRIPTION
        A hypervisor can keep answering state queries while every start, stop
        and delete waits out its timeout. Nothing in the cycle preamble sends a
        lifecycle verb, so without this gate that state surfaces an hour later,
        as a host action or a VM start that "exited 1". The driver's probe, asked to
        exercise one no-op lifecycle verb, answers in seconds; a corroborated
        timeout on that verb is the one outcome that fails this gate, filed as
        hypervisor_unresponsive with the driver's control snapshot beside it.
        Every other answer -- a responsive hypervisor, a probe that could not
        decide, a driver without the lifecycle probe -- passes, and says why
        in Reason, because this gate names one fault and refuses nothing else.
    .PARAMETER HostPlatform
        The detected host platform, for the record.
    .PARAMETER Config
        The cycle configuration; vmStart.testVMNamePrefix names the VMs the
        probe prefers for its no-op verb.
    .PARAMETER TimeoutSeconds
        Cap for each hypervisor call the probe makes.
    .OUTPUTS
        [pscustomobject] HostPlatform, Ok, Probed, Reason, Message, Probe, Snapshot.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$HostPlatform,
        [AllowNull()]$Config,
        [ValidateRange(1, 600)][int]$TimeoutSeconds = 20
    )
    $record = [ordered]@{ HostPlatform = $HostPlatform; Ok = $true; Probed = $false; Reason = 'not-applicable'; Message = ''; Probe = $null; Snapshot = $null }
    $probeCommand = Get-Command -Name Invoke-VirtualizationProbe -ErrorAction SilentlyContinue
    if (-not $probeCommand -or -not $probeCommand.Parameters.ContainsKey('LifecycleProbe')) { return [pscustomobject]$record }
    $prefix = [System.Collections.Generic.List[string]]::new()
    try {
        $vmStart = if ($Config -is [System.Collections.IDictionary]) { $Config['vmStart'] } elseif ($null -ne $Config) { $Config.vmStart } else { $null }
        $configured = if ($vmStart -is [System.Collections.IDictionary]) { $vmStart['testVMNamePrefix'] } elseif ($null -ne $vmStart) { $vmStart.testVMNamePrefix } else { $null }
        if (-not [string]::IsNullOrWhiteSpace("$configured")) { $prefix.Add([string]$configured) }
    } catch { Write-Verbose "Test-RunnerHypervisorControlGate: no VM name prefix in the configuration: $($_.Exception.Message)" }
    if ($prefix.Count -eq 0) { $prefix.Add('test-') }
    $probe = $null
    try {
        # No dialog window: the only timeout this gate acts on follows an
        # answered listing, which already rules the consent dialog out.
        $probe = Invoke-VirtualizationProbe -TimeoutSeconds $TimeoutSeconds -LifecycleProbe -LifecycleProbePrefix ([string[]]$prefix.ToArray()) `
            -Corroborate -DialogWindowSeconds 0
    } catch {
        $record.Reason = "probe-threw: $($_.Exception.Message)"
        return [pscustomobject]$record
    }
    $record.Probed = $true
    $record.Probe = $probe
    if ($null -eq $probe) { $record.Reason = 'probe-empty'; return [pscustomobject]$record }
    $record.Reason = "$($probe.state)/$($probe.reason)"
    $lifecycle = $null
    if ($probe.evidence -and $probe.evidence.PSObject.Properties['lifecycle']) { $lifecycle = $probe.evidence.lifecycle }
    if ([string]$probe.state -eq 'Unresponsive' -and [string]$probe.reason -eq 'timeout' -and $lifecycle -and [string]$lifecycle.outcome -eq 'timeout') {
        $record.Ok = $false
        $record.Message = Format-YurunaOperatorMessage -Key 'runner.hypervisor_control_unresponsive' -Arguments @{
            state = "$($probe.state)"; reason = "$($probe.reason)"; lifecycle = "$($lifecycle.verb) $($lifecycle.vmName): $($lifecycle.outcome)"
        }
        if (Get-Command -Name Save-UtmControlSnapshot -ErrorAction SilentlyContinue) {
            try { $record.Snapshot = Save-UtmControlSnapshot -Trigger 'cycle-start-control-gate' -VMName $lifecycle.vmName -Confirm:$false }
            catch { Write-Verbose "Test-RunnerHypervisorControlGate: snapshot failed: $($_.Exception.Message)" }
        }
    }
    return [pscustomobject]$record
}

function Sync-RunnerBootstrapGateCounter {
    <#
    .SYNOPSIS
        Copies current counters into the shared bootstrap gate state.
    .PARAMETER State
        The initialized shared gating record.
    .PARAMETER Failures
        Current failure streak.
    .PARAMETER Successes
        Current success streak.
    .PARAMETER Armed
        Current notification latch.
    #>
    [CmdletBinding()]
    param([hashtable]$State, [int]$Failures, [int]$Successes, [bool]$Armed)
    $State.ConsecutiveFailures = $Failures
    $State.ConsecutiveSuccesses = $Successes
    $State.AlertArmed = $Armed
}

function Wait-CyclePauseFlag {
    <#
    .SYNOPSIS
        Holds a cycle boundary while refreshing the watchdog and pause events.
    .PARAMETER FlagFile
        The cycle pause signal.
    .PARAMETER StepHeartbeatFile
        The watchdog heartbeat to refresh while held.
    .PARAMETER ShutdownState
        The shared shutdown signal.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [string]$FlagFile, [string]$StepHeartbeatFile, [hashtable]$ShutdownState,
        [switch]$CleanupVerified, [string]$PauseMessage
    )
    $confirmed = $false
    $cyclePauseHeldFrom    = [DateTime]::UtcNow
    # See https://yuruna.link/4213a0b3-00ee
    $pauseAttempt = 1
    try {
        while ((Test-Path -LiteralPath $FlagFile) -and -not (Test-CycleShutdownRequested -ShutdownState $ShutdownState)) {
            # A resume and a new pause can occur between polls. Write a new record for each request.
            if ($CleanupVerified) {
                $ticks = [IO.File]::GetLastWriteTimeUtc($FlagFile).Ticks
                $stamp = Get-PauseFlagStamp -Path $FlagFile
                if (-not $confirmed -or $ticks -ne $confirmedTicks -or $stamp -cne $cyclePauseRequestedAt) {
                    $confirmed = Set-YurunaCyclePauseReached -RuntimeDir $env:YURUNA_RUNTIME_DIR -RequestedAtUtc $stamp -Confirm:$false
                    if ($confirmed) {
                        $confirmedTicks = $ticks
                        $cyclePauseRequestedAt = $stamp
                        $cyclePauseHeldFrom = [DateTime]::UtcNow
                        Write-Information $PauseMessage -InformationAction Continue
                        Send-CyclePauseEvent -EventName 'sequence_paused' -RequestedAtUtc $stamp
                    }
                }
            }
            Write-RunnerStepHeartbeat -Path $StepHeartbeatFile
            Start-Sleep -Milliseconds (Get-PollDelayMs -Attempt $pauseAttempt)
            $pauseAttempt++
        }
    } finally {
        Clear-YurunaCyclePauseReached -RuntimeDir $env:YURUNA_RUNTIME_DIR -Confirm:$false
    }
    if (Test-CycleShutdownRequested -ShutdownState $ShutdownState) {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_2b0da17830e5ba59') -InformationAction Continue
        return 'shutdown'
    }
    if ($confirmed) {
        $cyclePauseHeldSeconds = [int]([DateTime]::UtcNow - $cyclePauseHeldFrom).TotalSeconds
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_f51bf94661f91a03' -Arguments @{ cyclePauseHeldSeconds = "${cyclePauseHeldSeconds}" }) -InformationAction Continue
        Send-CyclePauseEvent -EventName 'sequence_resumed' -RequestedAtUtc $cyclePauseRequestedAt -HeldSeconds $cyclePauseHeldSeconds
    }
    return 'resumed'
}

function Send-CyclePauseEvent {
    <#
    .SYNOPSIS
        Emit one end of a cycle-boundary operator hold to the event stream.
    .DESCRIPTION
        Both cycle-pause gates (pre-delay and post-delay) report through here so
        the two cannot drift apart, and so a cycle whose wall-clock is mostly an
        operator hold reads as one rather than as a slow cycle. Unlike the
        sequence-level gate, this hold runs with the guests already torn down, so
        nothing on a guest can expire underneath it: the pair is duration
        reporting, not cause.

        Telemetry never blocks the gate -- an emitter that is not loaded is
        skipped rather than waited on.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('sequence_paused','sequence_resumed')][string]$EventName,
        [AllowEmptyString()][string]$RequestedAtUtc = '',
        [int]$HeldSeconds = -1
    )
    if (-not (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue)) { return }
    $record = @{
        timestamp      = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
        event          = $EventName
        pauseScope     = 'cycle'
        label          = '[cycle boundary]'
        requestedAtUtc = [string]$RequestedAtUtc
    }
    # Only on the release event: an open hold has no duration yet, and a zero
    # would read as one that ended instantly.
    if ($HeldSeconds -ge 0) { $record['heldSeconds'] = [int]$HeldSeconds }
    Send-CycleEventSafely -EventRecord $record
}

function Get-InnerFrameworkPullPlan {
    <#
    .SYNOPSIS
        Whether the cycle's inner pulls the framework, and the warning the
        cycle owes the operator when no pull ran at all.
    .DESCRIPTION
        The outer runner pulls the framework at the start of every cycle and
        hands the inner the selection it installed; the inner then must not
        pull a second moving tip, or the cycle's preflight would describe other
        code. A handoff is therefore a pull that already ran, not a skipped
        one. Only -NoGitPull leaves a cycle with no pull, and only then does the
        cycle warn that the pull was skipped.
    .PARAMETER NoGitPull
        The cycle's -NoGitPull option.
    .PARAMETER SourceHandoff
        The source handoff the outer runner wrote for this cycle, or $null.
    .OUTPUTS
        [hashtable] @{ Pull; Warning }; Warning is empty when nothing is owed.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([bool]$NoGitPull, [AllowNull()][object]$SourceHandoff)
    if ($NoGitPull) { return @{ Pull = $false; Warning = 'Git pull was skipped (-NoGitPull).' } }
    return @{ Pull = (-not $SourceHandoff); Warning = '' }
}

<#
.SYNOPSIS
    Run the runner's single inner cycle: git pull, project clone, module
    re-import, plan resolution, per-guest provision/sequence execution, failure
    capture, notification gating, and the inter-cycle delay, driven by $State.
#>
function Invoke-RunnerInnerCycle {
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
        Justification = '$global:__Yuruna* are the cross-module channels with Yuruna.Log (per-cycle folder, run id, HTML transcript) the cycle body reads.')]
    param([Parameter(Mandatory)][hashtable]$State)
    # Fail fast on a malformed $State so a renamed/dropped key is named at the call
    # boundary instead of surfacing as a null-deref deep inside the cycle body.
    Assert-RunnerCycleState -State $State
    $RepoRoot          = $State.RepoRoot
    $TestRoot          = $State.TestRoot
    $SequencesDir      = $State.SequencesDir
    $ScreenshotsDir    = $State.ScreenshotsDir
    $StatusFile        = $State.StatusFile
    $ConfigPath        = $State.ConfigPath
    $TemplatePath      = $State.TemplatePath
    $HostPlatform          = $State.HostPlatform
    $ModulesDir        = $State.ModulesDir
    $NoHostService   = $State.NoHostService
    $NoGitPull         = $State.NoGitPull
    $NoProjectClone    = $State.NoProjectClone
    $CycleDelaySeconds = $State.CycleDelaySeconds
    $cachingProxyUrl   = $State.CachingProxyUrl
    $startScript       = $State.StartScript
    $StepHeartbeatFile = $State.StepHeartbeatFile
    # Shared with the entry point's Ctrl+C handler (same dictionary instance),
    # so a flip of ['Requested'] there ends this cycle.
    $ShutdownState     = $State.ShutdownState
    # Config-reload state: Sync-RunnerCycleConfig mutates $cfg and the body
    # re-reads the mirrored locals after each sync.
    $cfg                  = $State.RunnerCfgState
    $Config               = $State.Config
    $sourceHandoff = if ($State.ContainsKey('SourceHandoff')) { $State.SourceHandoff } else { $null }
    $sourceContext = if ($sourceHandoff) { (Get-GitSourceConfiguration -ConfigPath $ConfigPath).context } else { $null }
    $installedSources = if ($sourceHandoff) { Read-InstalledGitSource -RepoRoot $RepoRoot } else { @{} }
    $projectSourceSelection = if ($sourceHandoff) { $sourceHandoff.project } else { $null }
    $StopOnFailure        = $cfg.StopOnFailure
    $GetImageRefreshSeconds = $cfg.GetImageRefreshSeconds
    $CycleDelaySeconds           = $cfg.CycleDelaySeconds
# --- REGION: Continuous test loop
# Load the cycle counter + gating counters (persisted across the single-cycle
# respawn via status.json + runner.gating.json) and reassign each local by name.
# The crash counter drives the escalating auto-retry backoff and the hard
# MaxConsecutiveCrashes abort further down; a cycle that reaches finalization
# (pass OR guest-failure) resets it to 0. The gating latch follows
# Armed -> (N failures) -> Fired -> (M successes) -> Armed.
$gatingState          = Initialize-CycleGatingState -StatusFile $StatusFile -Config $Config -RuntimeDir $env:YURUNA_RUNTIME_DIR
$CycleCount           = $gatingState.CycleCount
$ConsecutiveCrashes   = $gatingState.ConsecutiveCrashes
$FailuresBeforeAlert  = $gatingState.FailuresBeforeAlert
$SuccessesBeforeRearm = $gatingState.SuccessesBeforeRearm
$ConsecutiveFailures  = $gatingState.ConsecutiveFailures
$ConsecutiveSuccesses = $gatingState.ConsecutiveSuccesses
$AlertArmed           = $gatingState.AlertArmed
$GatingFile           = $gatingState.GatingFile
$OverallPassed        = $true
$MaxConsecutiveCrashes = 3
# Set when a host operation holds this cycle at a gate site. The cycle ends
# before changing anything, OverallPassed stays true and the gating counters
# are untouched: a held cycle is neither a pass nor a failure.
$gateHeld         = $false
$configGateFailed     = $false
$skippedGuests        = [System.Collections.Generic.List[string]]::new()
$cycleDegraded        = $false

# Run-once scope: per-cycle iteration is owned by the outer Start-TestRunner.ps1,
# so this body executes exactly once. do/while($false) states that single pass
# explicitly; the body's early-exit `break`s each funnel to the post-loop $State
# copy below, and no `continue` re-runs the scope.
do {
    if (Test-CycleShutdownRequested -ShutdownState $ShutdownState) {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_898775c7ac2d973a')
        break
    }

    # Runner gate, before any cycle work: a host operation that is reclaiming
    # or repairing must not race this cycle's host checks, git pull or sweeps.
    if (-not (Test-YurunaRunnerCycleGate -Site 'cycle-start')) {
        $gateHeld = $true
        break
    }

    # Re-check host conditions each cycle -- settings can revert (OS
    # update, manual change) between long-running cycles.
    $hostConditionVerdict = Get-HostConditionVerdict -HostPlatform $HostPlatform
    if (-not $hostConditionVerdict.Passed) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_e0b5e1d79e3bf108')
        $hostCondErr = $hostConditionVerdict.Message
        # See https://yuruna.link/4213a0b3-00ef
        $staleFailureRecord = if ($env:YURUNA_LOG_DIR) { Join-Path $env:YURUNA_LOG_DIR 'last_failure.json' } else { $null }
        if ($staleFailureRecord -and (Test-Path -LiteralPath $staleFailureRecord)) {
            Remove-Item -LiteralPath $staleFailureRecord -Force -ErrorAction SilentlyContinue
        }
        # A refused cycle is a FAILED cycle. Leaving the flag at its $true
        # initialization exits 0, so the outer respawns immediately with no
        # failure-pause, no notification and no inter-cycle delay -- a host that
        # cannot run at all becomes a silent tight spawn/exit loop.
        $OverallPassed = $false
        # The verdict's class: elevation_required for that condition, 'unknown'
        # for the rest. What matters for routing is that it is NOT one of the
        # transient classes the outer's automatic repair fast-retries -- this
        # failure is unfixable without an operator at the console.
        Write-CycleInfraFailure -Stage 'HostCondition' -FailureClass $hostConditionVerdict.FailureClass -HostPlatform $HostPlatform `
            -Severity 'hard' -GuestKey '(host)' -ErrorMessage $hostCondErr
        # Same latch as the other pre-cycle failures (armed -> N failures ->
        # fired -> M successes), so a host left unfixed alerts once per streak
        # instead of once per respawn.
        Sync-RunnerBootstrapGateCounter -State $gatingState -Failures $ConsecutiveFailures -Successes $ConsecutiveSuccesses -Armed $AlertArmed
        $hostCondGate = $gatingState
        Invoke-RunnerBootstrapFailureGate -GatingState $hostCondGate -Stage 'HostCondition' `
            -ErrorMessage $hostCondErr -GitCommit (Get-CurrentGitCommit -RepoRoot $RepoRoot) `
            -FailureClass $hostConditionVerdict.FailureClass -HostPlatform $HostPlatform
        $ConsecutiveFailures  = $hostCondGate.ConsecutiveFailures
        $ConsecutiveSuccesses = $hostCondGate.ConsecutiveSuccesses
        $AlertArmed           = $hostCondGate.AlertArmed
        break
    }

    # Ensure a usable display surface for this cycle (e.g. attach a virtual
    # display on a headless Hyper-V host) so screen-capture/OCR survives the
    # physical monitor coming and going mid-run (KVM switch). Opt-in: the
    # Hyper-V virtual display attaches only when YURUNA_VIRTUAL_DISPLAY is set.
    # Idempotent and cheap -- short-circuits when already present; no-op on
    # hosts that need nothing (or when the opt-in is off). Never throws.
    # See docs/host-hyperv.md.
    Initialize-HostDisplay -HostPlatform $HostPlatform

    # See https://yuruna.link/4213a0b3-00f0
    try { $null = Initialize-HostMetricsExporter -HostPlatform $HostPlatform }
    catch { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_e208ce7a4ad46b27' -Arguments @{ message = "$($_.Exception.Message)" }) }

    # Temp-folder housekeeping, once per cycle on every host platform. Each pwsh a
    # bounded command, a watchdog or a timeout killed left its runtime IPC
    # entries behind, and the harness's own temp files from a cycle that was
    # killed have nobody else to remove them; neither is ever read again.
    $null = Invoke-RunnerTempHousekeeping
    $OverallPassed  = $true
    $FailedGuest    = $null
    $FailedStep     = $null
    $FailureMessage = $null
    $script:CycleFinalized = $false
    $script:DiagnosticPreservedVMName = ''
    $Warnings = [System.Collections.Generic.List[string]]::new()

    # Infra-stage failures (git sync, project clone, plan, image, VM provisioning)
    # fail outside the sequence engine, so they get a classified, routable
    # last_failure.json + event record via Write-CycleInfraFailure below.

  try {

    Write-Output ""
    Write-Output "========"
    Write-Output "  CYCLE $CycleCount"
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_e56662ca69d3b0f1' -Arguments @{ zzz = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')" })
    Write-Output "========"

    # The gate can close while the host checks above run; re-read it right
    # before the pull.
    if (-not (Test-YurunaRunnerCycleGate -Site 'git-pull')) {
        $gateHeld = $true
        break
    }

    # --- REGION: Host vault: fresh per cycle
    Initialize-CycleAuthVault

    # --- REGION: Git pull
    # Resolve the configured upstream on every cycle so a host that returns
    # online adopts its current snapshot even when the remote rewrote history.
    # The shared updater preserves pins, local edits and operator state.
    $frameworkPull = Get-InnerFrameworkPullPlan -NoGitPull ([bool]$NoGitPull) -SourceHandoff $sourceHandoff
    if ($frameworkPull.Pull) {
        if (-not (Invoke-GitPull -RepoRoot $RepoRoot)) {
            # The updater reports the operation that actually failed. Probing
            # GitHub here could misclassify a local edit or a file:// source.
            $gitPullErr = Get-LastGitUpdateFailure
            if (-not $gitPullErr) { $gitPullErr = 'Framework update failed; inspect the Git diagnostics above.' }
            $gitPullErr = ConvertTo-RecoverySafeText -Text $gitPullErr
            Write-GitPullFailureBanner -ErrorMessage $gitPullErr
            $gitPullCommit = (Get-CurrentGitCommit -RepoRoot $RepoRoot)
            # See https://yuruna.link/4213a0b3-00f1
            $gitClass = 'bootstrap_sync'
            Write-CycleInfraFailure -Stage 'GitPull' -FailureClass $gitClass -GuestKey '(bootstrap)' -ErrorMessage $gitPullErr -HostPlatform $HostPlatform
            # Route this bootstrap failure through the shared consecutive-failure
            # notification gating (see Invoke-RunnerBootstrapFailureGate). break +
            # $OverallPassed=$false carry the counters across the single-cycle
            # respawn and exit non-zero into the outer failure-pause; a sync failure
            # is not a code crash, so $ConsecutiveCrashes is left untouched.
            $OverallPassed = $false
            Sync-RunnerBootstrapGateCounter -State $gatingState -Failures $ConsecutiveFailures -Successes $ConsecutiveSuccesses -Armed $AlertArmed
            $bootstrapGate = $gatingState
            Invoke-RunnerBootstrapFailureGate -GatingState $bootstrapGate -Stage 'GitPull' `
                -ErrorMessage $gitPullErr -GitCommit $gitPullCommit -FailureClass $gitClass -HostPlatform $HostPlatform
            $ConsecutiveFailures  = $bootstrapGate.ConsecutiveFailures
            $ConsecutiveSuccesses = $bootstrapGate.ConsecutiveSuccesses
            $AlertArmed           = $bootstrapGate.AlertArmed
            break
        }
    } elseif ($frameworkPull.Warning) {
        $Warnings.Add($frameworkPull.Warning)
    }
    $GitCommit = Get-CurrentGitCommit -RepoRoot $RepoRoot

    # --- REGION: Pooled repos override
    # See https://yuruna.link/4213a0b3-00f2
    $script:PoolAssignedProjectUrl = $null
    $script:PoolAssignedBy = $null
    # New-YurunaVM renders each guest seed in a child process, which reads this
    # cycle's repositories only from the environment (Get-YurunaGitHubSource).
    $env:YURUNA_POOL_FRAMEWORK_URL = $null
    $env:YURUNA_POOL_PROJECT_URL = $null
    if ($Config -is [System.Collections.IDictionary] -and $Config.repositories -is [System.Collections.IDictionary]) {
        $poolManifestForRepos = if (Get-Command Read-YurunaPoolManifest -ErrorAction SilentlyContinue) { Read-YurunaPoolManifest } else { $null }
        $poolRepositories = if ($poolManifestForRepos -is [System.Collections.IDictionary]) { $poolManifestForRepos['repositories'] } else { $null }
        if ($poolRepositories -is [System.Collections.IDictionary] -and $poolRepositories['frameworkUrl'] -and $poolRepositories['projectUrl']) {
            $Config.repositories['frameworkUrl'] = [string]$poolRepositories['frameworkUrl']
            $Config.repositories['projectUrl']   = [string]$poolRepositories['projectUrl']
            $env:YURUNA_POOL_FRAMEWORK_URL = [string]$poolRepositories['frameworkUrl']
            $env:YURUNA_POOL_PROJECT_URL   = [string]$poolRepositories['projectUrl']
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_b9980767ec32acdd' -Arguments @{ poolID = [string]$poolManifestForRepos['poolID']; frameworkUrl = [string]$poolRepositories['frameworkUrl']; projectUrl = [string]$poolRepositories['projectUrl'] }) -InformationAction Continue
            $script:PoolAssignedProjectUrl = [string]$poolRepositories['projectUrl']
            $script:PoolAssignedBy = [ordered]@{
                poolID = [string]$poolManifestForRepos['poolID']
            }
        }
    }

    # --- REGION: Assigned-project access probe
    # See https://yuruna.link/4213a0b3-00f3
    if ($script:PoolAssignedProjectUrl -and -not $NoProjectClone) {
        $accessMarker = Join-Path $env:YURUNA_RUNTIME_DIR 'project.access.json'
        if ($projectSourceSelection) {
            $probe = @{ ExitCode = $(if ($projectSourceSelection.success) { 0 } else { 1 }); Output = [string]$projectSourceSelection.detail }
        } elseif ($sourceContext -and $script:PoolAssignedProjectUrl -and (Get-GitMirrorRepository -Url $script:PoolAssignedProjectUrl)) {
            $projectSourceSelection = Resolve-GitSourceSelection -RepositoryUrl $script:PoolAssignedProjectUrl -Ref HEAD -SourceContext $sourceContext -Operation Gate
            $probe = @{ ExitCode = $(if ($projectSourceSelection.success) { 0 } else { 1 }); Output = [string]$projectSourceSelection.detail }
        } else { $probe = Invoke-GitNetworkCommand -GitArgs @('ls-remote', '--exit-code', '--quiet', $script:PoolAssignedProjectUrl, 'HEAD') -TimeoutSeconds 30 }
        # The auth/network split is load-bearing. An auth refusal is permanent
        # and needs a human; a timeout is transient and the existing backoff is
        # the right response. Conflating them would either page someone for a
        # blip or burn remediation attempts on a permission problem.
        $accessStatus = if ($probe.ExitCode -eq 0) { 'ok' }
                        elseif ($projectSourceSelection -and $projectSourceSelection.failureClass -eq 'project_access_denied') { 'denied' }
                        elseif (Test-GitRemoteAuthFailure -Output $probe.Output) { 'denied' }
                        else { 'unreachable' }
        $accessRecord = [ordered]@{
            url        = $script:PoolAssignedProjectUrl
            status     = $accessStatus
            assignedBy = $script:PoolAssignedBy
            checkedAt  = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
            detail     = if ($accessStatus -eq 'ok') { '' } else { "$($probe.Output)".Trim() }
        }
        try {
            [System.IO.File]::WriteAllText($accessMarker, ($accessRecord | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false))
        } catch { Write-Verbose "project.access.json write failed: $($_.Exception.Message)" }

        if ($accessStatus -eq 'denied') {
            # Fail the cycle hard, and do NOT fall back to this host's own
            # project: a green cycle running something the pool did not assign
            # would misreport the pool's coverage. project_access_denied routes
            # to operator_intervention_required, so this does not consume
            # automatic repair attempts on a problem no retry can fix.
            $accessMsg = (Format-YurunaOperatorMessage -Key 'runner.assigned_project_denied' -Arguments @{ project = $script:PoolAssignedProjectUrl; pool = $script:PoolAssignedBy.poolID; detail = $accessRecord.detail }).Replace("`n", [Environment]::NewLine)
            Write-Warning $accessMsg
            Write-CycleInfraFailure -Stage 'ProjectAccess' -FailureClass 'project_access_denied' -GuestKey '(bootstrap)' -ErrorMessage $accessMsg -HostPlatform $HostPlatform
            # Same exit shape as the ProjectClone failure below: the shared
            # bootstrap gate carries the consecutive-failure counters across the
            # single-cycle respawn and applies the notification thresholds, and
            # `break` exits into the outer failure-pause. Not a code crash, so
            # $ConsecutiveCrashes is untouched.
            $OverallPassed = $false
            Sync-RunnerBootstrapGateCounter -State $gatingState -Failures $ConsecutiveFailures -Successes $ConsecutiveSuccesses -Armed $AlertArmed
            $accessGate = $gatingState
            Invoke-RunnerBootstrapFailureGate -GatingState $accessGate -Stage 'ProjectAccess' `
                -ErrorMessage $accessMsg -GitCommit $GitCommit -FailureClass 'project_access_denied' -HostPlatform $HostPlatform
            $ConsecutiveFailures  = $accessGate.ConsecutiveFailures
            $ConsecutiveSuccesses = $accessGate.ConsecutiveSuccesses
            $AlertArmed           = $accessGate.AlertArmed
            break
        }
        if ($accessStatus -eq 'unreachable') {
            # Transient: let the clone below try and fail through the existing
            # network path, which already has the right backoff.
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_2a962400b1a920c9' -Arguments @{ poolAssignedProjectUrl = "$($script:PoolAssignedProjectUrl)" })
        }
    }

    if (-not $script:PoolAssignedProjectUrl) {
        Remove-Item -LiteralPath (Join-Path $env:YURUNA_RUNTIME_DIR 'project.access.json') -ErrorAction SilentlyContinue
    }

    # --- REGION: Refresh <RepoRoot>/project from test.config.yml's repositories.projectUrl
    # Cycle starts from a clean project tree so previous cycle artifacts
    # (resources.output*.yml, helm renders, generated kubeconfigs) cannot
    # leak forward. Skipped when repositories.projectUrl is empty - that path is
    # the in-tree stop-gap where data/work/project/ ships with the framework repo.
    $projUrl = $null
    if ($Config -is [System.Collections.IDictionary] -and
        $Config.repositories -is [System.Collections.IDictionary] -and
        $Config.repositories.Contains('projectUrl')) {
        $projUrl = [string]$Config.repositories.projectUrl
    }
    $cloneStep = $null
    if ($NoProjectClone) {
        # A caller that replaced the checkout itself before invoking the
        # inner by hand. Trust the on-disk state; just
        # verify the project's .git is present so the cycle's downstream
        # consumers (HEAD capture, sequence planner, fetch-and-execute
        # tarball builders) don't trip over a missing tree.
        $projectDir = Join-Path $RepoRoot 'data/work/project'
        if (-not (Test-Path -LiteralPath (Join-Path $projectDir '.git'))) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_0bd78cad6aa93694' -Arguments @{ projectDir = "$projectDir" })
            $cloneRes = @{ success = $false; skipped = $false; errorMessage = (Format-YurunaOperatorMessage -Key 'runner.operator_686b7e0d1a7de64a' -Arguments @{ projectDir = "$projectDir" }) }
        } else {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_2f250144728022eb' -Arguments @{ projectDir = "$projectDir" }) -InformationAction Continue
            $cloneRes = @{ success = $true; skipped = $false; errorMessage = $null }
        }
    } else {
        $acceptedAt = if ($projectSourceSelection -and $sourceHandoff -and $sourceHandoff.projectAcceptedAt) { $sourceHandoff.projectAcceptedAt } else { $null }
        $cloneStep = Invoke-CycleProjectRefresh -RepoRoot $RepoRoot -ProjectUrl $projUrl -SourceSelection $projectSourceSelection `
            -SelectionAcceptedAt $acceptedAt -SourceContext $sourceContext -InstalledProvenance $installedSources.project
        $projectSourceSelection = $cloneStep.SourceSelection
        $cloneRes = @{ success = $cloneStep.Ok; skipped = $cloneStep.Skipped; errorMessage = $cloneStep.ErrorMessage; revision = $cloneStep.Revision }
    }
    if (-not $cloneRes.success) {
        $cloneClass = if ($cloneStep -and $cloneStep.FailureClass) { [string]$cloneStep.FailureClass } else { 'bootstrap_sync' }
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_58ce825c6c8abbad' -Arguments @{ errorMessage = "$($cloneRes.errorMessage)" })
        # Bootstrap-stage failure -- no cycle folder yet, so the helper builds a
        # minimal payload from these scalars. The infra record above already wrote
        # the canonical 'bootstrap_sync' / 'hard'; pass the same so extensions
        # route on failureClass instead of free-text grep.
        Write-CycleInfraFailure -Stage 'ProjectClone' -FailureClass $cloneClass -GuestKey '(bootstrap)' -ErrorMessage $cloneRes.errorMessage -HostPlatform $HostPlatform
        # Route through the shared consecutive-failure notification gating (see
        # Invoke-RunnerBootstrapFailureGate). break + $OverallPassed=$false carry the
        # counters across the single-cycle respawn and exit non-zero into the outer
        # failure-pause (60-min cap, polled for new commits); like git-pull this is
        # not a code crash, so $ConsecutiveCrashes is left untouched.
        $OverallPassed = $false
        Sync-RunnerBootstrapGateCounter -State $gatingState -Failures $ConsecutiveFailures -Successes $ConsecutiveSuccesses -Armed $AlertArmed
        $bootstrapGate = $gatingState
        Invoke-RunnerBootstrapFailureGate -GatingState $bootstrapGate -Stage 'ProjectClone' `
            -ErrorMessage $cloneRes.errorMessage -GitCommit $GitCommit -FailureClass $cloneClass -HostPlatform $HostPlatform
        $ConsecutiveFailures  = $bootstrapGate.ConsecutiveFailures
        $ConsecutiveSuccesses = $bootstrapGate.ConsecutiveSuccesses
        $AlertArmed           = $bootstrapGate.AlertArmed
        break
    }

    # --- REGION: Capture project repo HEAD
    # Use the same project provenance as the orchestration and standalone
    # sequence owners. A skipped clone is the in-tree fallback and must not
    # publish the framework's HEAD as a separate project revision.
    $projectCommitReference = $null
    if ($cloneRes.success -and -not $cloneRes.skipped) {
        $projectCommitReference = Get-ProjectGitCommitReference -RepoRoot $RepoRoot -ProjectUrl $projUrl
    }
    $ProjectGitCommit = if ($projectCommitReference) { $projectCommitReference.sha } else { $null }
    $projLinkUrl = if ($projectCommitReference) { $projectCommitReference.repoUrl } else { $projUrl }

    # --- REGION: Unconditional working-tree-drift warning
    # /yuruna-archive.tar.gz and /yuruna-project-archive.tar.gz only ship
    # COMMITTED content (`git archive HEAD`). Surface uncommitted local
    # changes via Write-Warning -- bypasses logLevel -- so the operator
    # catches the divergence before a guest hits a "script not found"
    # trap caused by host code referencing a path that isn't yet in HEAD.
    Write-UncommittedChangesWarning -RepoRoot $RepoRoot -ProjectUrl $projUrl

    # --- REGION: Re-import modules
    # A mid-run `git pull` propagates code changes through this re-import.
    Update-CycleModuleImport -RepoRoot $RepoRoot -HostPlatform $HostPlatform -ModulesDir $ModulesDir

    # The launch-time gate cannot see a new or newly selected project's policy.
    # Admit the synchronized checkout before replacing the last completed cycle.
    Write-RunnerPhase -Phase 'config-gate'
    $storageGate = Invoke-ProjectStorageGate -RepoRoot $RepoRoot -HostPlatform $HostPlatform -Skip:([bool]$State.SkipPreCycleConfigCheck)
    foreach ($line in $storageGate.lines) { Write-Information $line -InformationAction Continue }
    if (-not $storageGate.skipped) {
        try {
            $null = Write-PreCycleConfigReport -RuntimeDir $env:YURUNA_RUNTIME_DIR -Gate $storageGate `
                -AttemptGeneration ([string]$env:YURUNA_CYCLE_GENERATION) -FrameworkCommitSha $GitCommit -PreservePrevious -Confirm:$false
        } catch {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.gate_evidence_save_failed' -Arguments @{ detail = [string]$_.Exception.Message })
        }
    }
    if (-not $storageGate.passed) {
        $OverallPassed = $false
        $configGateFailed = $true
        $script:CycleFinalized = $true
        break
    }
    Clear-RunnerPhase

    # --- REGION: Hypervisor control gate
    # A hypervisor whose control channel still answers state queries but no
    # longer acts on lifecycle verbs fails every VM start and stop at its
    # timeout, an hour into the cycle. One no-op verb probed here, with the
    # host driver just loaded, costs seconds and names the fault before
    # anything is built; a driver without the LifecycleProbe parameter passes
    # through (the macOS UTM driver implements it). Same exit shape as the
    # ProjectAccess refusal above.
    $controlGate = Test-RunnerHypervisorControlGate -HostPlatform $HostPlatform -Config $Config
    if (-not $controlGate.Ok) {
        Write-Warning $controlGate.Message
        $staleFailureRecord = if ($env:YURUNA_LOG_DIR) { Join-Path $env:YURUNA_LOG_DIR 'last_failure.json' } else { $null }
        if ($staleFailureRecord -and (Test-Path -LiteralPath $staleFailureRecord)) {
            Remove-Item -LiteralPath $staleFailureRecord -Force -ErrorAction SilentlyContinue
        }
        $OverallPassed = $false
        Write-CycleInfraFailure -Stage 'HypervisorControl' -FailureClass 'hypervisor_unresponsive' -HostPlatform $HostPlatform `
            -Severity 'hard' -GuestKey '(host)' -ErrorMessage $controlGate.Message
        Sync-RunnerBootstrapGateCounter -State $gatingState -Failures $ConsecutiveFailures -Successes $ConsecutiveSuccesses -Armed $AlertArmed
        $controlGateState = $gatingState
        Invoke-RunnerBootstrapFailureGate -GatingState $controlGateState -Stage 'HypervisorControl' `
            -ErrorMessage $controlGate.Message -GitCommit (Get-CurrentGitCommit -RepoRoot $RepoRoot) `
            -FailureClass 'hypervisor_unresponsive' -HostPlatform $HostPlatform
        $ConsecutiveFailures  = $controlGateState.ConsecutiveFailures
        $ConsecutiveSuccesses = $controlGateState.ConsecutiveSuccesses
        $AlertArmed           = $controlGateState.AlertArmed
        break
    }

    # A known-answer read through the enabled OCR engines, before any guest
    # depends on them: an engine that is installed but cannot read fails here,
    # as the host's instrumentation, instead of later as a guest's wait timeout.
    # Same exit shape as the control gate above.
    $ocrCheck = Test-OcrKnownAnswer
    if (-not $ocrCheck.Passed) {
        $ocrMessage = Format-YurunaOperatorMessage -Key 'runner.ocr_known_answer_failed' -Arguments @{ detail = [string]$ocrCheck.Detail }
        Write-Warning $ocrMessage
        $staleFailureRecord = if ($env:YURUNA_LOG_DIR) { Join-Path $env:YURUNA_LOG_DIR 'last_failure.json' } else { $null }
        if ($staleFailureRecord -and (Test-Path -LiteralPath $staleFailureRecord)) {
            Remove-Item -LiteralPath $staleFailureRecord -Force -ErrorAction SilentlyContinue
        }
        $OverallPassed = $false
        Write-CycleInfraFailure -Stage 'OcrKnownAnswer' -FailureClass 'instrumentation_failure' -HostPlatform $HostPlatform `
            -Severity 'hard' -GuestKey '(host)' -ErrorMessage $ocrMessage
        Sync-RunnerBootstrapGateCounter -State $gatingState -Failures $ConsecutiveFailures -Successes $ConsecutiveSuccesses -Armed $AlertArmed
        $ocrGateState = $gatingState
        Invoke-RunnerBootstrapFailureGate -GatingState $ocrGateState -Stage 'OcrKnownAnswer' `
            -ErrorMessage $ocrMessage -GitCommit (Get-CurrentGitCommit -RepoRoot $RepoRoot) `
            -FailureClass 'instrumentation_failure' -HostPlatform $HostPlatform
        $ConsecutiveFailures  = $ocrGateState.ConsecutiveFailures
        $ConsecutiveSuccesses = $ocrGateState.ConsecutiveSuccesses
        $AlertArmed           = $ocrGateState.AlertArmed
        break
    }
    if ($ocrCheck.Degraded) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.ocr_known_answer_degraded' -Arguments @{ detail = [string]$ocrCheck.Detail })
        if (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue) {
            Send-CycleEventSafely -EventRecord @{
                timestamp = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                event = 'ocr_known_answer_degraded'; failureClass = 'instrumentation_failure'; severity = 'soft'; detail = [string]$ocrCheck.Detail
            }
        }
    }

    # See https://yuruna.link/4213a0b3-00f4
    Reset-StatusDocumentForCycleStart -StatusFilePath $StatusFile -Confirm:$false

    # --- REGION: Re-read config (may have changed via git pull); sync against template
    $reconciliation = Update-CycleConfigFromTemplate -ConfigPath $ConfigPath -TemplatePath $TemplatePath -RepoRoot $RepoRoot -PreviousConfig $Config
    if ($reconciliation.Seeded) {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.config_reconciliation_seeded' -Arguments @{ path = $ConfigPath })
    }
    if ($reconciliation.Removed.Count -gt 0) {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_7fa12fa1ab73deb3' -Arguments @{
            backupPath = $reconciliation.PreviousPath
            list = $reconciliation.Removed -join ', '
        })
        $OverallPassed = $false
        break
    }
    $Config = $reconciliation.Content
    Sync-RunnerStepConfig -State $cfg -ConfigPath $ConfigPath

    # --- REGION: Start the host service
    # The launcher relaunches the server when the framework commit it was
    # started from differs from HEAD, or when it does not answer; config,
    # pages, logs and archives are read per request, so an unchanged commit
    # needs no relaunch.
    $null = Start-YurunaHostServiceIfEnabled -Config $Config -StartScript $startScript -NoHostService:$NoHostService

    # The configuration service is intentionally NOT ensured here: it is a
    # caching-proxy-service companion (owned by Start-CacheVM.ps1 on the caching-proxy-service
    # host), not a cycle worker concern. Coupling it to the test loop would
    # start it on plain runner hosts that never host a caching proxy, and would not
    # help a dedicated caching-proxy-service host that doesn't run the runner.

    # See https://yuruna.link/4213a0b3-00f5
    $script:CyclePlan = $null
    $plannerFatal     = $false
    $script:PoolCycle = $false
    try {
        # A pooled host has already had its repositories.frameworkUrl/projectUrl
        # redirected to the pool's repositories (the "Pooled repos override"
        # region earlier), so from here the cycle plan resolves from the assigned
        # project's own test.runner.yml exactly like an unpooled host -- there is
        # no separate pool cycle-plan. $script:PoolCycle only records that this is
        # a pooled run, which scopes the VM names to this host. A sequence typo
        # still throws PlannerFatal, so the catch's banner aborts the cycle.
        $poolManifest = if (Get-Command Read-YurunaPoolManifest -ErrorAction SilentlyContinue) { Read-YurunaPoolManifest } else { $null }
        $script:PoolCycle = ($poolManifest -is [System.Collections.IDictionary]) -and ($poolManifest['repositories'] -is [System.Collections.IDictionary])
        $script:CyclePlan = Resolve-CyclePlan -RepoRoot $RepoRoot -SequencesDir $SequencesDir -HostPlatform $HostPlatform
    } catch {
        # See https://yuruna.link/4213a0b3-00f6
        if (Test-SequencePlannerFailure -ErrorObject $_) {
            Write-Output ""
            Write-Output "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_c1fc37909bdb27d2')
            foreach ($line in (($_.Exception.Message -replace '^PlannerFatal:\s*','') -split "`n")) {
                Write-Output "  $line"
            }
            Write-Output "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
            $plannerFatal   = $true
            $OverallPassed  = $false
            $FailedGuest    = "(planner)"
            $FailedStep     = "Resolve-CyclePlan"
            $FailureMessage = $_.Exception.Message
            Write-CycleInfraFailure -Stage 'Resolve-CyclePlan' -FailureClass 'plan_invalid' -GuestKey '(planner)' -ErrorMessage $FailureMessage -HostPlatform $HostPlatform
        } else {
            # Read-SequenceFile gets the file, line and column from the YamlDotNet
            # exceptions. Do not add data/work/project/test/test.runner.yml to
            # this message. The failure can occur in any sequence that the planner
            # reads.
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_ace0695ad4b92c38' -Arguments @{ message = "$($_.Exception.Message)" })
        }
    }
    $guestSeqLists = Get-CycleGuestAndSequenceList -PlannerFatal $plannerFatal -CyclePlan $script:CyclePlan -Config $Config
    $GuestList    = $guestSeqLists.GuestList
    $SequenceList = $guestSeqLists.SequenceList
    $guestSetSource = $guestSeqLists.Source

    # --- REGION: Orchestration top-level (InvokeTestSequence playbook)
    # See https://yuruna.link/4213a0b3-00f7
    $isOrchestrationCycle = $false
    $orchestrationDoc     = $null
    $orchestrationName    = $null
    $orchestrationPath    = $null
    $orchestrations = @()
    if (-not $plannerFatal) {
        # Bare assignment, never @(Get-CycleOrchestrationList ...): the planner
        # returns its list through the ,@($list.ToArray()) array-preserving
        # idiom, which reaches the caller as a single already-wrapped object.
        # Re-collecting that with @(...) yields Count 1 for ANY true count --
        # 0, 1, or many alike -- which both fabricates an orchestration out of a
        # guest-only config (spurious orchestration-mix) and hides the
        # >1 case. Plain assignment preserves the real array (0/1/N).
        try { $orchestrations = Get-CycleOrchestrationList -RepoRoot $RepoRoot -SequencesDir $SequencesDir -HostPlatform $HostPlatform }
        catch { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_d552afeac836d6d7' -Arguments @{ message = "$($_.Exception.Message)" }) }
    }
    if ($orchestrations.Count -gt 0) {
        # Orchestration + per-guest sequences can't share one status cycle (each
        # wants to own the doc), and two orchestrations would each own their own
        # cycle -- neither composes into this cycle worker pass. Reject the
        # ambiguous configs loudly and run nothing rather than silently pick one;
        # the plan_invalid infra-failure funnels to the same fail path as a typo.
        if ($script:CyclePlan -and $script:CyclePlan.Count -gt 0) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_e597192263582942')
            $OverallPassed = $false; $FailedGuest = "(planner)"; $FailedStep = "orchestration-mix"
            $FailureMessage = "orchestration + guest sequences in one test.runner.yml"
            Write-CycleInfraFailure -Stage 'orchestration-mix' -FailureClass 'plan_invalid' -GuestKey '(planner)' -ErrorMessage $FailureMessage -HostPlatform $HostPlatform
            $plannerFatal = $true; $GuestList = @(); $SequenceList = @()
        } elseif ($orchestrations.Count -gt 1) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_9cf0f2a644414dd3' -Arguments @{ count = "$($orchestrations.Count)" })
            $OverallPassed = $false; $FailedGuest = "(planner)"; $FailedStep = "orchestration-multi"
            $FailureMessage = "multiple orchestration sequences in one test.runner.yml"
            Write-CycleInfraFailure -Stage 'orchestration-multi' -FailureClass 'plan_invalid' -GuestKey '(planner)' -ErrorMessage $FailureMessage -HostPlatform $HostPlatform
            $plannerFatal = $true; $GuestList = @(); $SequenceList = @()
        } else {
            $orchestrationName = [string]$orchestrations[0].name
            $orchestrationPath = [string]$orchestrations[0].path
            try {
                $orchestrationDoc = Read-SequenceFile -Path $orchestrationPath
                $isOrchestrationCycle = $true
            } catch {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_aded2543e167daec' -Arguments @{ orchestrationName = "$orchestrationName"; message = "$($_.Exception.Message)" })
                $OverallPassed = $false; $FailedGuest = "(orchestration)"; $FailedStep = $orchestrationName
                $FailureMessage = $_.Exception.Message
                Write-CycleInfraFailure -Stage 'orchestration-parse' -FailureClass 'plan_invalid' -GuestKey '(orchestration)' -ErrorMessage $FailureMessage -HostPlatform $HostPlatform
                $plannerFatal = $true
            }
            $GuestList = @(); $SequenceList = @()
        }
    }

    # Cascade the planner-effective username into Test.Ssh's Get-GuestSshUser
    # override registry so $vars-less SSH code paths target the cascaded account.
    Register-CycleGuestSshUserOverride -PlannerFatal $plannerFatal -CyclePlan $script:CyclePlan -GuestList $GuestList -ModulesDir $ModulesDir

    # --- REGION: Capability gate
    # Print the matrix once per cycle (helps postmortem readers in the
    # cycle log) and refuse the cycle when the plan references a host
    # I/O action no backend on this host has registered, or has a step
    # whose handler runs a host command this host does not have --
    # catching it here, at plan time, instead of as a silent
    # "Unknown host: ..." or a missing command that surfaces only at
    # runtime, deep inside a sequence step.
    if (-not $plannerFatal -and $script:CyclePlan -and $script:CyclePlan.Count -gt 0) {
        Write-HostCapabilityBanner
        $cap = Test-CyclePlanCapabilityFromPlan -Plan $script:CyclePlan -RepoRoot $RepoRoot -SequencesDir $SequencesDir -HostPlatform $HostPlatform
        if (-not $cap.supported) {
            Write-CapabilityGateFailureBanner -Cap $cap
            $GuestList      = @()
            $SequenceList   = @()
            $OverallPassed  = $false
            $FailedGuest    = "(capability gate)"
            $FailedStep     = "Test-CyclePlanCapability"
            $FailureMessage = Get-CapabilityGateFailureMessage -Cap $cap
            Write-CycleInfraFailure -Stage 'Test-CyclePlanCapability' -FailureClass 'plan_invalid' -GuestKey '(capability gate)' -ErrorMessage $FailureMessage -HostPlatform $HostPlatform
        }
        if ($cap.unknownActions.Count) {
            # Don't fail the cycle on an unknown verb -- the engine still
            # has its own switch which will throw at runtime, but surface
            # the typo early so the operator notices before the slow path.
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_c28bab36fb0db566' -Arguments @{ join = "$($cap.unknownActions -join ', ')" })
        }
    }
    $namingStrategy = Resolve-CycleVMNamingStrategy -Config $Config -PoolCycle $script:PoolCycle -HostID $global:__YurunaHostID
    $Prefix                 = $namingStrategy.Prefix
    $_sweepPrefixes         = $namingStrategy.SweepPrefixes
    $_poolHostID            = $namingStrategy.PoolHostId

    # Build VM name map via Get-TestVMName so any guestSequence key yields a
    # stable VM name -- no hard-coded per-guest lookup needed.
    $VMNames = New-CycleVMNameMap -GuestList $GuestList -Prefix $Prefix -HostID $_poolHostID

    # --- REGION: Derive step list from cycle plan and screenshot schedules
    $stepDerivation = Get-CycleStepNameList -GuestList $GuestList -CyclePlan $script:CyclePlan -ScreenshotsDir $ScreenshotsDir
    $StepNames      = $stepDerivation.StepNames
    $hasScreenshots = $stepDerivation.HasScreenshots
    $hasExtensions  = $stepDerivation.HasExtensions

    # Cycle-start reloadable knobs from the freshly-reconciled config, resolved
    # through the same tested rule set as the mid-cycle Sync-RunnerCycleConfig
    # refresh (Get-RunnerReloadableConfig): a 0/absent value falls back to the
    # default and CycleDelaySeconds honors the -CycleDelaySeconds override.
    $reloadable = Get-RunnerReloadableConfig -Config $Config -CycleDelaySecondsFallback $CycleDelaySeconds
    $CycleDelaySeconds           = $reloadable.CycleDelaySeconds
    $GetImageRefreshSeconds = $reloadable.GetImageRefreshSeconds
    $StopOnFailure        = $reloadable.StopOnFailure

    # --- REGION: Initialize status for this cycle
    # See https://yuruna.link/4213a0b3-00f8
    # Built for both cycle shapes: an orchestration cycle hands the list to the
    # orchestrator that initializes its status document, so its commits carry
    # the same source provenance as a guest cycle's.
    $GitCommitsList = New-CycleGitCommitList -GitCommit $GitCommit `
        -FrameworkUrl $Config.repositories.frameworkUrl `
        -ProjectGitCommit $ProjectGitCommit -ProjectUrl $projLinkUrl `
        -FrameworkSelection $(if ($sourceHandoff) { $sourceHandoff.framework } else { $null }) -ProjectSelection $projectSourceSelection -RepoRoot $RepoRoot
    if ($isOrchestrationCycle) {
        $CycleStartTimeUtc = ''
        $LogFile = ''
    } else {
        $CycleStartTimeUtc = Initialize-StatusDocument `
            -StatusFilePath $StatusFile `
            -HostPlatform       $HostPlatform `
            -Hostname       (hostname) `
            -GitCommit      $GitCommit `
            -RepoUrl        (ConvertTo-GitSourceSafeUrl $Config.repositories.frameworkUrl) `
            -GitCommits     $GitCommitsList `
            -GuestList      $GuestList `
            -Sequences      $SequenceList `
            -StepNames      $StepNames

        # --- REGION: Seed per-guest provenance
        Set-CycleGuestProvenance -GuestList $GuestList

        # --- REGION: Start log file (transcript captures all console output)
        # See https://yuruna.link/4213a0b3-00f9
        $LogFile = (Start-CycleLogFile -TestRoot $TestRoot -CycleStartTimeUtc $CycleStartTimeUtc -Hostname (hostname) -GitCommits $GitCommitsList).LogFile

        # --- REGION: Cycle-start host diagnostic + perf-log open
        Start-CycleHostDiagnostic -RepoRoot $RepoRoot -CycleStartTimeUtc $CycleStartTimeUtc -HostPlatform $HostPlatform `
            -Hostname (hostname) -GitCommit $GitCommit -ProjectGitCommit $ProjectGitCommit

        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_8e1fecaef8f3a24e' -Arguments @{ cycleStartTimeUtc = "$CycleStartTimeUtc" })
        # Commit line mirrors the dashboard's "Commit" meta-card: framework
        # SHA first, then the project SHA when repositories.projectUrl is set,
        # comma-space delimited (matching renderCommitLinks() in
        # status/yuruna.common.js). $ProjectGitCommit is $null when the in-tree
        # fallback path is in use; in that case we emit framework-only so
        # the log doesn't show a dangling ", --".
        $CommitLine = if ($ProjectGitCommit) { "$GitCommit, $ProjectGitCommit" } else { $GitCommit }
        Write-Output "Commit:   $CommitLine"
    }

    # --- REGION: Preflight guest-folder check
    # Every guestSequence key needs a framework/host/<short-host>/<guest>/ folder on this
    # host. No hard-coded allowlist -- this existence check IS the allowlist.
    # Missing folders fail the guest and skip it for the rest of the cycle;
    # stopOnFailure ends the cycle now.
    $FailedGuests = [System.Collections.Generic.HashSet[string]]::new()
    # The failure class of each guest that failed before the guest loop, for
    # the quarantine fold: those stages write no per-VM failure record, and
    # $FailedGuest names only the first failure of the cycle.
    $preLoopFailureClass = @{}
    foreach ($GuestKey in $GuestList) {
        if (Test-GuestFolder -RepoRoot $RepoRoot -HostPlatform $HostPlatform -GuestKey $GuestKey) { continue }
        $folder = Join-Path $RepoRoot (Join-Path (Get-HostDriverPath $HostPlatform) $GuestKey)
        $err = (Format-YurunaOperatorMessage -Key 'runner.guest_folder_missing' -Arguments @{ folder = $folder })
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_da25182366f2d511' -Arguments @{ guestKey = "$GuestKey"; err = "$err" })
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_6b4ee95576ee4d73' -Arguments @{ hostPlatform = "$(Get-HostDriverPath $HostPlatform)"; guestKey = "$GuestKey"; hostPlatform2 = "$HostPlatform" })
        Set-GuestStatus -GuestKey $GuestKey -Status "fail"
        # Attach the failure to the first step so the status UI shows it
        # on this guest's row (folder-check has no step of its own).
        if ($StepNames.Count -gt 0) {
            Set-StepStatus -GuestKey $GuestKey -StepName $StepNames[0] -Status "fail" -ErrorMessage $err
        }
        [void]$FailedGuests.Add($GuestKey)
        $OverallPassed = $false
        if (-not $FailedGuest) { $FailedGuest = $GuestKey; $FailedStep = "folder-check"; $FailureMessage = $err }
        $preLoopFailureClass[$GuestKey] = 'plan_invalid'
        Write-CycleInfraFailure -Stage 'folder-check' -FailureClass 'plan_invalid' -GuestKey $GuestKey -ErrorMessage $err -HostPlatform $HostPlatform
        if ($StopOnFailure) { break }
    }

    if ($StopOnFailure -and -not $OverallPassed) {
        Complete-Run -OverallStatus "fail" -MaxHistoryRuns (Get-RunnerHistoryLimit -Config $Config)
        $earlyAbortReason = if ($FailedGuest -and $FailedStep) { "$FailedGuest / $FailedStep" } else { 'stopOnFailure tripped' }
        Save-CycleHostSample
        Stop-LogFile -Outcome 'fail' -Reason $earlyAbortReason
        break
    }

    # A guest the quarantine gate will skip this cycle fetches no image. Its
    # Save-YurunaVMImage failure (a manual image nobody has placed, say) would
    # otherwise fail the cycle that the skip is meant to end degraded. The
    # preview spends no skip budget, so the gate in the guest loop still makes
    # and records the decision; a guest the gate releases is not in this set
    # and fetches its image before the loop as usual.
    $quarantineSkipGuests = [System.Collections.Generic.HashSet[string]]::new()
    if ($cfg.GuestQuarantineEnabled -and (Get-Command Test-GuestQuarantineSkip -ErrorAction SilentlyContinue)) {
        foreach ($GuestKey in $GuestList) {
            if (Test-GuestQuarantineSkip -RuntimeDir $env:YURUNA_RUNTIME_DIR -GuestKey $GuestKey `
                    -GitCommit $GitCommit -ProjectGitCommit $ProjectGitCommit) {
                [void]$quarantineSkipGuests.Add($GuestKey)
            }
        }
    }

    $lastGetImage = Get-LastImageRefreshTime -StatusFilePath $StatusFile
    $needGetImage = (-not $lastGetImage) -or ((Get-Date).ToUniversalTime() - [datetime]$lastGetImage).TotalSeconds -ge $GetImageRefreshSeconds
    if ($needGetImage) {
        Write-Output ""
        Write-Output "--- Save-YurunaVMImage (${GetImageRefreshSeconds}s refresh) ---"
        foreach ($GuestKey in $GuestList) {
            if ($FailedGuests.Contains($GuestKey) -or $quarantineSkipGuests.Contains($GuestKey)) { continue }
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_1f01a0e682e4deda' -Arguments @{ guestKey = "$GuestKey" })
            $r = Save-YurunaVMImage -GuestKey $GuestKey -RepoRoot $RepoRoot -Force -Confirm:$false
            if (-not $r.success) {
                # Refresh failed (network blip, mirror 5xx, partial transfer,
                # ...). If the cached image from a prior successful run is
                # still on disk, the baseline can still be retried; only
                # skip the guest when there is genuinely nothing to install
                # from. The next refresh window (or a manual rerun) gets
                # another shot at the upstream fetch.
                $cachedPath = Get-YurunaVMImagePath -GuestKey $GuestKey
                $haveCached = $cachedPath -and (Test-Path $cachedPath)
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_1727c6459ac9c606' -Arguments @{ guestKey = "$GuestKey"; errorMessage = "$($r.errorMessage)" })
                if ($haveCached) {
                    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_23f66d6a6d12417d' -Arguments @{ cachedPath = "$cachedPath" })
                    continue
                }
                Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_229f581dd7c7aad2' -Arguments @{ directory = "$env:YURUNA_LOG_DIR" })
                [void]$FailedGuests.Add($GuestKey)
                $OverallPassed = $false
                if (-not $FailedGuest) { $FailedGuest = $GuestKey; $FailedStep = "GetImage"; $FailureMessage = $r.errorMessage }
                $preLoopFailureClass[$GuestKey] = if ($r.failureClass) { [string]$r.failureClass } else { 'network_timeout' }
                Set-GuestStatus -GuestKey $GuestKey -Status 'fail'
                Write-CycleInfraFailure -Stage 'GetImage' -FailureClass $preLoopFailureClass[$GuestKey] -GuestKey $GuestKey -ErrorMessage $r.errorMessage -HostPlatform $HostPlatform
                if ($StopOnFailure) { break }
                continue
            }
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_699f8a383c898f6c' -Arguments @{ guestKey = "$GuestKey" })
        }
        # Stamp only when there was something to fetch. A cycle with no guests in
        # its plan (an orchestration top-level owns the whole cycle and carries an
        # empty guest list) downloads nothing, so stamping here would open a fresh
        # refresh window for images this host never actually refreshed; nor does
        # a cycle whose every guest the quarantine skips. A skipped guest does
        # not hold the stamp back for the others: in the cycle the gate releases
        # it, the existence check fetches its image when missing, and a cached
        # one is refreshed in the next window.
        if ($OverallPassed -and $GuestList.Count -gt $quarantineSkipGuests.Count) {
            Set-LastImageRefreshTime
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_40cead215101a809')
        }
    } else {
        # Timer not expired, but verify each image exists. Re-download
        # any missing (manually deleted, first run after clean).
        $missingAny = $false
        foreach ($GuestKey in $GuestList) {
            if ($FailedGuests.Contains($GuestKey) -or $quarantineSkipGuests.Contains($GuestKey)) { continue }
            $imagePath = Get-YurunaVMImagePath -GuestKey $GuestKey
            if (-not $imagePath -or -not (Test-Path $imagePath)) {
                $label = $imagePath ?? "$HostPlatform/$GuestKey"
                Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_f0a35a4d3852e7fa' -Arguments @{ label = "$label" })
                $r = Save-YurunaVMImage -GuestKey $GuestKey -RepoRoot $RepoRoot -Force -Confirm:$false
                if (-not $r.success) {
                    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_1727c6459ac9c606' -Arguments @{ guestKey = "$GuestKey"; errorMessage = "$($r.errorMessage)" })
                    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_229f581dd7c7aad2' -Arguments @{ directory = "$env:YURUNA_LOG_DIR" })
                    [void]$FailedGuests.Add($GuestKey)
                    $OverallPassed = $false
                    if (-not $FailedGuest) { $FailedGuest = $GuestKey; $FailedStep = "GetImage"; $FailureMessage = $r.errorMessage }
                    $preLoopFailureClass[$GuestKey] = if ($r.failureClass) { [string]$r.failureClass } else { 'network_timeout' }
                    Set-GuestStatus -GuestKey $GuestKey -Status 'fail'
                    Write-CycleInfraFailure -Stage 'GetImage' -FailureClass $preLoopFailureClass[$GuestKey] -GuestKey $GuestKey -ErrorMessage $r.errorMessage -HostPlatform $HostPlatform
                    $missingAny = $true
                    if ($StopOnFailure) { break }
                    continue
                }
                Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_feb84591935e8ace' -Arguments @{ guestKey = "$GuestKey" })
            }
        }
        if (-not $missingAny) {
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_e67a1972f8865190' -Arguments @{ lastGetImage = "$lastGetImage" })
        }
    }

    # Emitted here rather than at plan resolution: the cycle transcript does not
    # exist until Start-LogFile runs, and by now $GuestList has survived every
    # gate that can empty it, so what this prints is what the guest loop uses.
    Write-CycleConfigLog -ConfigPath $ConfigPath -GuestList $GuestList `
        -SequenceList $SequenceList -GuestSetSource $guestSetSource

    # --- REGION: Abort cycle early if a pre-pipeline step failed under stopOnFailure
    if ($StopOnFailure -and -not $OverallPassed) {
        Complete-Run -OverallStatus "fail" -MaxHistoryRuns (Get-RunnerHistoryLimit -Config $Config)
        $prePipelineReason = if ($FailedGuest -and $FailedStep) { "$FailedGuest / $FailedStep (pre-pipeline)" } else { 'stopOnFailure tripped pre-pipeline' }
        Save-CycleHostSample
        Stop-LogFile -Outcome 'fail' -Reason $prePipelineReason
        break
    }

    # Last runner gate before the first VM mutation of the cycle. The cycle
    # log is already open here, so it is closed the way any other pre-sweep
    # abort closes it. A held cycle is neither a pass nor a failure, so its
    # status and history row read 'skipped': the dashboard already knows the
    # word, and the fleet counters tally only pass and fail. OverallPassed
    # stays true so nothing downstream counts it either.
    if (-not (Test-YurunaRunnerCycleGate -Site 'cycle-start-sweep')) {
        $gateHeld = $true
        Complete-Run -OverallStatus "skipped" -MaxHistoryRuns (Get-RunnerHistoryLimit -Config $Config)
        Save-CycleHostSample
        Stop-LogFile -Outcome 'aborted' -Reason 'runner gate held'
        $script:CycleFinalized = $true
        break
    }

    # --- REGION: Cycle-start VM sweep
    Remove-CycleStartOrphanVM -TestRoot $TestRoot -Prefix $_sweepPrefixes

    # See https://yuruna.link/4213a0b3-00fa
    [void](Initialize-YurunaHost -RepoRoot $RepoRoot -HostPlatform $HostPlatform)

    # --- REGION: Test each guest sequentially: cleanup -> create -> start -> verify -> screenshots -> pool test -> stop
    # One guest at a time, so failures don't leave other VMs active.
    foreach ($GuestKey in $GuestList) {
        # Circuit breaker: a guest quarantined by earlier same-class failures is
        # skipped (up to SkipCycles cycles or until a framework/project commit
        # changes) so it stops burning a full provision+deploy every cycle. The
        # gate persists its own skip-budget decrement / release; the loud
        # dashboard flag keeps the skipped guest visible, not silently passing.
        # A guest the cycle already left out of Save-YurunaVMImage still meets the gate
        # when a reload turned the quarantine off since: provisioning it would
        # start from an image this cycle never fetched.
        if (($cfg.GuestQuarantineEnabled -or $quarantineSkipGuests.Contains($GuestKey)) -and (Get-Command Invoke-GuestQuarantineGate -ErrorAction SilentlyContinue)) {
            $qGate = Invoke-GuestQuarantineGate -RuntimeDir $env:YURUNA_RUNTIME_DIR -GuestKey $GuestKey `
                -GitCommit $GitCommit -ProjectGitCommit $ProjectGitCommit
            if ($qGate.Skip) {
                Write-Output ""
                Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_709a778095714d42' -Arguments @{ guestKey = "$GuestKey" })
                Set-GuestStatus     -GuestKey $GuestKey -Status 'skipped'
                Set-GuestQuarantine -GuestKey $GuestKey -Quarantined $true -UntilCommit $GitCommit
                $skippedGuests.Add([string]$GuestKey)
                continue
            }
        }
        $guestIterState = @{
            OverallPassed  = $OverallPassed
            FailedGuest    = $FailedGuest
            FailedStep     = $FailedStep
            FailureMessage = $FailureMessage
            Control        = 'proceed'
            # Rebuilds this guest may still ask for: one per guest per cycle.
            # A restore can also use this limit if the baseline is expired.
            RebuildsLeft   = 1
        }
        # A boot failure or an expired snapshot can cause one rebuild.
        # Each guest has one quarantine check and one result in each cycle.
        do {
            try {
                Invoke-GuestProvisionIteration -GuestKey $GuestKey -IterState $guestIterState `
                    -VMNames $VMNames -RepoRoot $RepoRoot -HostPlatform $HostPlatform -ModulesDir $ModulesDir `
                    -LogFile $LogFile -SequencesDir $SequencesDir -ScreenshotsDir $ScreenshotsDir `
                    -hasScreenshots $hasScreenshots -hasExtensions $hasExtensions `
                    -cachingProxyUrl $cachingProxyUrl -cfg $cfg -ConfigPath $ConfigPath `
                    -FailedGuests $FailedGuests -ShutdownState $ShutdownState
            } catch {
                # A restart can stop the workload after the VM name changes.
                $savedVM = $guestIterState.ManagedSnapshotId
                if ($savedVM -and $savedVM -ne $script:DiagnosticPreservedVMName) {
                    try { Stop-YurunaVM -VMName $savedVM -Force -Confirm:$false | Out-Null }
                    catch { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_ef115e3df621bb89' -Arguments @{ otherVM = $savedVM; message = "$($_.Exception.Message)" }) }
                }
                throw
            } finally {
                # Removal usually stops the capture. A saved VM can have data for 2 names.
                if ($guestIterState.ManagedSnapshotId -and $guestIterState.ManagedSnapshotId -ne $script:DiagnosticPreservedVMName) {
                    foreach ($captureVM in @($guestIterState.BuildVMName, $guestIterState.ManagedSnapshotId)) {
                        if ($captureVM) {
                            if (Get-Command Stop-VMSerialCapture -ErrorAction SilentlyContinue) { [void](Stop-VMSerialCapture -VMName $captureVM) }
                            if (Get-Command Stop-VMDhcpCapture -ErrorAction SilentlyContinue) { [void](Stop-VMDhcpCapture -VMName $captureVM) }
                        }
                    }
                }
                if ($guestIterState.Control -eq 'rebuild') {
                    $guestIterState.ManagedSnapshotId = $null
                    $guestIterState.BuildVMName = $null
                }
                # Carry cycle state back to caller scope on EVERY path (normal return AND a
                # mid-iteration throw): the four failure fields from $guestIterState, and the
                # config mirrors re-read from the shared reload bag $cfg (mutated in place by
                # the per-step Sync inside the iteration). Complete-CycleRun and the outer
                # catch read these caller-local values.
                $OverallPassed = $guestIterState.OverallPassed
                $FailedGuest = $guestIterState.FailedGuest
                $FailedStep = $guestIterState.FailedStep
                $FailureMessage = $guestIterState.FailureMessage
                $Config = $cfg.Config; $StopOnFailure = $cfg.StopOnFailure; $GetImageRefreshSeconds = $cfg.GetImageRefreshSeconds; $CycleDelaySeconds = $cfg.CycleDelaySeconds
            }
        } while ($guestIterState.Control -eq 'rebuild')
        # Fold this guest's outcome into the quarantine circuit breaker. A failed
        # guest sets $guestIterState.FailedGuest to its own key (a pass leaves it
        # unchanged and keys are unique this cycle, so equality is a reliable
        # "this guest failed" signal); 'proceed' with no failure is a clean pass
        # that clears any streak. A quarantine-skipped guest already `continue`d
        # above and never reaches here. A guest that failed before the loop counts
        # with the class its stage recorded, also when an earlier guest's failure
        # holds $FailedGuest.
        if ($cfg.GuestQuarantineEnabled -and (Get-Command Register-GuestQuarantineOutcome -ErrorAction SilentlyContinue)) {
            if ($preLoopFailureClass.ContainsKey($GuestKey) -or $guestIterState.FailedGuest -eq $GuestKey) {
                $qClass = 'unknown'
                if ($preLoopFailureClass.ContainsKey($GuestKey)) {
                    $qClass = [string]$preLoopFailureClass[$GuestKey]
                } elseif (Get-Command Get-FailureEventData -ErrorAction SilentlyContinue) {
                    try {
                        # -VMName reads this guest's OWN copy of the record and
                        # refuses a shared copy naming another guest: a streak is
                        # per-guest, so a guest that produced no record of its own
                        # must accumulate 'unknown' rather than inherit the class
                        # of whichever guest failed before it this cycle.
                        $qfe = Get-FailureEventData -HostPlatform $HostPlatform -Hostname (hostname) -GuestKey $GuestKey `
                            -VMName ([string]$VMNames[$GuestKey]) `
                            -StepName ([string]$guestIterState.FailedStep) -ErrorMessage ([string]$guestIterState.FailureMessage)
                        if ($qfe -and $qfe.failureClass) { $qClass = [string]$qfe.failureClass }
                    } catch { $null = $_ }
                }
                # Secondary to the reclassification already landed on the record
                # itself: a path that produced no record at all (or one written
                # before the host verdict was known) must still not accumulate a
                # per-guest quarantine streak for a fault that belongs to the host.
                $qClass = Resolve-HostNetworkFailureClass -FailureClass $qClass -GuestKey $GuestKey
                $qOut = Register-GuestQuarantineOutcome -RuntimeDir $env:YURUNA_RUNTIME_DIR -GuestKey $GuestKey -Outcome 'fail' `
                    -FailureClass $qClass -VMName ([string]$VMNames[$GuestKey]) -GitCommit $GitCommit -ProjectGitCommit $ProjectGitCommit `
                    -HostPlatform $HostPlatform -FailuresToQuarantine ([int]$cfg.GuestQuarantineFailures) -SkipCycles ([int]$cfg.GuestQuarantineSkipCycles)
                if ($qOut.NewlyQuarantined) {
                    Set-GuestQuarantine -GuestKey $GuestKey -Quarantined $true -UntilCommit $GitCommit
                    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_6106ba3dda5653cd' -Arguments @{ guestKey = "$GuestKey"; consecutiveFailures = "$($qOut.ConsecutiveFailures)"; failureClass = "$($qOut.FailureClass)"; guestQuarantineSkipCycles = "$($cfg.GuestQuarantineSkipCycles)" })
                }
            } elseif ($guestIterState.Control -eq 'proceed') {
                [void](Register-GuestQuarantineOutcome -RuntimeDir $env:YURUNA_RUNTIME_DIR -GuestKey $GuestKey -Outcome 'pass')
            }
        }
        if ($guestIterState.Control -eq 'break') { break }
        if ($guestIterState.Control -eq 'continue') { continue }
    }

    # --- REGION: Remediation decision
    # Decide before the transcript closes, even when alerts are suppressed.
    # Orchestration makes the same decision in -BeforeSeal.
    $cycleFailureEventData = $null
    if (-not $isOrchestrationCycle -and -not $OverallPassed -and $FailedGuest) {
        $cycleFailureEventData = Get-FailureEventData `
            -HostPlatform      $HostPlatform `
            -Hostname      (hostname) `
            -GuestKey      $FailedGuest `
            -StepName      $FailedStep `
            -ErrorMessage  $FailureMessage `
            -CycleStartTimeUtc       $CycleStartTimeUtc `
            -GitCommit     $GitCommit `
            -ProjectCommit $ProjectGitCommit
        # See https://yuruna.link/4213a0b3-00fc
        if (Get-Command Invoke-Remediation -ErrorAction SilentlyContinue) {
            $remediation = Invoke-Remediation -FailureRecord $cycleFailureEventData
            if ($remediation) { Write-Output "  Remediation: $($remediation.Recommendation) -- $($remediation.Rationale)" }
        }
    }

    # --- REGION: Finalize cycle
    if ($isOrchestrationCycle) {
        # Delegate the whole cycle to the orchestration runner: it owns Reset/
        # Initialize/Start-Log, walks the InvokeTestSequence steps (one dashboard
        # row per inner sequence), and Completes + seals the transcript itself --
        # the same path a standalone `Debug-TestSequence <orch>` takes. So we do NOT
        # call Complete-CycleRun here; we only map its exit code to the cycle
        # result the gating/notification tail below reads. -CaptureHostDiagnostic
        # takes the cycle-start host diagnostic Start-CycleHostDiagnostic takes for
        # every other runner cycle; a standalone run takes none.
        Write-Output ""
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_d6d232856028e02f' -Arguments @{ orchestrationName = "$orchestrationName" })
        $orchestrationDecision = @{ EventData = $null }
        $decideBeforeSeal = {
            param($Status, $Reason)
            $null = $Reason
            if ($Status -cne 'fail') { return }
            $orchestrationDecision.EventData = Get-FailureEventData `
                -HostPlatform      $HostPlatform `
                -Hostname      (hostname) `
                -GuestKey      '(orchestration)' `
                -StepName      $orchestrationName `
                -ErrorMessage  "orchestration '$orchestrationName' reported one or more failures" `
                -CycleStartTimeUtc       $CycleStartTimeUtc `
                -GitCommit     $GitCommit `
                -ProjectCommit $ProjectGitCommit
            # See https://yuruna.link/4213a0b3-00fc
            if (Get-Command Invoke-Remediation -ErrorAction SilentlyContinue) {
                $remediation = Invoke-Remediation -FailureRecord $orchestrationDecision.EventData
                if ($remediation) { Write-Output "  Remediation: $($remediation.Recommendation) -- $($remediation.Rationale)" }
            }
        }
        $orchRc = Invoke-OrchestrationSequence `
            -Sequence $orchestrationDoc -SequencePath $orchestrationPath `
            -RepoRoot $RepoRoot -SequencesDir $SequencesDir -TestRoot $TestRoot `
            -HostPlatform $HostPlatform -Config $Config -BeforeSeal $decideBeforeSeal -CaptureHostDiagnostic `
            -GitCommits $GitCommitsList
        # The alert below ships this payload rather than deciding a second time.
        if ($orchestrationDecision.EventData) { $cycleFailureEventData = $orchestrationDecision.EventData }
        $OverallPassed = ($orchRc -eq 0)
        if (-not $OverallPassed -and -not $FailedGuest) {
            $FailedGuest    = "(orchestration)"
            $FailedStep     = $orchestrationName
            $FailureMessage = "orchestration '$orchestrationName' reported one or more failures"
        }
        $FinalStatus = if ($OverallPassed) { 'pass' } else { 'fail' }
    } else {
        $FinalStatus = Complete-CycleRun -OverallPassed $OverallPassed -Config $Config -FailedGuest $FailedGuest -FailedStep $FailedStep -HostPlatform $HostPlatform `
            -QuarantinedGuestCount $skippedGuests.Count
    }
    $script:CycleFinalized = $true

    Write-InnerLog "[cycle $CycleCount] finalized status=$FinalStatus; entering cycle-end accounting"
    Write-Output ""
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_9bc0ca0cc8ac34fe' -Arguments @{ cycleCount = "$CycleCount"; finalStatus = "$FinalStatus" })

    # Complete-CycleRun fails a pass whose guests left unbounded address
    # footprints, and records it under the guest-addressing name it gives the
    # infra failure.
    if ($OverallPassed -and $FinalStatus -cne 'pass' -and -not $FailedGuest) {
        $FailedGuest = '(guest addressing)'
        $FailedStep  = 'guest-address-bound'
    }
    $verdict = Resolve-CycleVerdict -FinalStatus $FinalStatus -SkippedGuestCount $skippedGuests.Count `
        -ConsecutiveCrashes $ConsecutiveCrashes -ConsecutiveFailures $ConsecutiveFailures `
        -ConsecutiveSuccesses $ConsecutiveSuccesses -AlertArmed $AlertArmed -SuccessesBeforeRearm $SuccessesBeforeRearm
    $OverallPassed = $verdict.Verdict -cne 'failed'
    $cycleDegraded = $verdict.Verdict -ceq 'degraded'
    if ($OverallPassed) {
        $ConsecutiveCrashes   = $verdict.ConsecutiveCrashes
        $ConsecutiveFailures  = $verdict.ConsecutiveFailures
        $ConsecutiveSuccesses = $verdict.ConsecutiveSuccesses
        $AlertArmed           = $verdict.AlertArmed
        if ($verdict.Rearmed) {
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_8c308c4766c63a88' -Arguments @{ consecutiveSuccesses = "$ConsecutiveSuccesses" })
        }
        if ($cycleDegraded) {
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.cycle_degraded' -Arguments @{
                cycleCount = "$CycleCount"; skipped = "$($skippedGuests.Count)"; planned = "$(@($GuestList).Count)"; guests = ($skippedGuests -join ', ') })
        }
    }

    if (-not $OverallPassed) {
        $ConsecutiveSuccesses = 0
        $ConsecutiveFailures++
        # A guest-failure cycle still reached finalization -- the engine ran
        # end-to-end without an unhandled crash (a crash is caught below and
        # never reaches here) -- so it breaks the consecutive-crash streak just
        # like a pass does. Only a crash without completion keeps the count
        # climbing toward the MaxConsecutiveCrashes abort, which exists to stop a
        # tight crash loop making no forward progress.
        $ConsecutiveCrashes = 0
        # Final reload so an edit made during the last step's cleanup
        # affects the cycle-end abort decision (matches per-step semantics).
        Sync-RunnerStepConfig -State $cfg -ConfigPath $ConfigPath
        $Config = $cfg.Config; $StopOnFailure = $cfg.StopOnFailure; $GetImageRefreshSeconds = $cfg.GetImageRefreshSeconds; $CycleDelaySeconds = $cfg.CycleDelaySeconds
        if ($StopOnFailure) {
            break
        }
        if ($FailedGuest) {
            Write-Output ""
            Write-Output "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_3387f09b836c51cc' -Arguments @{ cycleCount = "$CycleCount" })
            Write-Output "  Guest:   $FailedGuest"
            Write-Output "  Step:    $FailedStep"
            Write-Output "  Error:   $FailureMessage"
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_71ba518dfaab6431' -Arguments @{ consecutiveFailures = "$ConsecutiveFailures"; failuresBeforeAlert = "$FailuresBeforeAlert"; suppressed = "$(if ($AlertArmed) {'(armed)'} else {'(suppressed)'})" })
            Write-Output "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"

            if ($AlertArmed -and $ConsecutiveFailures -ge $FailuresBeforeAlert) {
                # See https://yuruna.link/4213a0b3-00fb
                $inCycleEventData = $cycleFailureEventData
                if (-not $inCycleEventData) {
                    $inCycleEventData = Get-FailureEventData `
                        -HostPlatform      $HostPlatform `
                        -Hostname      (hostname) `
                        -GuestKey      $FailedGuest `
                        -StepName      $FailedStep `
                        -ErrorMessage  $FailureMessage `
                        -CycleStartTimeUtc       $CycleStartTimeUtc `
                        -GitCommit     $GitCommit `
                        -ProjectCommit $ProjectGitCommit
                    # See https://yuruna.link/4213a0b3-00fc
                    if (Get-Command Invoke-Remediation -ErrorAction SilentlyContinue) {
                        $remediation = Invoke-Remediation -FailureRecord $inCycleEventData
                        if ($remediation) { Write-Output "  Remediation: $($remediation.Recommendation) -- $($remediation.Rationale)" }
                    }
                }
                # Payload was built and remediated on above; pass it
                # prebuilt so the helper ships the exact same hashtable
                # (no second Get-FailureEventData, no remediation reorder).
                Send-CycleFailureNotification `
                    -HostPlatform      $HostPlatform `
                    -SubjectSuffix "$FailedGuest / $FailedStep" `
                    -GuestKey      $FailedGuest `
                    -StepName      $FailedStep `
                    -ErrorMessage  $FailureMessage `
                    -CycleStartTimeUtc       $CycleStartTimeUtc `
                    -GitCommit     $GitCommit `
                    -EventData     $inCycleEventData
                $AlertArmed           = $false
                $ConsecutiveSuccesses = 0
                Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_14c473e2b8984580' -Arguments @{ successesBeforeRearm = "$SuccessesBeforeRearm" })
            }
        }
    }

    if ($Warnings.Count -gt 0) {
        Write-Output ""
        Write-Output "--- Warnings ---"
        foreach ($w in $Warnings) {
            Write-Warning "  $w"
        }
    }

  } catch {
    # --- REGION: Cycle-restart abort (expected)
    # See https://yuruna.link/4213a0b3-00fd
    $finalizationException = $_.Exception
    while ($finalizationException) {
        if ($finalizationException.Data['YurunaCycleFinalized']) { $script:CycleFinalized = $true; break }
        $finalizationException = $finalizationException.InnerException
    }
    if ($_.Exception.Message -like 'YurunaCycleRestart:*') {
        Write-Output ""
        Write-Output "========"
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_8853dbfde9396bca' -Arguments @{ cycleCount = "$CycleCount" })
        Write-Output "  $($_.Exception.Message)"
        Write-Output "========"
        if ($script:ActiveVMName -and $script:ActiveVMName -ne $script:DiagnosticPreservedVMName -and
            -not (Get-DiagnosticVMPreservation)) {
            try {
                Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_ce85196d8015fec4' -Arguments @{ activeVMName = "$($script:ActiveVMName)" })
                Remove-GuestVMQuietly -VMName $script:ActiveVMName -BestEffort
            } catch { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_084f13041dbb8aec' -Arguments @{ value = "$_" }) }
            $script:ActiveVMName = $null
        }
        if (-not $script:CycleFinalized) {
            try {
                Complete-Run -OverallStatus "fail" -MaxHistoryRuns (Get-RunnerHistoryLimit -Config $Config) -ErrorAction SilentlyContinue
                Save-CycleHostSample
                Stop-LogFile -Outcome 'aborted' -Reason 'cycle-restart marker consumed mid-cycle' -ErrorAction SilentlyContinue
            } catch { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_0701b2318dd0c5cc' -Arguments @{ value = "$_" }) }
            $script:CycleFinalized = $true
        }
        $OverallPassed = $false
        # Fall through past the "UNHANDLED ERROR" block via a
        # script-scope marker; the outer-most `if`/`else` below routes the
        # control flow without duplicating that block here.
        $script:CycleRestartHandled = $true
    } else {
        $script:CycleRestartHandled = $false
    }
    if (-not $script:CycleRestartHandled) {
    # --- REGION: Unhandled exception in cycle -- emergency cleanup
    $OverallPassed = $false
    $ConsecutiveCrashes++
    # Bootstrap failures can precede the cycle transcript; retain their origin
    # in the served runtime log without persisting credentials from an exception.
    $crashDetail = ConvertTo-RecoverySafeText -Text "$($_.Exception.Message); stack: $($_.ScriptStackTrace)" -MaxLength 4000
    Write-InnerLog "[cycle $CycleCount] unhandled error: $crashDetail"
    Write-Output ""
    Write-Output "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_922e4c17711e9b26' -Arguments @{ cycleCount = "$CycleCount" })
    Write-Output "  $_"
    # Print the error origin. Otherwise the operator sees only the message
    # (e.g. "Cannot convert value ' Install ' to 'System.Int32'") and has
    # to grep ten modules to guess the source. PositionMessage gives
    # file:line of the throwing statement; ScriptStackTrace gives the
    # call chain -- together they pin the source on a single re-run.
    if ($_.InvocationInfo -and $_.InvocationInfo.PositionMessage) {
        Write-Output "  Origin:"
        foreach ($line in ($_.InvocationInfo.PositionMessage -split "`n")) {
            Write-Output "    $line"
        }
    }
    if ($_.ScriptStackTrace) {
        Write-Output "  Stack:"
        foreach ($line in ($_.ScriptStackTrace -split "`n")) {
            Write-Output "    $line"
        }
    }
    Write-Output "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"

    if ($script:ActiveVMName -and $script:ActiveVMName -ne $script:DiagnosticPreservedVMName -and
        -not (Get-DiagnosticVMPreservation)) {
        try {
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_afaf6ea527ec2849' -Arguments @{ activeVMName = "$($script:ActiveVMName)" })
            Remove-GuestVMQuietly -VMName $script:ActiveVMName -BestEffort
        } catch { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_9a3220c6e73266d8' -Arguments @{ value = "$_" }) }
        $script:ActiveVMName = $null
    }

    if (-not $script:CycleFinalized) {
        try {
            Complete-Run -OverallStatus "fail" -MaxHistoryRuns (Get-RunnerHistoryLimit -Config $Config) -ErrorAction SilentlyContinue
            $emergencyReason = if ($_) { "engine crash: $($_.Exception.Message)" } else { 'engine crash (no exception object)' }
            Save-CycleHostSample
            Stop-LogFile -Outcome 'fail' -Reason $emergencyReason -QuarantinedGuestCount $skippedGuests.Count -ErrorAction SilentlyContinue
        } catch { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_ff5eb5c0bc8d9c68' -Arguments @{ value = "$_" }) }
        $script:CycleFinalized = $true
    }

    if ($ConsecutiveCrashes -ge $MaxConsecutiveCrashes) {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_60bc379ff0769edd' -Arguments @{ consecutiveCrashes = "$ConsecutiveCrashes" })
        $OverallPassed = $false
        break
    }
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_5ced5e66a6f6c7e0' -Arguments @{ consecutiveCrashes = "$ConsecutiveCrashes"; maxConsecutiveCrashes = "$MaxConsecutiveCrashes" })

    # See https://yuruna.link/4213a0b3-00fe
    if (Get-Command Get-YurunaRetryBackoffSeconds -ErrorAction SilentlyContinue) {
        $autoRetryBase = 30 * [Math]::Pow(2, [Math]::Max(0, $ConsecutiveCrashes - 1))
        $autoRetryBase = [int][Math]::Min($autoRetryBase, 300)
        $backoffSeconds = Get-YurunaRetryBackoffSeconds -BaseDelaySeconds $autoRetryBase -MaxDelaySeconds 300 -JitterFraction 0.25
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_4dfa05bd02a0171f' -Arguments @{ backoffSeconds = "${backoffSeconds}"; consecutiveCrashes = "$ConsecutiveCrashes" })
        $backoffDeadline = [DateTime]::UtcNow.AddSeconds($backoffSeconds)
        while ([DateTime]::UtcNow -lt $backoffDeadline -and -not (Test-CycleShutdownRequested -ShutdownState $ShutdownState)) {
            Write-RunnerStepHeartbeat -Path $StepHeartbeatFile
            Start-Sleep -Seconds 1
        }
    }
    }  # end if (-not $script:CycleRestartHandled)
  }

    Write-InnerLog "[cycle $CycleCount] cycle-end accounting complete; entering teardown"
    $cleanup = @{ Verified = $false }
    if ($_sweepPrefixes -and -not $script:DiagnosticPreservedVMName -and -not (Get-DiagnosticVMPreservation)) {
        Write-InnerLog "[cycle $CycleCount] orphan VM teardown begin"
        $teardownStartedUtc = [DateTime]::UtcNow
        Remove-CycleTeardownOrphanVM -CycleCount $CycleCount -TestRoot $TestRoot -Prefix $_sweepPrefixes -Result $cleanup
        # The inventory check does not include managed VMs. If a VM does not stop, prevent pause confirmation.
        if ($guestIterState.ManagedSnapshotId) {
            $managedVM = $guestIterState.ManagedSnapshotId
            try {
                $stateAfterStop = Get-VMState -VMName $managedVM -ErrorAction Stop
                if ($stateAfterStop -ne 'stopped') { throw "Get-VMState=$stateAfterStop" }
            } catch {
                $cleanup.Verified = $false
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_ef115e3df621bb89' -Arguments @{ otherVM = $managedVM; message = "$($_.Exception.Message)" })
            }
        }
        if ($cleanup.Verified) { Write-InnerLog "[cycle $CycleCount] orphan VM teardown complete" }
        else { Write-InnerLog "[cycle $CycleCount] VM cleanup error" }
        if (Get-Command -Name Write-PerfPhaseRow -ErrorAction SilentlyContinue) {
            Write-PerfPhaseRow -Phase 'teardown' -StartedAtUtc $teardownStartedUtc -EndedAtUtc ([DateTime]::UtcNow) -Scope cycle `
                -Outcome $(if ($cleanup.Verified) { 'completed' } else { 'failed' })
        }
    }
    if (Test-CycleShutdownRequested -ShutdownState $ShutdownState) {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_898775c7ac2d973a')
        break
    }

    # Cycle-pause back-channel: host service's /control/cycle-pause
    # endpoint creates $env:YURUNA_RUNTIME_DIR/control.cycle-pause. Gate
    # here -- AFTER cleanup, BEFORE the inter-cycle wait -- so the UI's
    # "Cycle pause" stops the runner at the cycle boundary with VMs torn
    # down. /control/cycle-resume removes the file and the loop proceeds
    # to the normal wait. ShutdownState is checked alongside so Ctrl-C
    # still breaks out of the wait.
    $cyclePauseFlagFile   = Join-Path $env:YURUNA_RUNTIME_DIR 'control.cycle-pause'
    # control.cycle-restart is the "start a new cycle now" signal from the
    # host service's /control/start-cycle endpoint. Polled in the inter-
    # cycle delay loop below: if seen, break out, remove the file, exit
    # inner so outer respawns with no further wait. The endpoint also
    # clears any cycle-pause/step-pause and runs Remove-TestVM before
    # writing this file, so by the time we observe it the in-progress VMs
    # are gone and the operator wants a clean cycle.
    $cycleRestartFlagFile = Join-Path $env:YURUNA_RUNTIME_DIR 'control.cycle-restart'
    if (Test-Path $cyclePauseFlagFile) {
        $pauseOutcome = Wait-CyclePauseFlag -FlagFile $cyclePauseFlagFile -StepHeartbeatFile $StepHeartbeatFile -ShutdownState $ShutdownState `
            -CleanupVerified:$cleanup.Verified -PauseMessage (Format-YurunaOperatorMessage -Key 'runner.operator_fa55878958d93aef')
        if ($pauseOutcome -eq 'shutdown') { break }
    }

    # See https://yuruna.link/4213a0b3-00ff
    $delayID       = 2
    $effectiveDelay = Get-InterCycleDelaySeconds -CycleDelaySeconds ([int]$CycleDelaySeconds) -RuntimeDir $env:YURUNA_RUNTIME_DIR
    if ([int]$CycleDelaySeconds -gt 0 -and $effectiveDelay -eq 0) {
        Write-InnerLog "[cycle $CycleCount] cycleDelaySeconds wait skipped: a one-shot run owns this runtime and no cycle follows"
    }
    if ($effectiveDelay -gt 0 -and -not (Test-CycleShutdownRequested -ShutdownState $ShutdownState)) {
        Write-InnerLog "[cycle $CycleCount] cycleDelaySeconds wait begin ($effectiveDelay seconds)"
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_916d918c356e6338' -Arguments @{ cycleCount = "$CycleCount"; effectiveDelay = "$effectiveDelay" })
        $delayStartedUtc = [DateTime]::UtcNow
        $exitReason = Wait-WithProgress -Activity (Format-YurunaOperatorMessage -Key 'runner.operator_2b005d6a24fc7a36' -Arguments @{ cycleCount = "$CycleCount" }) `
            -TotalSeconds $effectiveDelay -PollSeconds 1 -ID $delayID -Test {
                Write-RunnerStepHeartbeat -Path $StepHeartbeatFile
                if (Test-CycleShutdownRequested -ShutdownState $ShutdownState) { return 'shutdown' }
                # A cycle-pause armed during the wait does NOT cut the countdown
                # short: the operator asked to pause "after the cycleDelaySeconds",
                # so the wait runs to completion and the post-delay gate below
                # honors the pause before the next cycle. Shutdown and restart
                # still break the wait early.
                if (Test-Path $cycleRestartFlagFile) {
                    Remove-Item $cycleRestartFlagFile -Force -ErrorAction SilentlyContinue
                    return 'restart'
                }
                return $false
            }
        if ($exitReason -eq 'restart') {
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_5e565b73b9509586' -Arguments @{ cycleCount = "$CycleCount" })
        }
        if (Get-Command -Name Write-PerfPhaseRow -ErrorAction SilentlyContinue) {
            Write-PerfPhaseRow -Phase 'inter-cycle-delay' -StartedAtUtc $delayStartedUtc -EndedAtUtc ([DateTime]::UtcNow) -Scope cycle `
                -Outcome $(if ($exitReason) { [string]$exitReason } else { 'completed' })
        }
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_28bbafccbfc28a76' -Arguments @{ cycleCount = "$CycleCount"; zzz = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')" })
        Write-InnerLog "[cycle $CycleCount] cycleDelaySeconds wait complete -- entering exit path"
    }

    # See https://yuruna.link/4213a0b3-0100
    if (($effectiveDelay -gt 0) -and (Test-Path $cyclePauseFlagFile) -and (-not (Test-CycleShutdownRequested -ShutdownState $ShutdownState))) {
        $pauseOutcome = Wait-CyclePauseFlag -FlagFile $cyclePauseFlagFile -StepHeartbeatFile $StepHeartbeatFile -ShutdownState $ShutdownState `
            -CleanupVerified:$cleanup.Verified -PauseMessage (Format-YurunaOperatorMessage -Key 'runner.operator_5b49762d5e7714cc')
        if ($pauseOutcome -eq 'shutdown') { break }
    }

    # Cycle worker: the per-cycle pwsh respawn lives in the outer
    # Start-TestRunner.ps1. Outer's job is intentionally minimal -- it
    # waits for our exit and either respawns us immediately (success) or
    # enters its failure-pause (non-zero). All cycle bookkeeping (work,
    # cleanup, inter-cycle delay) happens here so the operator sees the
    # full per-cycle timeline in one console.
    break
} while ($false)
    # Carry the cycle outcome + gating counters back to the caller's exit path.
    $State.OverallPassed        = $OverallPassed
    $State.FailedGuest          = $FailedGuest
    $State.FailedStep           = $FailedStep
    $State.FailureMessage       = $FailureMessage
    $State.CycleStartTimeUtc              = $CycleStartTimeUtc
    $State.LogFile              = $LogFile
    $State.GitCommit            = $GitCommit
    $State.ProjectGitCommit     = $ProjectGitCommit
    $State.ConsecutiveFailures  = $ConsecutiveFailures
    $State.ConsecutiveSuccesses = $ConsecutiveSuccesses
    $State.ConsecutiveCrashes   = $ConsecutiveCrashes
    $State.AlertArmed           = $AlertArmed
    $State.FailuresBeforeAlert  = $FailuresBeforeAlert
    $State.GatingFile           = $GatingFile
    $State.GateHeld         = $gateHeld
    $State.ConfigGateFailed     = $configGateFailed
    $State.Degraded             = $cycleDegraded
    $State.SkippedGuests        = @($skippedGuests)
}

function Complete-GuestStepFailure {
    <#
    .SYNOPSIS
        Record a failed step, or defer it to one rebuild of the guest; preserve
        its evidence and choose the iteration exit.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$IterState, [string]$GuestKey, [string]$VMName,
        [string]$StepName, [string]$ErrorMessage, [string]$HostPlatform, [string]$RepoRoot,
        [string]$ModulesDir, [string]$LogFile, [switch]$StopOnFailure, [string]$FailureClass,
        [AllowNull()]$HostMemory, [AllowNull()]$HostStorage, [switch]$PublishSummary, [switch]$SnapshotStopFailed,
        [AllowNull()][hashtable]$ClassDetail)
    # A class routed GuestRebuild defers the failure to one rebuild of the
    # guest when the dispatcher granted one (the conditions are in the linked
    # section). Decided before the first status write, because a step's error
    # message and the cycle's last-failure summary cannot be withdrawn. Only
    # this build's own record, written since this iteration began, decides: a
    # sequence that renamed its VM files its record under the new name, and a
    # rebuild under the old one would start a second VM beside the running one.
    # See https://yuruna.link/42820e91-0015
    $keepSnapshot = $IterState.ManagedSnapshotId -and $VMName -eq $IterState.ManagedSnapshotId
    $ownFolder = if ($PublishSummary -and -not $keepSnapshot -and -not $StopOnFailure -and $IterState.OverallPassed -and $IterState['RebuildsLeft'] -gt 0 -and
        (Get-Command Read-WarmResumeCheckpoint -ErrorAction SilentlyContinue) -and (Get-Command Get-FailureClassRoute -ErrorAction SilentlyContinue)) { Get-CycleGuestDataFolder -VMName $VMName }
    $wedge = if ($ownFolder) { Read-WarmResumeCheckpoint -LogDir $ownFolder -NotBeforeUtc $script:GuestIterationStartedUtc }
    $rebuild = $wedge -and (Get-FailureClassRoute -FailureClass $wedge.FailureClass).GuestRebuild
    if (-not $rebuild) {
        Set-StepStatus -GuestKey $GuestKey -StepName $StepName -Status 'fail' -ErrorMessage $ErrorMessage
        Set-GuestStatus -GuestKey $GuestKey -Status 'fail'
        $IterState.OverallPassed = $false
        $IterState.FailedGuest = $GuestKey
        $IterState.FailedStep = $StepName
        $IterState.FailureMessage = $ErrorMessage
    }
    if ($StopOnFailure -and -not $IterState.SnapshotRefused) {
        $script:DiagnosticPreservedVMName = $VMName
        $null = Set-DiagnosticVMPreservation -VMName $VMName -GuestKey $GuestKey -StepName $StepName -Confirm:$false
    }
    if ($FailureClass) {
        Write-CycleInfraFailure -Stage $StepName -FailureClass $FailureClass -GuestKey $GuestKey -VMName $VMName -ErrorMessage $ErrorMessage -HostPlatform $HostPlatform -HostMemory $HostMemory -HostStorage $HostStorage -ClassDetail $ClassDetail
    }
    if ($IterState.SnapshotRefused) {
        $IterState.Control = if ($StopOnFailure) { 'break' } else { 'continue' }
        return
    }
    if ($PublishSummary -and -not $rebuild) {
        if ((Get-Command Get-FailureEventData -ErrorAction SilentlyContinue) -and (Get-Command Set-LastFailureSummary -ErrorAction SilentlyContinue)) {
            try {
                $fe = Get-FailureEventData -HostPlatform $HostPlatform -Hostname (hostname) -GuestKey $GuestKey -VMName $VMName -StepName $StepName -ErrorMessage $ErrorMessage
                $feRepro = if ($fe.repro -is [System.Collections.IDictionary] -and $fe.repro.Contains('command')) { [string]$fe.repro['command'] } elseif ($fe.Contains('reproCommand')) { [string]$fe.reproCommand } else { '' }
                # Deep-link the record itself: the writers mirror it into this
                # guest's own cycle folder, which is exactly where the dashboard
                # resolves a relPath (cycleFolderUrl + vmName + '/' + relPath).
                # Named only when that mirror is on disk -- a start that failed
                # without producing a record at all would otherwise render a
                # link to a file that was never written.
                $feRelPath = ''
                if (Get-Command Get-CycleGuestDataFolder -ErrorAction SilentlyContinue) {
                    $feGuestFolder = Get-CycleGuestDataFolder -VMName $VMName
                    if ($feGuestFolder -and (Test-Path -LiteralPath (Join-Path $feGuestFolder 'last_failure.json'))) { $feRelPath = 'last_failure.json' }
                }
                Set-LastFailureSummary -FailureClass ([string]$fe.failureClass) -Severity ([string]$fe.severity) `
                    -StepNumber ([int]($fe.stepNumber)) -SequenceName ([string]$fe.sequenceName) -ReproCommand $feRepro `
                    -RelPath $feRelPath `
                    -GuestKey $GuestKey -StepName $StepName -ErrorMessage $ErrorMessage -VMName $VMName `
                    -InnerFailureClass ([string]$fe.innerFailureClass) -ClassificationSource ([string]$fe.classificationSource) `
                    -Reason ([string]$fe.reason) -Confirm:$false
            } catch { $null = $_ }
        }
    }
    if ($SnapshotStopFailed) {
        # The runner saved the data before the stop. The next guest cannot start while this VM runs.
        $IterState.Control = 'break'
        return
    }
    Copy-FailureArtifactsToStatusLog -VMName $VMName -GuestKey $GuestKey -RepoRoot $RepoRoot -ModulesDir $ModulesDir -LogFile $LogFile
    if ($StopOnFailure) {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_1559d5c30b410c15' -Arguments @{ vmName = "$VMName" }) -InformationAction Continue
        $IterState.Control = 'break'
        return
    }
    if ($keepSnapshot) {
        Stop-YurunaVM -VMName $VMName -Force -Confirm:$false | Out-Null
        $IterState.Control = if ((Get-VMState -VMName $VMName) -eq 'stopped') { 'continue' } else { 'break' }
        return
    }
    Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_8780a25c77eaf89d' -Arguments @{ vmName = "$VMName" }) -InformationAction Continue
    Remove-GuestVMQuietly -VMName $VMName -GuestKey $GuestKey
    $IterState.Control = 'continue'
    if ($rebuild) {
        # The VM built next carries this one's name, so forget what this process
        # and cycle kept about the removed one: its address reading (which would
        # fail a passing cycle), keyboard device, proven SSH address, console
        # frames and failure records. No other failure of the cycle stands here,
        # so the failure index goes whole; the step_failure event keeps the wedge.
        # See https://yuruna.link/42820e91-0015
        Set-StepStatus -GuestKey $GuestKey -StepName $StepName -Status "skipped" -Skipped $true
        if (Get-Command Reset-GuestAddressFootprintTally -ErrorAction SilentlyContinue) { Reset-GuestAddressFootprintTally -Confirm:$false }
        if (Get-Command Clear-HyperVKeyboard -ErrorAction SilentlyContinue) { Clear-HyperVKeyboard }
        if (Get-Command Clear-ProvenGuestAddress -ErrorAction SilentlyContinue) { Clear-ProvenGuestAddress -VMName $VMName -Confirm:$false }
        Remove-Item -LiteralPath (Get-CycleScreenDir -VMName $VMName -WhatIf:$false) -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -Force -ErrorAction SilentlyContinue -LiteralPath (Join-Path $ownFolder 'last_failure.json'),
            (Join-Path (Split-Path -Parent $ownFolder) 'last_failure.json'),
            (Join-Path $env:YURUNA_LOG_DIR 'last_failure.json'), (Join-Path $env:YURUNA_LOG_DIR 'cycle_failures.json')
        # Said in the event stream and on the console, so a pass that needed a
        # second build is not read as a clean one.
        if (Get-Command Send-YurunaDegradation -ErrorAction SilentlyContinue) {
            Send-YurunaDegradation -Dependency 'guest-kernel' -Primary 'first-build' -Fallback 'guest-rebuild' -VMName $VMName -InformationAction Continue `
                -Reason "$($wedge.FailureClass) in $StepName at $($wedge.SequenceName) step $($wedge.ResumeFromStep)"
        }
        $IterState.RebuildsLeft = 0
        $IterState.Control = 'rebuild'
    }
}

function Invoke-GuestProvisionIteration {
    # See https://yuruna.link/4213a0b3-0101
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$GuestKey,
        [Parameter(Mandatory)][hashtable]$IterState,
        $VMNames,
        [string]$RepoRoot,
        [string]$HostPlatform,
        [string]$ModulesDir,
        [string]$LogFile,
        [string]$SequencesDir,
        [string]$ScreenshotsDir,
        [bool]$hasScreenshots,
        [bool]$hasExtensions,
        [string]$cachingProxyUrl,
        $cfg,
        [string]$ConfigPath,
        $FailedGuests,
        $ShutdownState
    )
    $IterState.Control = 'proceed'
    $StopOnFailure = $cfg.StopOnFailure; $VMStartTimeoutSeconds = $cfg.VmStartTimeoutSeconds
    if (Test-CycleShutdownRequested -ShutdownState $ShutdownState) {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_731765af83006a6d')
        $IterState.OverallPassed = $false; $IterState.FailedStep = "shutdown"
        $IterState.Control = 'break'; return
    }
    # Skip guests that already failed preflight or Save-YurunaVMImage
    # (stopOnFailure=false path).
    if ($FailedGuests.Contains($GuestKey)) {
        Write-Output ""
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_584e647b44f30ad4' -Arguments @{ guestKey = "$GuestKey" })
        $IterState.Control = 'continue'; return
    }
    # Other sequences for this guest can use the same installation.
    # The snapshot check can remove an expired VM. Do it after the quarantine check.
    $guestPlans = @($script:CyclePlan | Where-Object { $_.guestKey -eq $GuestKey })
    $snapshotPlan = if ($guestPlans.Count -eq 1 -and $guestPlans[0].managedSnapshotId) {
        Resolve-TestSequencePlan -RepoRoot $RepoRoot -SequencesDir $SequencesDir -HostPlatform $HostPlatform `
            -SequenceName $guestPlans[0].topLevel -OSKey ($GuestKey -replace '^guest\.', '')
    }
    # A different VM can have the snapshot name without the disk snapshot.
    if ($snapshotPlan -and -not $snapshotPlan.resolveFailed -and -not $snapshotPlan.warmPath) {
        $snapshotPlan.resolveFailed = (Get-VMState -VMName $snapshotPlan.requiredSnapshotId) -ne 'absent'
    }
    $VMName = $VMNames[$GuestKey]
    $buildVMName = $VMName
    if ($snapshotPlan.warmPath) {
        $VMName = $snapshotPlan.requiredSnapshotId
        $VMNames[$GuestKey] = $VMName
        $IterState.ManagedSnapshotId = $VMName
    }
    # Emergency cleanup can delete only the temporary VM.
    $script:ActiveVMName = if (-not $snapshotPlan.warmPath -and -not $snapshotPlan.resolveFailed) { $VMName }
    # Write-CycleInfraFailure tells a failure record this iteration wrote from one
    # an earlier guest or iteration left at the log root by this start time.
    $script:GuestIterationStartedUtc = [datetime]::UtcNow
    Write-Output ""
    Write-Output "== $GuestKey (VM: $VMName) =="
    # No per-cycle keystroke-mechanism switch: each sequence carries its own
    # keystrokeMechanism (gui|ssh) and encodes the mechanism in its own steps, so
    # the engine drives it as-authored.

    # Eagerly create this guest's cycleGuestDataFolder so the
    # dashboard tile has a destination to link to from the start of
    # the iteration -- not only after a failure produces files.
    # Get-CycleGuestDataFolder mkdir's it on demand. The URL is
    # recorded on the live status doc immediately so the live UI
    # makes the tile clickable mid-cycle too.
    $guestFolderPath = Get-CycleGuestDataFolder -VMName $VMName
    if ($guestFolderPath) {
        # Use the cycle's stable identity (no .incomplete suffix)
        # so the URL resolves post-rename. The dashboard re-reads
        # status.json after Stop-LogFile updates cycleFolderUrl, but
        # the per-guest artifact URL is recorded mid-cycle and must
        # outlast the rename.
        $cycleBaseName = Get-StableCycleBaseName
        Set-GuestFailureArtifact -GuestKey $GuestKey -RelativeUrl "log/$cycleBaseName/$VMName/"
    }

    # --- REGION: Clean up stale per-VM failure artifacts from prior cycles
    # See https://yuruna.link/4213a0b3-0102
    $staleScreen = Join-Path $env:YURUNA_LOG_DIR "failure_screenshot_${VMName}.png"
    $staleOcr    = Join-Path $env:YURUNA_LOG_DIR "failure_ocr_${VMName}.txt"
    Remove-Item -LiteralPath $staleScreen -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $staleOcr    -Force -ErrorAction SilentlyContinue

    # --- REGION: Constrained-host guest serialization
    # See https://yuruna.link/4213a0b3-0103
    if (([Environment]::ProcessorCount -le 4) -and $VMNames -and $VMNames.Count -gt 1 -and
        (Get-Command Get-VMState -ErrorAction SilentlyContinue) -and
        (Get-Command Stop-YurunaVM -ErrorAction SilentlyContinue)) {
        foreach ($otherKey in @($VMNames.Keys)) {
            $otherVM = if ($otherKey -ne $GuestKey) { [string]$VMNames[$otherKey] } else { '' }
            if ($otherVM -and ($otherVM -ne $VMName)) {
                $otherState = ''
                try { $otherState = [string](Get-VMState -VMName $otherVM) } catch { $otherState = '' }
                if ($otherState -eq 'running') {
                    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_0fea8156978af908' -Arguments @{ processorCount = "$([Environment]::ProcessorCount)"; otherVM = "$otherVM"; guestKey = "$GuestKey" })
                    try { Stop-YurunaVM -VMName $otherVM -Force -Confirm:$false | Out-Null }
                    catch { Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_ef115e3df621bb89' -Arguments @{ otherVM = "$otherVM"; message = "$($_.Exception.Message)" }) }
                }
            }
        }
    }

    # --- REGION: Clean up the previous VM
    if (-not $snapshotPlan.warmPath -and -not $snapshotPlan.resolveFailed) {
        Remove-GuestVMQuietly -VMName $VMName -SkipStop
    }

    # --- REGION: New-YurunaVM
    Set-GuestVMName -GuestKey $GuestKey -VMName $VMName
    Set-GuestStatus -GuestKey $GuestKey -Status "running"
    # Surface the cycle-plan top-level workload(s) covering this
    # guest so the dashboard can render them above the step pills.
    # Joined with " + " when more than one top-level shares a guest.
    if ($script:CyclePlan -and $script:CyclePlan.Count -gt 0) {
        $tops = @($guestPlans | ForEach-Object { $_.topLevel } | Select-Object -Unique)
        if ($tops.Count -gt 0) {
            Set-GuestTopLevel -GuestKey $GuestKey -TopLevel ($tops -join ' + ')
        }
    }

    if ($snapshotPlan.warmPath) {
        # The first workload step restores the disk and starts the VM.
        $workSeqs = @($guestPlans[0].topLevel)
        $cascadeVarsMap = $snapshotPlan.chainPlan.effectiveVariables
        $omitted = @('New-YurunaVM', 'Start-YurunaVM', 'Invoke-GuestOSSequence', 'New-YurunaVM.Resource')
        if ($hasScreenshots) { $omitted += 'Screenshots' }
        foreach ($step in $omitted) {
            Set-StepStatus -GuestKey $GuestKey -StepName $step -Status 'skipped' -Skipped $true
        }
    } else {
    Assert-CachingProxyServiceStillReachable -ProxyUrl $cachingProxyUrl -StepName "New-YurunaVM" -GuestKey $GuestKey
    Set-StepStatus -GuestKey $GuestKey -StepName "New-YurunaVM" -Status "running"
    # See https://yuruna.link/4213a0b3-0104
    $newVMProxy = if ($cachingProxyUrl) { $cachingProxyUrl } else { "" }
    # See https://yuruna.link/4213a0b3-0105
    $effectiveUser = ''
    $effectiveHost = ''
    # variables.memoryStartupBytes / variables.cores cascade the same way and
    # override the per-host New-GuestVM.ps1 sizing defaults. Empty leaves the default.
    $effectiveMemory = ''
    $effectiveCores  = ''
    # variables.exposeVirtualizationExtensions cascades the same way. Empty
    # leaves the per-host New-GuestVM.ps1 default (no virtualization extensions
    # exposed to the guest).
    $effectiveExposeVirt = ''
    if ($script:CyclePlan -and $script:CyclePlan.Count -gt 0) {
        $mergedPlan = Get-CyclePlanSequencesForGuest -Plan $script:CyclePlan -GuestKey $GuestKey
        if ($mergedPlan -and $mergedPlan.effectiveUsername) {
            $effectiveUser = [string]$mergedPlan.effectiveUsername
        }
        if ($mergedPlan -and $mergedPlan.effectiveHostname) {
            $effectiveHost = [string]$mergedPlan.effectiveHostname
        }
        if ($mergedPlan -and $mergedPlan.effectiveMemoryStartupBytes) {
            $effectiveMemory = [string]$mergedPlan.effectiveMemoryStartupBytes
        }
        if ($mergedPlan -and $mergedPlan.effectiveCores) {
            $effectiveCores = [string]$mergedPlan.effectiveCores
        }
        if ($mergedPlan -and $mergedPlan.effectiveExposeVirtualizationExtensions) {
            $effectiveExposeVirt = [string]$mergedPlan.effectiveExposeVirtualizationExtensions
        }
    }
    $newVMArguments = @{ GuestKey = $GuestKey; RepoRoot = $RepoRoot; VMName = $VMName; CachingProxyUrl = $newVMProxy }
    if ($effectiveUser) {
        Write-Verbose "Cascaded username for $GuestKey -> $effectiveUser (overrides per-host New-GuestVM.ps1 default)"
        $newVMArguments.Username = $effectiveUser
    }
    if ($effectiveHost) {
        Write-Verbose "Cascaded hostname for $GuestKey -> $effectiveHost (overrides the VM-name default)"
        $newVMArguments.Hostname = $effectiveHost
    }
    if ($effectiveMemory) {
        Write-Verbose "Cascaded memoryStartupBytes for $GuestKey -> $effectiveMemory (overrides per-host New-GuestVM.ps1 default)"
        $newVMArguments.MemoryStartupBytes = $effectiveMemory
    }
    if ($effectiveCores) {
        Write-Verbose "Cascaded cores for $GuestKey -> $effectiveCores (overrides per-host New-GuestVM.ps1 default)"
        $newVMArguments.Cores = $effectiveCores
    }
    if ($effectiveExposeVirt) {
        Write-Verbose "Cascaded exposeVirtualizationExtensions for $GuestKey -> $effectiveExposeVirt (overrides the per-host New-GuestVM.ps1 default of not exposing them)"
        $newVMArguments.ExposeVirtualizationExtensions = $effectiveExposeVirt
    }
    if ($snapshotPlan.macAddressKey) { $newVMArguments.MacAddressKey = $snapshotPlan.macAddressKey }
    if ($snapshotPlan.resolveFailed) {
        $IterState.SnapshotRefused = $true
        $message = if ($snapshotPlan.errorMessage) { $snapshotPlan.errorMessage }
            else { Format-YurunaOperatorMessage -Key 'runner.operator_b4188041c1c0989b' }
        $r = @{ success = $false; failureClass = 'plan_invalid'; errorMessage = $message }
    } else {
        # A guest built under this name has new SSH host keys; forget the pinned one.
        if (Get-Command Reset-GuestHostKeyPin -ErrorAction SilentlyContinue) { Reset-GuestHostKeyPin -VMName $newVMArguments.VMName -Confirm:$false }
        $r = New-YurunaVM @newVMArguments -Confirm:$false
    }
    Sync-RunnerStepConfig -State $cfg -ConfigPath $ConfigPath
    $StopOnFailure = $cfg.StopOnFailure; $VMStartTimeoutSeconds = $cfg.VmStartTimeoutSeconds
    if ($r.success) {
        Set-StepStatus -GuestKey $GuestKey -StepName "New-YurunaVM" -Status "pass"
        $prov = Get-GuestProvenance -GuestKey $GuestKey
        $provSuffix = if ($prov.Filename) { " <== $($prov.Filename)" } else { "" }
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_ddefe5718373eff5' -Arguments @{ guestKey = "$GuestKey"; provSuffix = "$provSuffix" })
    } else {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_639093862d564ee8' -Arguments @{ guestKey = "$GuestKey"; errorMessage = "$($r.errorMessage)" })
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_229f581dd7c7aad2' -Arguments @{ directory = "$env:YURUNA_LOG_DIR" })
        # A builder that refused an unverifiable input says so through its result.
        $newVMClass = if ($r -is [System.Collections.IDictionary] -and $r['failureClass']) { [string]$r['failureClass'] } else { 'provisioning_failure' }
        # The snapshot name selects the remediation text when the runner does not accept a managed snapshot.
        $newVMDetail = if ($IterState.SnapshotRefused) {
            @{ snapshotId = $(if ($snapshotPlan.requiredSnapshotId) { [string]$snapshotPlan.requiredSnapshotId } else { [string]$guestPlans[0].managedSnapshotId }) }
        }
        Complete-GuestStepFailure -IterState $IterState -GuestKey $GuestKey -VMName $VMName -StepName 'New-YurunaVM' -ErrorMessage $r.errorMessage -HostPlatform $HostPlatform -RepoRoot $RepoRoot -ModulesDir $ModulesDir -LogFile $LogFile -StopOnFailure:$StopOnFailure -FailureClass $newVMClass -ClassDetail $newVMDetail
        return
    }

    # --- REGION: Start-YurunaVM
    Assert-CachingProxyServiceStillReachable -ProxyUrl $cachingProxyUrl -StepName "Start-YurunaVM" -GuestKey $GuestKey
    Set-StepStatus -GuestKey $GuestKey -StepName "Start-YurunaVM" -Status "running"
    $r = Start-YurunaVM -VMName $VMName -Confirm:$false
    Sync-RunnerStepConfig -State $cfg -ConfigPath $ConfigPath
    $StopOnFailure = $cfg.StopOnFailure; $VMStartTimeoutSeconds = $cfg.VmStartTimeoutSeconds
    if ($r.success) {
        Set-StepStatus -GuestKey $GuestKey -StepName "Start-YurunaVM" -Status "pass"
        # See https://yuruna.link/4213a0b3-0106
        try { $null = Update-GuestNeighborCache -VMName $VMName } catch {
            Write-Verbose "Update-GuestNeighborCache (pre-Wait-VMIP) threw: $($_.Exception.Message)"
        }
        # The address only labels the operator line below; the guest is at
        # firmware or an installer prompt here, so one look is all that can
        # answer, and later output reports the address once the guest is up.
        $guestIP = Wait-VMIP -VMName $VMName -TimeoutSeconds 1 -PollSeconds 1 -StableForSeconds 0
        $ipSuffix = if ($guestIP) { " ==> IP: $guestIP" } else { " ==> IP: (pending)" }
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_3c07e3c114f23fdf' -Arguments @{ guestKey = "$GuestKey"; ipSuffix = "$ipSuffix" })
    } else {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_edd7d5feb4d01b90' -Arguments @{ guestKey = "$GuestKey"; errorMessage = "$($r.errorMessage)" })
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_229f581dd7c7aad2' -Arguments @{ directory = "$env:YURUNA_LOG_DIR" })
        # A driver that knows why the start failed (a hypervisor that stopped
        # answering) names the class through its result.
        $startVMClass = if ($r -is [System.Collections.IDictionary] -and $r['failureClass']) { [string]$r['failureClass'] } else { 'provisioning_failure' }
        Complete-GuestStepFailure -IterState $IterState -GuestKey $GuestKey -VMName $VMName -StepName 'Start-YurunaVM' -ErrorMessage $r.errorMessage -HostPlatform $HostPlatform -RepoRoot $RepoRoot -ModulesDir $ModulesDir -LogFile $LogFile -StopOnFailure:$StopOnFailure -FailureClass $startVMClass -HostMemory $r['hostMemory'] -HostStorage $r['hostStorage']
        return
    }

    # --- REGION: Invoke-GuestOSSequence (start.guest.* sequences from the cycle plan)
    Assert-CachingProxyServiceStillReachable -ProxyUrl $cachingProxyUrl -StepName "Invoke-GuestOSSequence" -GuestKey $GuestKey
    Set-StepStatus -GuestKey $GuestKey -StepName "Invoke-GuestOSSequence" -Status "running"
    $startSeqs       = @()
    $workSeqs        = @()
    # [ordered]@{} is load-bearing: the planner builds variables
    # in dependency order (a bare 'username' before any value that
    # references ${username}). A plain @{} hashtable loses that
    # order, which made the cascade-expansion loop in Invoke-
    # Sequence call Get-Password('${username}') literally and
    # spawn a bogus '${username}' entry in vault.yml. Keep
    # [ordered] all the way to the engine.
    $cascadeVarsMap  = [ordered]@{}
    if ($script:CyclePlan -and $script:CyclePlan.Count -gt 0) {
        $merged         = Get-CyclePlanSequencesForGuest -Plan $script:CyclePlan -GuestKey $GuestKey
        $startSeqs      = @($merged.startSequences)
        $workSeqs       = @($merged.workloadSequences)
        if ($merged.effectiveVariables) {
            foreach ($_vk in $merged.effectiveVariables.Keys) {
                $cascadeVarsMap[$_vk] = $merged.effectiveVariables[$_vk]
            }
        }
    }
    $r = Invoke-GuestOSSequence -HostPlatform $HostPlatform -GuestKey $GuestKey -VMName $VMName -RepoRoot $RepoRoot -SequencesDir $SequencesDir -SequenceNames $startSeqs -EffectiveVariables $cascadeVarsMap
    Sync-RunnerStepConfig -State $cfg -ConfigPath $ConfigPath
    $StopOnFailure = $cfg.StopOnFailure; $VMStartTimeoutSeconds = $cfg.VmStartTimeoutSeconds
    if ($r.skipped) {
        Set-StepStatus -GuestKey $GuestKey -StepName "Invoke-GuestOSSequence" -Status "skipped" -Skipped $true
    } elseif ($r.success) {
        Set-StepStatus -GuestKey $GuestKey -StepName "Invoke-GuestOSSequence" -Status "pass"
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_b5dd0e5fc7fa51d3' -Arguments @{ guestKey = "$GuestKey" })
    } else {
        Write-CycleHostNetworkReclassification -GuestKey $GuestKey
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_1dd429c10317e9b6' -Arguments @{ guestKey = "$GuestKey"; errorMessage = "$($r.errorMessage)" })
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_229f581dd7c7aad2' -Arguments @{ directory = "$env:YURUNA_LOG_DIR" })
        Complete-GuestStepFailure -IterState $IterState -GuestKey $GuestKey -VMName $VMName -StepName 'Invoke-GuestOSSequence' -ErrorMessage $r.errorMessage -HostPlatform $HostPlatform -RepoRoot $RepoRoot -ModulesDir $ModulesDir -LogFile $LogFile -StopOnFailure:$StopOnFailure -PublishSummary
        return
    }

    # --- REGION: New-YurunaVM.Resource (poll until running)
    Assert-CachingProxyServiceStillReachable -ProxyUrl $cachingProxyUrl -StepName "New-YurunaVM.Resource" -GuestKey $GuestKey
    Set-StepStatus -GuestKey $GuestKey -StepName "New-YurunaVM.Resource" -Status "running"
    # No boot delay here: the start sequences have already driven this VM,
    # and every workload sequence opens with a step that waits for the guest.
    $ok = Wait-VMRunning -VMName $VMName -TimeoutSeconds $VMStartTimeoutSeconds
    Sync-RunnerStepConfig -State $cfg -ConfigPath $ConfigPath
    $StopOnFailure = $cfg.StopOnFailure; $VMStartTimeoutSeconds = $cfg.VmStartTimeoutSeconds
    if (-not $ok) {
        $err = "VM '$VMName' did not reach running state after start."
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_c72668179e602cdf' -Arguments @{ guestKey = "$GuestKey"; err = "$err" })
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_229f581dd7c7aad2' -Arguments @{ directory = "$env:YURUNA_LOG_DIR" })
        Complete-GuestStepFailure -IterState $IterState -GuestKey $GuestKey -VMName $VMName -StepName 'New-YurunaVM.Resource' -ErrorMessage $err -HostPlatform $HostPlatform -RepoRoot $RepoRoot -ModulesDir $ModulesDir -LogFile $LogFile -StopOnFailure:$StopOnFailure -FailureClass 'provisioning_failure'
        return
    }
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_e899c8ead5d96e4c' -Arguments @{ guestKey = "$GuestKey" })
    Set-StepStatus -GuestKey $GuestKey -StepName "New-YurunaVM.Resource" -Status "pass"

    # --- REGION: Screenshots (compare against trained references)
    if ($hasScreenshots) {
        Assert-CachingProxyServiceStillReachable -ProxyUrl $cachingProxyUrl -StepName "Screenshots" -GuestKey $GuestKey
        Set-StepStatus -GuestKey $GuestKey -StepName "Screenshots" -Status "running"
        $r = Invoke-ScreenshotTest -GuestKey $GuestKey `
            -VMName $VMName -ScreenshotsDir $ScreenshotsDir
        Sync-RunnerStepConfig -State $cfg -ConfigPath $ConfigPath
        $StopOnFailure = $cfg.StopOnFailure; $VMStartTimeoutSeconds = $cfg.VmStartTimeoutSeconds
        if ($r.skipped) {
            Set-StepStatus -GuestKey $GuestKey -StepName "Screenshots" -Status "skipped" -Skipped $true
        } elseif ($r.success) {
            Set-StepStatus -GuestKey $GuestKey -StepName "Screenshots" -Status "pass"
        } else {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_8fb38597bbcd74dd' -Arguments @{ guestKey = "$GuestKey"; errorMessage = "$($r.errorMessage)" })
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_229f581dd7c7aad2' -Arguments @{ directory = "$env:YURUNA_LOG_DIR" })
            Complete-GuestStepFailure -IterState $IterState -GuestKey $GuestKey -VMName $VMName -StepName 'Screenshots' -ErrorMessage $r.errorMessage -HostPlatform $HostPlatform -RepoRoot $RepoRoot -ModulesDir $ModulesDir -LogFile $LogFile -StopOnFailure:$StopOnFailure
            return
        }
    }

    }

    # --- REGION: Invoke-GuestWorkloadSequence (workload sequences from the cycle plan)
    if ($hasExtensions) {
        Assert-CachingProxyServiceStillReachable -ProxyUrl $cachingProxyUrl -StepName "Invoke-GuestWorkloadSequence" -GuestKey $GuestKey
        Set-StepStatus -GuestKey $GuestKey -StepName "Invoke-GuestWorkloadSequence" -Status "running"
        $wlStartUtc = [DateTime]::UtcNow
        $invokeWorkload = {
            param([string]$ResumeFromSequence, [int]$ResumeFromStep = 1, [string]$RestoreBaseline)
            # After a cold start, the list also contains the sequence that made the baseline.
            # Only the selected sequence can start again at its first restore.
            $sequences = $workSeqs
            if ($RestoreBaseline) { $sequences = @($RestoreBaseline) }
            try {
                Invoke-GuestWorkloadSequence -HostPlatform $HostPlatform -GuestKey $GuestKey -VMName $VMName -RepoRoot $RepoRoot `
                    -SequencesDir $SequencesDir -SequenceNames $sequences -EffectiveVariables $cascadeVarsMap `
                    -ResumeFromSequence $ResumeFromSequence -ResumeFromStep $ResumeFromStep `
                    -ReplanOnExpiration:(($snapshotPlan.warmPath -or $RestoreBaseline) -and $IterState.RebuildsLeft -gt 0)
            } finally {
                # A retry can save the snapshot. Use the new VM name also after an error.
                if ($snapshotPlan -and -not $IterState.ManagedSnapshotId -and (Get-SequenceFinishedVMName) -eq $snapshotPlan.requiredSnapshotId) {
                    $savedVM = $snapshotPlan.requiredSnapshotId
                    $IterState.BuildVMName = $VMName
                    $VMNames[$GuestKey] = $savedVM
                    $IterState.ManagedSnapshotId = $savedVM
                    $script:ActiveVMName = $null
                    Set-GuestVMName -GuestKey $GuestKey -VMName $savedVM
                    if ($guestFolderPath) { Set-GuestFailureArtifact -GuestKey $GuestKey -RelativeUrl "log/$cycleBaseName/$savedVM/" }
                }
            }
        }
        $r = & $invokeWorkload
        $VMName = $VMNames[$GuestKey]
        # Re-file the engine's record against the host BEFORE the warm-resume
        # decision reads it: on a host whose bridge carries nothing every attempt
        # gets the same answer, so a resume would only spend the cycle budget
        # reproducing it. The rewrite is what the outer runner reads too.
        if (-not $r.success -and -not $r.skipped -and -not $r.snapshotExpired) {
            Write-CycleHostNetworkReclassification -GuestKey $GuestKey
        }
        # Warm-resume: on an eligible transient failure, re-run the failed sequence
        # from its last-good step on the SAME still-alive VM (the teardown below
        # fires only on the FINAL result), up to WarmResumeMaxAttempts, before
        # falling through to today's teardown + cold re-provision. A recovered run
        # reaches the pass branch; the warm_resume event keeps a resumed pass
        # observable rather than a silent one.
        $wrAttempt = 0
        $managedRestore = $false
        if ($cfg.WarmResumeEnabled -and -not $r.success -and -not $r.skipped -and -not $r.snapshotExpired `
                -and (Get-Command Read-WarmResumeCheckpoint -ErrorAction SilentlyContinue)) {
            # Break-free loop: the iteration signals escapes via $IterState.Control,
            # never a break (which, absent a loop, would escape the guest foreach) --
            # so $wrDone carries the stop condition instead.
            $wrDone    = $false
            while (-not $wrDone -and $wrAttempt -lt [int]$cfg.WarmResumeMaxAttempts) {
                $wrCp  = Read-WarmResumeCheckpoint -LogDir $env:YURUNA_LOG_DIR -NotBeforeUtc $wlStartUtc
                $sameGuest = -not $IterState.ManagedSnapshotId -or ($wrCp.VMName -eq $VMName -and $wrCp.GuestKey -eq $GuestKey)
                $managed = $sameGuest -and $IterState.ManagedSnapshotId -eq $VMName -and $snapshotPlan.requiredSnapshotId -eq $VMName -and
                    $IterState.OverallPassed -and -not $StopOnFailure -and -not (Test-CycleShutdownRequested -ShutdownState $ShutdownState)
                $stalled = $wrCp.FailureClass -eq 'guest_kernel_stalled'
                # After a kernel stall, only a disk restore can start the guest again.
                if ($stalled -and $managed -and $wrCp.ResumeFromStep -gt 1 -and $wrCp.SequenceName -eq $guestPlans[0].topLevel) {
                    $wrDec = @{ ShouldResume = $true; ResumeSequence = $guestPlans[0].topLevel }
                } else {
                    $wrDec = Get-WarmResumeDecision -Enabled $sameGuest -FailureClass $wrCp.FailureClass `
                        -SequenceName $wrCp.SequenceName -ResumeFromStep ([int]$wrCp.ResumeFromStep) -WorkloadSequences $workSeqs
                }
                if (-not $wrDec.ShouldResume) {
                    $wrDone = $true
                } else {
                    # Where to restart, and whether replaying is safe at all, is one
                    # decision shared with every entry point: the plan rewinds to the
                    # restore point that precedes the checkpoint, probes that the
                    # snapshot exists, and declines when nothing but an observing step
                    # would be replayed onto its own residue. The original failure
                    # stands whenever it declines.
                    $wrPlan = if (Get-Command Resolve-CycleReplayStep -ErrorAction SilentlyContinue) {
                        Resolve-CycleReplayStep -Decision $wrDec -Checkpoint $wrCp -SequencesDir $SequencesDir -HostPlatform $HostPlatform -RepoRoot $RepoRoot -VMName $VMName
                    } else {
                        [pscustomobject]@{ ResumeFromStep = [int]$wrCp.ResumeFromStep; Rewound = $false; DeclineReason = 'safety-check-unavailable'; ReplayClass = 'unclassified' }
                    }
                    $wrStep          = [int]$wrPlan.ResumeFromStep
                    $wrRewound       = [bool]$wrPlan.Rewound
                    $wrDeclineReason = [string]$wrPlan.DeclineReason
                    $managedRestore = $managed -and $wrDec.ResumeSequence -eq $guestPlans[0].topLevel -and
                        $wrRewound -and $wrStep -eq 1 -and $wrPlan.BoundaryStep -eq 1 -and $wrPlan.Actions[0] -eq 'loadDiskSnapshot'
                    if ($stalled -and -not $managedRestore -and -not $wrDeclineReason) { $wrDeclineReason = 'no-restore-point' }
                    if ($wrDeclineReason) {
                        $wrReplayClass = [string]$wrPlan.ReplayClass
                        if ($wrDeclineReason -eq 'no-restore-point') {
                            Write-Warning ((Format-YurunaOperatorMessage -Key 'runner.operator_4fe10480f33d691d' -Arguments @{ resumeSequence = "$($wrDec.ResumeSequence)"; resumeFromStep = "$($wrCp.ResumeFromStep)"; failureClass = "$($wrCp.FailureClass)" }))
                        } else {
                            Write-Warning ((Format-YurunaOperatorMessage -Key 'runner.warm_resume_declined_unverified' -Arguments @{ resumeSequence = "$($wrDec.ResumeSequence)"; resumeFromStep = "$($wrCp.ResumeFromStep)"; failureClass = "$($wrCp.FailureClass)"; reason = "$wrDeclineReason" }))
                        }
                        if ((Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue) -and (Get-Command New-WarmResumeDeclinedEvent -ErrorAction SilentlyContinue)) {
                            $wrDeclined = New-WarmResumeDeclinedEvent -GuestKey $GuestKey -VMName $VMName -SequenceName $wrDec.ResumeSequence `
                                -ResumeFromStep ([int]$wrCp.ResumeFromStep) -FailureClass $wrCp.FailureClass -Reason $wrDeclineReason `
                                -ReplayClass $wrReplayClass -HostPlatform $HostPlatform
                            Send-CycleEventSafely -EventRecord ([hashtable]$wrDeclined)
                        }
                        $wrDone = $true
                    } else {
                        $wrAttempt++
                        if ($wrRewound) {
                            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_a244d3567d53d7d3' -Arguments @{ wrAttempt = "$wrAttempt"; warmResumeMaxAttempts = "$($cfg.WarmResumeMaxAttempts)"; resumeSequence = "$($wrDec.ResumeSequence)"; failureClass = "$($wrCp.FailureClass)"; resumeFromStep = "$($wrCp.ResumeFromStep)"; wrStep = "$wrStep"; vmName = "$VMName"; wrStep2 = "$([int]$wrCp.ResumeFromStep - $wrStep)" })
                        } else {
                            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_a3db0af449df40be' -Arguments @{ wrAttempt = "$wrAttempt"; warmResumeMaxAttempts = "$($cfg.WarmResumeMaxAttempts)"; resumeSequence = "$($wrDec.ResumeSequence)"; failureClass = "$($wrCp.FailureClass)"; wrStep = "$wrStep"; vmName = "$VMName" })
                        }
                        if (Get-Command Send-CycleEventSafely -ErrorAction SilentlyContinue) {
                            $wrEv = New-WarmResumeEvent -GuestKey $GuestKey -VMName $VMName -SequenceName $wrDec.ResumeSequence `
                                -ResumeFromStep $wrStep -FailureClass $wrCp.FailureClass -Attempt $wrAttempt -HostPlatform $HostPlatform `
                                -CheckpointStep ([int]$wrCp.ResumeFromStep) -StepEffectSource ([string]$wrPlan.StepEffectSource)
                            Send-CycleEventSafely -EventRecord ([hashtable]$wrEv)
                        }
                        if ($managedRestore) {
                            # The next sequence removes the root record. Keep the first failure if recovery passes.
                            $ownFolder = Get-CycleGuestDataFolder -VMName $VMName
                            if ($ownFolder) {
                                $savedFailure = Join-Path $ownFolder 'failure-before-restore.json'
                                if (-not (Test-Path -LiteralPath $savedFailure)) {
                                    Copy-Item -LiteralPath (Join-Path $env:YURUNA_LOG_DIR 'last_failure.json') -Destination $savedFailure -ErrorAction Stop
                                }
                            }
                            $r = & $invokeWorkload -RestoreBaseline $wrDec.ResumeSequence
                        } else {
                            $r = & $invokeWorkload -ResumeFromSequence $wrDec.ResumeSequence -ResumeFromStep $wrStep
                        }
                        $VMName = $VMNames[$GuestKey]
                        if ($r.snapshotExpired) {
                            $wrDone = $true
                        } elseif ($r.success) {
                            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_f816107e3cf58f3b' -Arguments @{ resumeSequence = "$($wrDec.ResumeSequence)"; wrAttempt = "$wrAttempt" })
                            $wrDone = $true
                        }
                    }
                }
            }
        }
        if ($managedRestore -and $r.snapshotExpired) {
            # The policy check stops the restore before it stops the VM. Shutdown can prevent the next plan.
            Copy-FailureArtifactsToStatusLog -VMName $VMName -GuestKey $GuestKey -RepoRoot $RepoRoot -ModulesDir $ModulesDir -LogFile $LogFile
            Stop-YurunaVM -VMName $VMName -Force -Confirm:$false | Out-Null
            $state = Get-VMState -VMName $VMName
            if ($state -ne 'stopped') {
                $r = @{ success = $false; snapshotStopFailed = $true
                    errorMessage = Format-YurunaOperatorMessage -Key 'runner.operator_ef115e3df621bb89' -Arguments @{ otherVM = $VMName; message = "Get-VMState=$state" } }
            } else {
                if (Get-Command Clear-ProvenGuestAddress -ErrorAction SilentlyContinue) { Clear-ProvenGuestAddress -VMName $VMName -Confirm:$false }
                if (Get-Command Clear-HyperVKeyboard -ErrorAction SilentlyContinue) { Clear-HyperVKeyboard }
            }
        }
        if ($managedRestore -and ($r.success -or $r.snapshotExpired) -and $ownFolder) {
            # No other guest has a failure. The next failure must be the first record in the index.
            Remove-Item -LiteralPath (Join-Path $ownFolder 'last_failure.json'),
                (Join-Path (Split-Path -Parent $ownFolder) 'last_failure.json'),
                (Join-Path $env:YURUNA_LOG_DIR 'cycle_failures.json') -Force -ErrorAction SilentlyContinue
        }
        if ($r.snapshotExpired) {
            # The planner does the ownership check again before it removes the baseline.
            # Use the temporary VM name for the new installation.
            $VMNames[$GuestKey] = $buildVMName
            $IterState.RebuildsLeft = 0
            $IterState.Control = 'rebuild'
            return
        }
        Sync-RunnerStepConfig -State $cfg -ConfigPath $ConfigPath
        $StopOnFailure = $cfg.StopOnFailure; $VMStartTimeoutSeconds = $cfg.VmStartTimeoutSeconds
        if ($r.skipped) {
            Set-StepStatus -GuestKey $GuestKey -StepName "Invoke-GuestWorkloadSequence" -Status "skipped" -Skipped $true
        } elseif ($r.success) {
            Set-StepStatus -GuestKey $GuestKey -StepName "Invoke-GuestWorkloadSequence" -Status "pass"
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_f9abc9f28af5f58f' -Arguments @{ guestKey = "$GuestKey" })
        } else {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_3f4b04d4623996d5' -Arguments @{ guestKey = "$GuestKey"; errorMessage = "$($r.errorMessage)" })
            Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_229f581dd7c7aad2' -Arguments @{ directory = "$env:YURUNA_LOG_DIR" })
            Complete-GuestStepFailure -IterState $IterState -GuestKey $GuestKey -VMName $VMName -StepName 'Invoke-GuestWorkloadSequence' -ErrorMessage $r.errorMessage -HostPlatform $HostPlatform -RepoRoot $RepoRoot -ModulesDir $ModulesDir -LogFile $LogFile -StopOnFailure:$StopOnFailure -PublishSummary -SnapshotStopFailed:([bool]$r.snapshotStopFailed)
            return
        }
    }

    # --- REGION: Stop and remove this guest before starting the next
    Set-GuestStatus -GuestKey $GuestKey -Status "pass"
    Write-Output "  ${GuestKey}: PASS"
    # Guest passed -> discard the per-VM ring-buffer of pre-OCR screen
    # captures. On any prior failure path this directory is preserved
    # (Copy-FailureArtifactsToStatusLog copies it before we get here).
    # Lives inside the cycle folder; deletion here is success-cleanup
    # only -- a stuck cycle that never reaches this line leaves the
    # buffer in place for postmortem.
    $screensDir = Get-CycleScreenDir -VMName $VMName -WhatIf:$false
    if (Test-Path $screensDir) {
        Remove-Item -Path $screensDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    # Ask for the lease back while there is still a guest to ask. This is the
    # path a guest that PASSED takes, and it was the one teardown that never
    # requested a release -- so a clean cycle, the common case and the one that
    # recycles the most addresses, returned none of them. The guest's own
    # shutdown unit cannot stand in for it here: the stop below is a force-stop,
    # which no shutdown unit sees.
    $keepSnapshot = $IterState.ManagedSnapshotId -and $VMName -eq $IterState.ManagedSnapshotId
    if (-not $keepSnapshot) { $null = Invoke-GuestDhcpRelease -VMName $VMName -GuestKey $GuestKey }
    Write-Verbose "  Stopping VM '$VMName'..."
    $savedProgress = $global:ProgressPreference
    $global:ProgressPreference = 'SilentlyContinue'
    # The next cycle restores the snapshot or makes a new disk.
    try {
        Stop-YurunaVM -VMName $VMName -Force -Confirm:$false | Out-Null
        if (-not $keepSnapshot) {
            Write-Verbose "  Removing VM '$VMName'..."
            $removed = Remove-YurunaVM -VMName $VMName -Confirm:$false
        }
    } finally {
        $global:ProgressPreference = $savedProgress
    }
    # See https://yuruna.link/4213a0b3-0107
    $finalState = Get-VMState -VMName $VMName
    if (-not $keepSnapshot -and $finalState -eq 'running') {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_1ff2fa917cf9f21c' -Arguments @{ vmName = "$VMName" })
        $removed = Remove-YurunaVM -VMName $VMName -Confirm:$false
        $finalState = Get-VMState -VMName $VMName
    }
    # A stopped VM has a registration. Keep only the managed snapshot.
    $clean = if ($keepSnapshot) { $finalState -eq 'stopped' } else { $removed -and $finalState -eq 'absent' }
    if (-not $clean) {
        $err = if ($keepSnapshot) {
            Format-YurunaOperatorMessage -Key 'runner.operator_ef115e3df621bb89' -Arguments @{ otherVM = $VMName; message = "Get-VMState=$finalState" }
        } else {
            Format-YurunaOperatorMessage -Key 'runner.operator_26faefb48e0a9157' -Arguments @{ vmName = $VMName; finalState = "$finalState" }
        }
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_3d585575d8816432' -Arguments @{ guestKey = "$GuestKey"; err = "$err" })
        $IterState.OverallPassed = $false; $IterState.FailedGuest = $GuestKey; $IterState.FailedStep = "Cleanup"; $IterState.FailureMessage = $err
        Write-CycleInfraFailure -Stage 'Cleanup' -FailureClass 'provisioning_failure' -GuestKey $GuestKey -VMName $VMName -ErrorMessage $err -HostPlatform $HostPlatform
        $IterState.Control = 'break'; $script:ActiveVMName = $null; return
    }
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_9f0bfe47271a0b4b' -Arguments @{ guestKey = "$GuestKey" })
    $script:ActiveVMName = $null
}


# --- REGION: Handoff preflight and held-control barrier
# A runner chain restarted by a handoff (or a resident outer resuming
# after one) first runs one preflight cycle: its inner proves the host is
# usable from the final process ancestry, acknowledges readiness, and parks
# without git, VM, control-sweep or status-document work. The first ordinary
# cycle after that carries the barrier: before any VM mutation it adopts the
# operator's preserved pauses and holds and waits for their normal consumers.

# Operator controls that survive a handoff, reported in the readiness
# acknowledgment. break-active.json belongs to the inner that parked on it.
$script:HandoffControlName = @(
    'control.step-pause', 'control.cycle-pause', 'control.pause',
    'control.lab-hold', 'lab-hold.json', 'control.lab-hold-release', 'control.cycle-restart', 'break-active.json'
)
# The three pause flags the barrier parks on; their normal consumers are the
# status page's resume endpoints, which delete them.
$script:HandoffPauseName = @('control.cycle-pause', 'control.step-pause', 'control.pause')

function Get-YurunaHandoffInnerMode {
    <#
    .SYNOPSIS
        Which handoff role, if any, this inner plays: normal, preflight or
        barrier.
    .DESCRIPTION
        Preflight needs both YURUNA_HANDOFF_PREFLIGHT=1 and a token in
        YURUNA_HANDOFF_TOKEN; the token is validated for the inner
        role (parent is the recorded cycle worker). An invalid token is still
        preflight -- the inner then acknowledges failure instead of running an
        ordinary cycle. Barrier needs YURUNA_HANDOFF_BARRIER (the request id).
    .PARAMETER RuntimeDir
        The runtime directory.
    .OUTPUTS
        [pscustomobject] @{ Mode normal|preflight|barrier; TokenId; RequestID;
        Purpose; Token }
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$RuntimeDir = $env:YURUNA_RUNTIME_DIR)
    $out = [ordered]@{ Mode = 'normal'; TokenId = $null; RequestID = $null; Purpose = $null; Token = $null }
    $tokenID = [string]$env:YURUNA_HANDOFF_TOKEN
    if ($env:YURUNA_HANDOFF_PREFLIGHT -eq '1' -and $tokenID) {
        $out.Mode = 'preflight'
        $out.TokenId = $tokenID
        $token = if ($tokenID -notmatch '^[0-9a-f]{32}$') {
            [pscustomobject]@{ Valid = $false; Reason = 'token-mismatch'; RequestID = $null; Purpose = $null }
        } elseif (Get-Command Test-YurunaRunnerHandoffToken -ErrorAction SilentlyContinue) {
            Test-YurunaRunnerHandoffToken -TokenID $tokenID -Role inner -RuntimeDir $RuntimeDir
        } else {
            [pscustomobject]@{ Valid = $false; Reason = 'unreadable'; RequestID = $null; Purpose = $null }
        }
        $out.Token = $token
        $out.RequestID = $token.RequestID
        $out.Purpose = $token.Purpose
        return [pscustomobject]$out
    }
    if ($env:YURUNA_HANDOFF_BARRIER) {
        $out.Mode = 'barrier'
        $out.RequestID = [string]$env:YURUNA_HANDOFF_BARRIER
    }
    return [pscustomobject]$out
}

function Get-YurunaHandoffControlPresent {
    <#
    .SYNOPSIS
        The operator control files present in a runtime directory.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$RuntimeDir)
    foreach ($name in $script:HandoffControlName) {
        if (Test-Path -LiteralPath (Join-Path $RuntimeDir $name)) { $name }
    }
}

function Invoke-YurunaHandoffPreflight {
    <#
    .SYNOPSIS
        The preflight inner's one job: prove the host from the final process
        ancestry and acknowledge readiness or failure.
    .DESCRIPTION
        Bounded and nonmutating: imports the host driver, asserts the probe
        verb exists, runs Invoke-VirtualizationProbe, and writes the
        acknowledgment with the chain identities and the operator controls
        present. No git, no VM, no control sweep, no status-document write.
    .PARAMETER Mode
        Get-YurunaHandoffInnerMode output.
    .PARAMETER HostPlatform
        The detected host platform (empty when detection failed).
    .PARAMETER RepoRoot
        The checkout.
    .PARAMETER Config
        The parsed test.config.yml, or $null when it could not be read.
    .PARAMETER StepHeartbeatFile
        runner.stepHeartbeat, refreshed so the watchdog sees progress.
    .PARAMETER Deadline
        Bounds the probe.
    .PARAMETER RuntimeDir
        The runtime directory.
    .OUTPUTS
        [pscustomobject] @{ State ready|failed; FailureReason; Probe; AckWritten }
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][psobject]$Mode,
        [AllowEmptyString()][string]$HostPlatform,
        [Parameter(Mandatory)][string]$RepoRoot,
        [AllowNull()]$Config,
        [Parameter(Mandatory)][string]$StepHeartbeatFile,
        [Parameter(Mandatory)][psobject]$Deadline,
        [string]$RuntimeDir = $env:YURUNA_RUNTIME_DIR
    )
    if (Get-Command Write-RunnerPhase -ErrorAction SilentlyContinue) { Write-RunnerPhase -Phase 'handoff-preflight' }
    Write-RunnerStepHeartbeat -Path $StepHeartbeatFile
    $failure = $null
    $probe = $null
    if (-not $Mode.Token -or -not $Mode.Token.Valid) {
        $failure = 'token-invalid'
    } elseif ($null -eq $Config) {
        $failure = 'config-unreadable'
    } elseif ([string]::IsNullOrWhiteSpace($HostPlatform)) {
        $failure = 'host-type-unknown'
    } else {
        try {
            [void](Initialize-YurunaHost -RepoRoot $RepoRoot -HostPlatform $HostPlatform)
        } catch {
            Write-Verbose "Handoff preflight: host driver import failed: $($_.Exception.Message)"
            $failure = 'driver-import-failed'
        }
        if (-not $failure) {
            if (-not (Get-Command Invoke-VirtualizationProbe -ErrorAction SilentlyContinue)) {
                $failure = 'probe-unavailable'
            } else {
                $seconds = Get-YurunaDeadlineBoundedSeconds -Deadline $Deadline -Ceiling 600
                if (-not $seconds) {
                    $failure = 'probe-undetermined'
                } else {
                    try {
                        $probe = Invoke-VirtualizationProbe -TimeoutSeconds $seconds -Deadline $Deadline
                    } catch {
                        Write-Verbose "Handoff preflight: probe threw: $($_.Exception.Message)"
                        $probe = $null
                    }
                    $failure = switch ([string]$probe.state) {
                        'Responsive'   { $null }
                        'Unresponsive' { 'probe-unresponsive' }
                        default        { 'probe-undetermined' }
                    }
                }
            }
        }
    }
    $state = if ($failure) { 'failed' } else { 'ready' }
    $written = $false
    if ($Mode.TokenId -match '^[0-9a-f]{32}$' -and (Get-Command Write-YurunaRunnerReadinessAck -ErrorAction SilentlyContinue)) {
        $ack = @{
            TokenId = [string]$Mode.TokenId; Role = 'inner'; State = $state; RuntimeDir = $RuntimeDir
            PreservedControl = @(Get-YurunaHandoffControlPresent -RuntimeDir $RuntimeDir)
        }
        if ($failure) { $ack.FailureReason = $failure }
        if ($probe) { $ack.Probe = $probe }
        $written = [bool](Write-YurunaRunnerReadinessAck @ack -Confirm:$false)
    }
    if ($failure) {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.handoff_preflight_failed' -Arguments @{ reason = $failure }) -InformationAction Continue
    } else {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.handoff_preflight_ready' -Arguments @{ requestID = "$($Mode.RequestID)" }) -InformationAction Continue
    }
    return [pscustomobject]@{ State = $state; FailureReason = $failure; Probe = $probe; AckWritten = $written }
}

function Wait-YurunaHandoffRelease {
    <#
    .SYNOPSIS
        Park a preflight inner until the host-operation worker releases the runner,
        revokes the handoff, or the token expires.
    .DESCRIPTION
        A resident-outer chain returns not-parked at once: the outer that
        must verify the acknowledgment is itself waiting on this chain. A
        new-outer chain polls the gate and refreshes the step heartbeat each
        tick, so the watchdog's preamble bound never mistakes the park for a
        stall; the token's expiry bounds the wait.
    .PARAMETER TokenID
        The handoff token.
    .PARAMETER Purpose
        new-outer or resident-outer.
    .PARAMETER StepHeartbeatFile
        runner.stepHeartbeat.
    .PARAMETER ShutdownState
        Shared shutdown flag.
    .PARAMETER PollMilliseconds
        Poll interval.
    .PARAMETER RuntimeDir
        The runtime directory.
    .OUTPUTS
        [pscustomobject] @{ Outcome released|revoked|expired|shutdown|not-parked }
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$TokenID,
        [AllowEmptyString()][string]$Purpose,
        [Parameter(Mandatory)][string]$StepHeartbeatFile,
        [Parameter(Mandatory)][hashtable]$ShutdownState,
        [ValidateRange(10, 60000)][int]$PollMilliseconds = 1000,
        [string]$RuntimeDir = $env:YURUNA_RUNTIME_DIR
    )
    if ($Purpose -eq 'resident-outer') { return [pscustomobject]@{ Outcome = 'not-parked' } }
    while ($true) {
        if (Test-CycleShutdownRequested -ShutdownState $ShutdownState) { return [pscustomobject]@{ Outcome = 'shutdown' } }
        Write-RunnerStepHeartbeat -Path $StepHeartbeatFile
        $gate = Get-YurunaRunnerGateState -RuntimeDir $RuntimeDir -TokenID $TokenID
        if ($gate.State -eq 'open') { return [pscustomobject]@{ Outcome = 'released' } }
        if ($gate.State -ne 'handoff') { return [pscustomobject]@{ Outcome = 'revoked' } }
        if (-not $gate.PreflightAllowed) {
            $expired = ($null -ne $gate.ExpiresTick) -and ([Environment]::TickCount64 -ge [long]$gate.ExpiresTick)
            return [pscustomobject]@{ Outcome = $(if ($expired) { 'expired' } else { 'revoked' }) }
        }
        Start-Sleep -Milliseconds $PollMilliseconds
    }
}

function Wait-YurunaHeldControlBarrier {
    <#
    .SYNOPSIS
        Before the first VM mutation of a resumed runner chain, adopt the
        operator's preserved pauses and holds and wait until their normal
        consumers release them.
    .DESCRIPTION
        Parks while control.cycle-pause, control.step-pause or control.pause
        exists; the status page's resume endpoints delete them. A persisted
        lab hold is handed to its normal consumer, the lab-health gate, which
        re-probes, holds, honors a release and throws when the hold gives up
        (lab-exhausted); a hold the gate finds healthy is cleared the way the
        gate itself would. No pause flag is ever deleted here, and
        control.cycle-restart is left for the inner's normal startup consumer.
        The step heartbeat is refreshed on every poll.
    .PARAMETER RuntimeDir
        The runtime directory.
    .PARAMETER StepHeartbeatFile
        runner.stepHeartbeat.
    .PARAMETER ShutdownState
        Shared shutdown flag.
    .PARAMETER Config
        Parsed test.config.yml for the lab-health gate.
    .PARAMETER HostPlatform
        Host platform for the lab-health gate's failure record.
    .PARAMETER RequestID
        The host-operation request that restarted the chain.
    .PARAMETER PollDelay
        Poll delay in milliseconds for an attempt number; defaults to
        Get-PollDelayMs.
    .OUTPUTS
        [pscustomobject] @{ Held; Controls; Outcome none|released|shutdown|
        lab-exhausted; HeldSeconds }
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$RuntimeDir,
        [Parameter(Mandatory)][string]$StepHeartbeatFile,
        [Parameter(Mandatory)][hashtable]$ShutdownState,
        [AllowNull()]$Config,
        [string]$HostPlatform = '',
        [string]$RequestID = '',
        [scriptblock]$PollDelay = { param([int]$Attempt) Get-PollDelayMs -Attempt $Attempt }
    )
    $startedAt = [DateTime]::UtcNow
    $held = $false
    $controls = [System.Collections.Generic.List[string]]::new()
    $pauseRecorded = $false
    $attempt = 1
    $finish = {
        param([string]$Outcome)
        if ($pauseRecorded) { Clear-YurunaCyclePauseReached -RuntimeDir $RuntimeDir -Confirm:$false }
        $seconds = [int]([DateTime]::UtcNow - $startedAt).TotalSeconds
        if ($held -and $Outcome -eq 'released') {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.handoff_barrier_released' -Arguments @{ seconds = "$seconds" }) -InformationAction Continue
        }
        [pscustomobject]@{ Held = $held; Controls = $controls.ToArray(); Outcome = $Outcome; HeldSeconds = $seconds }
    }
    while ($true) {
        if (Test-CycleShutdownRequested -ShutdownState $ShutdownState) { return (& $finish 'shutdown') }
        Write-RunnerStepHeartbeat -Path $StepHeartbeatFile
        $pauses = @($script:HandoffPauseName | Where-Object { Test-Path -LiteralPath (Join-Path $RuntimeDir $_) })
        $labHold = Test-Path -LiteralPath (Join-Path $RuntimeDir 'control.lab-hold')
        # A restart can keep the flag. The new worker must read the inventory without changes to the VMs.
        $cycleOnly = $pauses.Count -eq 1 -and $pauses[0] -eq 'control.cycle-pause' -and -not $labHold
        if ($pauseRecorded -and -not $cycleOnly) {
            Clear-YurunaCyclePauseReached -RuntimeDir $RuntimeDir -Confirm:$false
            $pauseRecorded = $false
        }
        if ($cycleOnly -and $env:YURUNA_CYCLE_GENERATION -and -not (Test-YurunaCyclePauseReached -RuntimeDir $RuntimeDir)) {
            try {
                $stamp = Get-PauseFlagStamp -Path (Join-Path $RuntimeDir 'control.cycle-pause')
                $prefixes = Resolve-CleanupVMNamePrefix -VMStart $Config.vmStart
                if ($stamp -and $prefixes -and -not (Get-DiagnosticVMPreservation -RuntimeDir $RuntimeDir) -and
                    @(Get-VMName -Prefix $prefixes -ErrorAction Stop).Count -eq 0) {
                    $pauseRecorded = Set-YurunaCyclePauseReached -RuntimeDir $RuntimeDir -RequestedAtUtc $stamp -Confirm:$false
                }
            } catch { Write-Warning $_.Exception.Message }
        }
        if ($pauses.Count -eq 0 -and -not $labHold) {
            return (& $finish $(if ($held) { 'released' } else { 'none' }))
        }
        foreach ($name in @($pauses) + @($(if ($labHold) { 'control.lab-hold' }))) {
            if ($name -and -not $controls.Contains($name)) { $controls.Add($name) }
        }
        if (-not $held) {
            $held = $true
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.handoff_barrier_held' -Arguments @{ requestID = $RequestID; controls = ($controls -join ', ') }) -InformationAction Continue
        }
        if ($pauses.Count -gt 0) {
            Start-Sleep -Milliseconds ([int](& $PollDelay $attempt))
            $attempt++
            continue
        }
        # Only the lab hold remains: its consumer decides.
        $releaseRequested = (Get-Command Test-LabHoldReleaseRequested -ErrorAction SilentlyContinue) -and (Test-LabHoldReleaseRequested -RuntimeDir $RuntimeDir)
        if ($releaseRequested) {
            if (Get-Command Clear-LabHold -ErrorAction SilentlyContinue) { $null = Clear-LabHold -RuntimeDir $RuntimeDir -Confirm:$false }
            Start-Sleep -Milliseconds ([int](& $PollDelay $attempt))
            $attempt++
            continue
        }
        if (-not (Get-Command Invoke-LabHealthGate -ErrorAction SilentlyContinue)) {
            Start-Sleep -Milliseconds ([int](& $PollDelay $attempt))
            $attempt++
            continue
        }
        try {
            $gate = Invoke-LabHealthGate -Label 'handoff-resume' -Stage 'handoff-resume' -Config $Config -HostPlatform $HostPlatform
        } catch {
            if ($_.Exception.Data -and $_.Exception.Data['YurunaLabDependencyDown']) { return (& $finish 'lab-exhausted') }
            throw
        }
        if (-not ($gate -and $gate.Held) -and (Test-Path -LiteralPath (Join-Path $RuntimeDir 'control.lab-hold')) -and
            (Get-Command Clear-LabHold -ErrorAction SilentlyContinue)) {
            $null = Clear-LabHold -RuntimeDir $RuntimeDir -Confirm:$false
        }
    }
}

function Test-YurunaRunnerCycleGate {
    <#
    .SYNOPSIS
        An inner cycle's gate site: $true when the cycle may proceed; when a
        host operation holds spawns, write runner.gate-held.json for the
        cycle worker, log, and return $false before any change.
    .PARAMETER Site
        The site name (cycle-start, git-pull, cycle-start-sweep).
    .PARAMETER RuntimeDir
        The runtime directory.
    .OUTPUTS
        [bool]
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Site,
        [string]$RuntimeDir = $env:YURUNA_RUNTIME_DIR
    )
    if (-not $RuntimeDir) { return $true }
    $gate = if (Get-Command Get-YurunaRunnerGateState -ErrorAction SilentlyContinue) {
        Get-YurunaRunnerGateState -RuntimeDir $RuntimeDir
    } else {
        [pscustomobject]@{ SpawnAllowed = $false; RequestID = $null; State = 'unknown'; Reason = 'gate-unavailable' }
    }
    if ($gate.SpawnAllowed) { return $true }
    $ownStart = $null
    try { $ownStart = ([DateTimeOffset](Get-Process -ID $PID).StartTime.ToUniversalTime()).ToUnixTimeMilliseconds() } catch { $ownStart = $null }
    $parentPid = $null
    try { $parentPid = (Get-Process -ID $PID).Parent.Id } catch { $parentPid = $null }
    $sidecar = [ordered]@{
        schemaVersion        = 1
        requestId            = $gate.RequestID
        site                 = $Site
        innerPid             = $PID
        innerStartTimeUnixMs = $ownStart
        innerParentPid       = $parentPid
        observedUtc          = [DateTime]::UtcNow.ToString('o')
    }
    $sidecarPath = Join-Path $RuntimeDir 'runner.gate-held.json'
    if (Get-Command Write-YurunaStateFileJson -ErrorAction SilentlyContinue) {
        $null = Write-YurunaStateFileJson -Path $sidecarPath -InputObject $sidecar -Confirm:$false
    } else {
        try { [System.IO.File]::WriteAllText($sidecarPath, ($sidecar | ConvertTo-Json -Compress)) } catch {
            Write-Verbose "runner.gate-held.json not written: $($_.Exception.Message)"
        }
    }
    Write-Information (Format-YurunaOperatorMessage -Key 'runner.runner_gate_site_held' -Arguments @{ site = $Site; requestID = "$($gate.RequestID)"; state = "$($gate.State)" }) -InformationAction Continue
    if (Get-Command Write-InnerLog -ErrorAction SilentlyContinue) { Write-InnerLog "runner gate held the cycle at $Site ($($gate.State))" }
    return $false
}

Export-ModuleMember -Function `
    Write-InnerLog, Convert-LocalRepoUrlToPath, `
    Write-UncommittedChangesWarning, Assert-CachingProxyServiceStillReachable, `
    Get-RunnerReloadableConfig, New-RunnerConfigState, Sync-RunnerCycleConfig, `
    Sync-RunnerStepConfig, `
    Resolve-RunnerLogLevel, Copy-FailureArtifactsToStatusLog, Save-SerialConsoleKernelFault, Invoke-RunnerInnerCycle, `
    Write-CycleInfraFailure, Save-CycleHostDiagnostic, Get-YurunaHandoffInnerMode, Invoke-YurunaHandoffPreflight, `
    Wait-YurunaHandoffRelease, Wait-YurunaHeldControlBarrier, Test-YurunaRunnerCycleGate, `
    Test-RunnerHypervisorControlGate, Invoke-RunnerTempHousekeeping, Invoke-CycleProjectRefresh, Test-CycleHostNetworkDegraded, `
    Invoke-CycleHostNetworkGate, Invoke-CycleServiceVMRestore, Invoke-CycleExternalSwitchRepair, Invoke-CycleCachingProxyGate
