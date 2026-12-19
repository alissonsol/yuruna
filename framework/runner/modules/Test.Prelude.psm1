<#PSScriptInfo
.VERSION 2026.12.18
.GUID 421b40b9-fcaf-4a1a-bb31-9464b1ad442a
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

# Cross-entry-point prelude. See ../../../docs/test-harness.md#entry-points
# for the shared path bundle and the 0/1 exit-code contract. -- Test.Prelude.psm1

Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Common.psm1') -Function Test-YurunaCanPrompt -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Configuration.psm1') -Global -DisableNameChecking
function Initialize-YurunaEntryPoint {
    <#
    .SYNOPSIS
        Return the canonical path bundle for any entry-point script.
    .PARAMETER ScriptRoot
        Caller passes $PSScriptRoot verbatim.
    .PARAMETER InsideSubfolder
        Use this switch for a command in a subdirectory of operate/ or a worker in framework/runner/modules/.
    .PARAMETER ConfigPath
        Optional override; when null, the path an entry point that started this
        one published in YURUNA_CONFIG_PATH, else config/current/test.config.yml
        under the checkout.
    .OUTPUTS
        [ordered]@{ TestRoot; RepoRoot; ModulesDir; SequencesDir; StatusDir; ConfigPath }
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][string]$ScriptRoot,
        [switch]$InsideSubfolder,
        [string]$ConfigPath
    )
    $base = if ($InsideSubfolder) { Split-Path -Parent $ScriptRoot } else { $ScriptRoot }
    $repoRoot = Split-Path -Parent $base
    if ((Split-Path -Leaf $base) -eq 'runner') {
        $repoRoot = Split-Path -Parent $repoRoot
    }
    $testRoot = Join-Path $repoRoot 'framework/runner'
    $modulesDir = Join-Path $testRoot 'modules'
    $sequencesDir = Join-Path $testRoot 'sequences'
    $statusDir    = Join-Path $testRoot 'status'
    $ConfigPath = Get-YurunaConfigPath -ID test-config -RepoRoot $repoRoot -Path $ConfigPath
    $env:YURUNA_ROOT = $repoRoot
    return [ordered]@{
        TestRoot     = $testRoot
        RepoRoot     = $repoRoot
        ModulesDir   = $modulesDir
        SequencesDir = $sequencesDir
        StatusDir    = $statusDir
        ConfigPath   = $ConfigPath
    }
}

# See https://yuruna.link/4213a0b3-00d1
$script:ExitOk        = 0
$script:ExitFailure   = 1
$script:ExitCannotRun = 2

function Get-EntryPointExitCode {
    <#
    .SYNOPSIS
        Return the canonical exit code for 'Ok' (0), 'Failure' (1) or
        'CannotRun' (2).
    .DESCRIPTION
        Centralized so a change to the contract lands in one place.

        'CannotRun' is for a gate that could not produce a verdict: its
        input, tool or environment is missing. It is distinct from
        'Failure', which means the gate ran and found a defect.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][ValidateSet('Ok','Failure','CannotRun')][string]$Outcome
    )
    switch ($Outcome) {
        'Ok'        { return $script:ExitOk }
        'CannotRun' { return $script:ExitCannotRun }
        default     { return $script:ExitFailure }
    }
}

function Initialize-YurunaEntryPointModuleSet {
    <#
    .SYNOPSIS
        Import the canonical module set for an entry-point kind.
    .DESCRIPTION
        Each of the four entry points (Outer = Start-TestRunner.ps1,
        Inner = Invoke-InnerRunner.ps1, Project = Invoke-ProjectCycle.ps1,
        Sequence = Debug-TestSequence.ps1) would otherwise hand-roll its own
        Import-Module sequence (6-13 lines per script), which drifts
        whenever a new module lands. Centralizing the lists here makes
        adding a new shared module one edit, not four.

        Entry points still issue their own Import-Module calls for
        modules outside the shared core (e.g. host-service-only helpers,
        per-host drivers). The "shared core" here is the set of modules
        that every entry point of the same kind loads.

        -Global -Force is applied so re-running the function across
        cycle boundaries refreshes mid-run git-pull'd code changes.
    .PARAMETER For
        Which entry-point kind is calling: Outer, Inner, Project, Sequence,
        HostService, CachingProxyService, PoolAdmin, Repair (the
        host-repair entry point and its worker, which must not load the
        outer runner's tree-kill helpers), HostUpdateController (the host
        controller, from its snapshot) or HostUpdate (a host update's step
        child and the host command).
    .PARAMETER ModulesDir
        Absolute path to framework/runner/modules/. Caller passes
        $paths.ModulesDir from Initialize-YurunaEntryPoint.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions',
        '', Justification = 'Module-import side effects only; the operator has no -WhatIf intent here.')]
    param(
        [Parameter(Mandatory)][ValidateSet('Outer','Inner','Project','Sequence','HostService','CachingProxyService','PoolAdmin','Repair','HostUpdateController','HostUpdate')][string]$For,
        [Parameter(Mandatory)][string]$ModulesDir
    )
    # Canonical per-kind module lists. Order matters where a downstream
    # module depends on an upstream one being already loaded with -Global
    # (e.g. Test.HostContract imports Test.VMUtility as a side effect; later
    # callers expect Test.VMUtility's exports to be in scope).
    $sets = @{
        Outer    = @(
            'Test.SingleInstance.psm1', 'Test.HostContract.psm1', 'Test.YurunaDirectory.psm1',
            'Test.Config.psm1', 'Test.InnerSpawn.psm1',
            # Test.LogLevel: the outer processes apply -LogLevel to themselves
            # and publish it to the jobs and workers they start. Test.Performance: the
            # resident times each cycle and failure pause (phase rows).
            'Test.LogLevel.psm1', 'Test.Performance.psm1',
            'Test.ConfigPreflight.psm1', 'Test.Capability.psm1',
            # Test.RunnerElevation: the launch-time sudo contract the outer
            # asserts before its first spawn. Outer-only on purpose -- the
            # inner must never re-open the question mid-cycle, where there is
            # nobody to answer. Leaf; resolves sudo/id at call time.
            'Test.RunnerElevation.psm1',
            # See https://yuruna.link/4213a0b3-00d2
            'Test.FailureTaxonomy.psm1', 'Test.EventSchema.psm1', 'Test.StateFile.psm1',
            'Test.Log.psm1', 'Test.Recovery.psm1', 'Test.RunnerState.psm1',
            # Watchdog + outer-loop body live in their own modules so
            # the Start-Job heartbeat watcher and the cycle dispatcher
            # are unit-testable independent of Start-TestRunner.ps1.
            # Test.RunnerWatchdog before Test.OuterRunner because
            # Start-OuterRunner calls Start-Watchdog / Stop-Watchdog
            # at the cycle boundary. Test.OuterLog carries the outer.log
            # writer the loop re-exports, so it loads first.
            'Test.OuterLog.psm1', 'Test.RunnerWatchdog.psm1',
            # The recovery contract owns the cycle outcome record and the typed
            # result; the ledger, the probes the failure pause consults and the
            # repairs registered on the ledger sit above it. All four load before
            # the loop that calls them, and after Test.Log so the events they emit
            # have a writer.
            'Test.RecoveryContract.psm1', 'Test.RecoveryLedger.psm1', 'Test.RecoveryProbe.psm1', 'Test.RecoveryActions.psm1',
            'Test.OuterRunner.psm1',
            # Test.PoolSync: the optional, default-off pool-configuration PULL the outer
            # loop calls (Get-Command-gated) at each cycle start. Leaf; loaded so
            # Start-OuterRunner resolves Sync-YurunaPoolConfiguration /
            # Resolve-YurunaPoolConfiguredState when a pool is configured.
            'Test.PoolSync.psm1'
        )
        Inner    = @(
            # See https://yuruna.link/4213a0b3-00d3
            'Test.SingleInstance.psm1', 'Test.YurunaDirectory.psm1', 'Test.Backoff.psm1',
            # Test.ConfigPreflight owns the cycle-start gate. The inner runs the
            # cycle's only Test-RunnerConfig.ps1 preflight, so the module has to be in
            # the bootstrap set rather than reached transitively.
            'Test.ConfigPreflight.psm1',
            # Test.Config supplies the config readers plus
            # Resolve-CleanupVMNamePrefix, which the cycle-start and teardown
            # sweeps call to decide which VM names are disposable. The inner
            # loop resolves that set on every cycle, so the module has to be
            # in this set rather than reached transitively.
            'Test.Config.psm1',
            # Test.TemplateReconciliation (test.config.yml <-> template overlay) is leaf
            # apart from Get-EntryPointExitCode (Test.Prelude, always loaded)
            # and powershell-yaml; loaded early so the cycle-start
            # cycle-start reconciliation resolves the registered policy.
            'Test.TemplateReconciliation.psm1',
            # Test.InnerRunner holds the inner runner's per-cycle helpers
            # (Write-InnerLog, working-tree-drift guard, caching-proxy-service
            # reachability probe). Leaf at load time; its functions resolve
            # git / sockets / env at call time.
            'Test.InnerRunner.psm1',
            # Test.RunnerHeartbeat: the thread pool runner.heartbeat timer
            # (compiled C# helper). Leaf; the [type] guard makes the per-cycle
            # -Force re-import a no-op.
            'Test.RunnerHeartbeat.psm1',
            'Test.Extension.psm1', 'Test.HostContract.psm1', 'Test.Status.psm1',
            # Test.ExtensionService + Test.LabHealth: the lab-health gate the
            # orchestrator and the sequence engine hold on. The gate derives its
            # probe set from every area's service manifest, so the manifest
            # reader has to be loaded with it -- absent, the gate finds no areas
            # and silently never holds.
            'Test.ExtensionService.psm1', 'Test.LabHealth.psm1',
            'Test.Notify.psm1', 'Test.Provenance.psm1',
            'Test.GuestStartup.psm1', 'Test.GuestWorkload.psm1',
            # Order: Test.EventSchema + Test.StateFile before Test.Log so
            # Send-CycleEventSafely finds Get-CycleEventSchemaViolation and the
            # `.incomplete` marker write resolves Write-YurunaStateFileJson
            # at module-load time; Test.Recovery + Test.Remediation +
            # Test.RunnerState after Test.Log so their module-load Send-
            # CycleEventSafely calls resolve cleanly. Test.SnapshotManifest
            # depends on Test.StateFile; Test.LogRotation is leaf.
            'Test.FailureTaxonomy.psm1', 'Test.EventSchema.psm1', 'Test.StateFile.psm1', 'Test.Log.psm1',
            'Test.Recovery.psm1', 'Test.Remediation.psm1', 'Test.RunnerState.psm1',
            # The checkout, admission and replay steps every entry point shares.
            'Test.RecoveryContract.psm1',
            # Test.GuestQuarantine (circuit breaker): the runner's guest-loop
            # skip-gate + outcome-register. Leaf; its Send-CycleEventSafely /
            # Write-YurunaStateFileJson calls resolve at runtime and are
            # Get-Command-guarded, so it loads cleanly after Test.Log/StateFile.
            'Test.GuestQuarantine.psm1',
            # Test.WarmResume: the warm-resume decision core + checkpoint reader
            # + warm_resume event builder the runner's workload-retry loop calls.
            # Leaf; Send-CycleEventSafely is resolved by the runner, not here.
            'Test.WarmResume.psm1',
            'Test.SnapshotManifest.psm1', 'Test.LogRotation.psm1',
            'Test.SequencePlanner.psm1',
            # Test.SequenceRunner: chain planning + execution (Resolve-TestSequencePlan,
            # Invoke-TestSequenceChain). Test.Orchestrator calls both, so it must load
            # first. Standalone Debug-TestSequence.ps1 imports it explicitly; the Inner path
            # relies on this set, so omitting it fails the orchestrator's guest run.
            'Test.SequenceRunner.psm1',
            # Test.Orchestrator: runs an orchestration top-level (InvokeTestSequence
            # steps) as one cycle. The runner dispatches a test.runner.yml
            # orchestration entry to Invoke-OrchestrationSequence; leaf at load
            # time (its callees resolve at runtime), so it loads after the planner.
            'Test.Orchestrator.psm1',
            'Test.CachingProxy.psm1', 'Test.CachingProxyLock.psm1', 'Test.Performance.psm1',
            # Test.ServiceGuest: the service-VM roster + the cycle-start restore that
            # starts a service left registered-but-stopped by a host reboot. Leaf
            # at load time -- it resolves the per-host VM contract by name at CALL
            # time, so loading it here (before Initialize-YurunaHost) is correct.
            'Test.ServiceGuest.psm1',
            'Test.HostIO.psm1', 'Test.Capability.psm1',
            # Test.PoolPlanner: reads runtime/pool.manifest.json (the pool's
            # framework and project repositories) for the inner runner. After
            # Test.SequencePlanner (Get-PoolProjectTestDir uses Get-CycleConfigPath
            # when it is loaded); leaf at load time.
            'Test.PoolPlanner.psm1',
            'Test.KeyCodeRegistry.psm1', 'Test.Transport.psm1',
            # Paired registry + bounded recovery primitives: Repair-VncConnection
            # (clear a stale cached VNC handle so the next keystroke send
            # re-handshakes) and Repair-ScreenshotRing (clear a VM's frame ring
            # after a cold recovery). Loaded so Wait-ForText's no-text self-heal
            # and the cold recovery can reach them and the capability banner can
            # show which hosts have a reconnect provider.
            'Test.VncProvider.psm1', 'Test.ScreenshotProvider.psm1'
        )
        Project  = @(
            'Test.Config.psm1', 'Test.YurunaDirectory.psm1',
            'Test.ConfigPreflight.psm1', 'Test.HostContract.psm1', 'Test.InnerSpawn.psm1',
            # Test.SingleInstance lets Assert-NoOtherRunner see runner.pid so
            # an Invoke-ProjectCycle run refuses to race a live Start-TestRunner
            # instead of silently overlapping it on the same runtime dir.
            'Test.SingleInstance.psm1',
            # See https://yuruna.link/4213a0b3-00d4
            'Test.Recovery.psm1',
            # The checkout step and the typed result this entry point records.
            'Test.RecoveryContract.psm1'
        )
        Sequence = @(
            'Test.LogLevel.psm1', 'Test.Config.psm1', 'Test.Action.psm1',
            'Test.HostIO.psm1', 'Test.HostContract.psm1',
            # Test.SingleInstance is loaded so Assert-NoOtherRunner can read
            # runner.pid + runner.start and refuse the run if a real
            # Start-TestRunner already owns the runtime dir. Outer-runner
            # takeover semantics live in the caller; this entry point only
            # uses the read side of the contract.
            'Test.SingleInstance.psm1',
            'Test.FailureTaxonomy.psm1', 'Test.EventSchema.psm1', 'Test.StateFile.psm1',
            'Test.Log.psm1', 'Test.Remediation.psm1',
            # The checkout and admission steps and the typed result this entry
            # point records.
            'Test.RecoveryContract.psm1',
            'Test.SnapshotManifest.psm1', 'Test.LogRotation.psm1',
            'Test.Backoff.psm1',
            # The lab-health gate, with the manifest reader it derives its probe
            # set from. Loaded here so a Debug-TestSequence run holds on a lab
            # service the same way a runner cycle does -- an operator debugging
            # a sequence is the person least helped by a step that fails on a
            # service that is merely being rebuilt.
            'Test.Extension.psm1', 'Test.ExtensionService.psm1', 'Test.LabHealth.psm1',
            # Test.Status is loaded so Debug-TestSequence can register the run
            # as its own cycle in status.json (otherwise the dashboard's
            # cycle history skips Debug-TestSequence runs and break-active.json
            # has no live cycle to anchor the Continue button to).
            'Test.Status.psm1',
            # Test.Recovery archives any stale break-active.json left
            # behind by a prior Debug-TestSequence / Start-TestRunner that
            # crashed mid-break. Without this sweep, the new run inherits
            # the parked breakpoint state and the status UI keeps showing
            # the stale Continue button.
            'Test.Recovery.psm1',
            # Test.Performance must be loaded wherever Invoke-Sequence runs: its
            # perf calls are Get-Command-guarded, so an absent module is not
            # an error, it is a silently unmeasured run. That covers both
            # shapes of a Debug-TestSequence process -- a standalone run opening
            # its own perf cycle, and a nested one (a host action re-entering
            # us in a child pwsh) adopting the owner's published cycle handle.
            'Test.Performance.psm1',
            'Test.SequenceEngine.psm1', 'Test.SequencePlanner.psm1',
            'Test.YurunaDirectory.psm1', 'Test.OcrEngine.psm1',
            'Test.Tesseract.psm1', 'Test.ConfigPreflight.psm1',
            # Bounded recovery primitives reached by Wait-ForText's no-text
            # self-heal (Repair-VncConnection) and the cold recovery
            # (Repair-ScreenshotRing).
            'Test.VncProvider.psm1', 'Test.ScreenshotProvider.psm1'
        )
        HostService = @(
            # See https://yuruna.link/4213a0b3-00d5
            'Test.YurunaDirectory.psm1', 'Test.VMUtility.psm1',
            'Test.CachingProxy.psm1', 'Test.PortOwner.psm1',
            'Test.HostContract.psm1'
        )
        CachingProxyService = @(
            # See https://yuruna.link/4213a0b3-00d6
            'Test.VMUtility.psm1', 'Test.CachingProxy.psm1', 'Test.CachingProxyLock.psm1',
            'Test.HostContract.psm1'
        )
        PoolAdmin = @(
            # The pool administrator CLI (New-Pool / Add-PoolMembership / ... / Test-PoolConfiguration):
            # Test.YurunaDirectory for the runtime dir (default clone path),
            # Test.ConfigValidator for Test-AgainstSchema (it pulls Test.Output +
            # Test.HostGit), and Test.PoolSync for Get-YurunaPoolConfig + the
            # bounded, credential-prompt-proof Invoke-PoolSyncGit the CLI shares.
            'Test.YurunaDirectory.psm1', 'Test.Config.psm1',
            'Test.ConfigValidator.psm1', 'Test.PoolSync.psm1', 'Test.PoolAdmin.psm1'
        )
        # The host-repair entry point and its worker. Dependencies before
        # dependents. Test.OuterRunner is deliberately absent: it brings
        # the cycle kills, the unpruned tree kill a repair must never reach.
        # So are Test.Log, Test.EventSchema and Test.SequenceFailureState -- the
        # worker writes no cycle events and no last_failure.json -- and
        # Test.ExtensionService, which Test.ServiceGuest and Test.ServiceCensus
        # import themselves.
        Repair = @(
            'Test.HostContract.psm1', 'Test.YurunaDirectory.psm1', 'Test.Config.psm1', 'Test.StateFile.psm1', 'Test.OuterLog.psm1',
            'Test.SingleFlightLock.psm1', 'Test.CriticalRecord.psm1', 'Test.SingleInstance.psm1', 'Test.InnerSpawn.psm1',
            'Test.Recovery.psm1', 'Test.ServiceCensus.psm1', 'Test.ServiceGuest.psm1', 'Test.HostOperationJournal.psm1', 'Test.HostRepair.psm1'
        )
        # The controller uses a private snapshot of framework/automation/,
        # framework/runner/modules/, the generated PowerShell catalogs and
        # selected files. The snapshot excludes framework/host/, so the controller
        # does not load the host driver through Test.HostContract. Like Repair,
        # the controller omits the process termination functions of the outer
        # runner.
        HostUpdateController = @(
            'Test.YurunaDirectory.psm1', 'Test.StateFile.psm1', 'Test.SingleFlightLock.psm1', 'Test.CriticalRecord.psm1', 'Test.InnerSpawn.psm1',
            'Test.SingleInstance.psm1', 'Test.DiagnosticPreservation.psm1', 'Test.HostOperationJournal.psm1', 'Test.HostUpdate.psm1'
        )
        # A host update's step child and the host command: the Repair set
        # plus the runner's elevation check and the controller library.
        HostUpdate = @(
            'Test.HostContract.psm1', 'Test.YurunaDirectory.psm1', 'Test.Config.psm1', 'Test.StateFile.psm1', 'Test.OuterLog.psm1',
            'Test.SingleFlightLock.psm1', 'Test.CriticalRecord.psm1', 'Test.SingleInstance.psm1', 'Test.InnerSpawn.psm1',
            'Test.Recovery.psm1', 'Test.ServiceCensus.psm1', 'Test.ServiceGuest.psm1', 'Test.HostOperationJournal.psm1', 'Test.HostRepair.psm1',
            'Test.RunnerElevation.psm1', 'Test.DiagnosticPreservation.psm1', 'Test.HostUpdate.psm1'
        )
    }
    # Report a missing dependency before starting the import loop, so the
    # entry point stops here without partially importing the module set.
    foreach ($modName in $sets[$For]) {
        $modPath = Join-Path $ModulesDir $modName
        if (-not (Test-Path -LiteralPath $modPath)) {
            throw (Format-YurunaOperatorMessage -Key 'runner.entry_point_module_missing' -Arguments @{ modName = "$modName"; modPath = "$modPath"; for = "$For" })
        }
    }
    foreach ($modName in $sets[$For]) {
        Import-Module -Name (Join-Path $ModulesDir $modName) -Global -Force -DisableNameChecking -Verbose:$false
    }
}

function Wait-WithProgress {
    <#
    .SYNOPSIS
        Wait up to a deadline, drawing one updating Write-Progress bar
        instead of per-tick scroll output. Optional check script block
        breaks the loop early on truthy return.
    .DESCRIPTION
        Replaces the "Start-Sleep + periodic Write-Output 'still waiting'"
        idiom. The progress bar updates every $PollSeconds and is
        dismissed (-Completed) on every exit path (success, timeout,
        thrown error). Write-Progress is wrapped in try/catch so the
        loop keeps polling silently on hosts that can't render a bar
        (SetCursorPosition throws on tmux/sshd PTYs without TERM); the
        post-loop result still tells the caller whether the wait
        succeeded.

        If $Test is supplied, it is invoked once per poll tick. Any
        truthy return ends the wait and is returned to the caller.
        Exceptions inside $Test are swallowed (treated as "not done")
        so a transient probe failure doesn't abort the wait.
    .PARAMETER Activity
        Bar title (e.g. "Host service", "inter-cycle delay").
    .PARAMETER TotalSeconds
        Maximum time to wait. <= 0 returns $null immediately.
    .PARAMETER PollSeconds
        Sleep between iterations + how often the bar updates. Default 1.
    .PARAMETER Test
        Optional script block evaluated at the TOP of each iteration;
        return any truthy value to exit the wait early. Whatever it
        returns is what Wait-WithProgress returns to the caller.
    .PARAMETER ID
        Progress -ID (lets a caller own a dedicated row when nested
        progress bars are in play). Default 0.
    .OUTPUTS
        The truthy value returned by $Test on early exit, or $null
        when the deadline elapsed without $Test ever returning truthy.
        When no $Test is supplied the wait always returns $null after
        $TotalSeconds (timed-sleep mode).
    #>
    [CmdletBinding()]
    [OutputType([object])]
    param(
        [Parameter(Mandatory)][string]$Activity,
        [Parameter(Mandatory)][int]$TotalSeconds,
        [int]$PollSeconds = 1,
        [scriptblock]$Test,
        [int]$ID = 0
    )
    if ($TotalSeconds -le 0) { return $null }
    if ($PollSeconds  -le 0) { $PollSeconds = 1 }

    $showProgress = Test-YurunaCanPrompt
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $result   = $null
    try {
        while ($clock.Elapsed.TotalSeconds -lt $TotalSeconds) {
            if ($Test) {
                $r = $null
                try { $r = & $Test } catch { $r = $null }
                if ($r) { $result = $r; break }
            }
            if ($showProgress) {
                $elapsedSeconds   = [int]$clock.Elapsed.TotalSeconds
                $remainingSeconds = [math]::Max(0, $TotalSeconds - $elapsedSeconds)
                $pct          = [math]::Min(100, [math]::Max(0, [int](($elapsedSeconds * 100) / $TotalSeconds)))
                try {
                    Write-Progress -ID $ID -Activity $Activity `
                        -Status (Format-YurunaOperatorMessage -Key 'runner.operator_c28443177bbd5207' -FormatValues ($remainingSeconds, $TotalSeconds) -FormatBindings @{ remainingSeconds = '0'; totalSeconds = '1' }) `
                        -PercentComplete $pct -SecondsRemaining $remainingSeconds
                } catch { $null = $_ }
            }
            $sleepMs = [int][math]::Max(0, [math]::Min($PollSeconds * 1000, ($TotalSeconds - $clock.Elapsed.TotalSeconds) * 1000))
            if ($sleepMs -gt 0) { Start-Sleep -Milliseconds $sleepMs }
        }
    } finally {
        if ($showProgress) {
            try { Write-Progress -ID $ID -Activity $Activity -Completed } catch { $null = $_ }
        }
    }
    return $result
}

function Initialize-SequenceEngineRegistry {
    <#
    .SYNOPSIS
        Reset the per-shell sequence-action + host-I/O registries and
        repopulate the action registry from Test.SequenceEngine.psm1.
    .DESCRIPTION
        Debug-TestSequence is the only entry point that can be re-invoked
        inside the same shell. The `$global:` registry anchors that
        protect built-in handlers from `-Force` re-imports also keep
        stale extension registrations alive across runs, so a renamed
        verb today could be silently shadowed by a "myCustomAction"
        registered yesterday in the same pwsh.
        Clear-SequenceAction + Clear-HostIOProvider wipe the registries;
        re-importing Test.SequenceEngine.psm1 re-runs its module-load body,
        which re-registers `retry` / `recoverFromSnapshot` AND triggers
        Test.SequenceHandler.psm1 to register every other built-in verb
        (waitForText, passwdPrompt, fetchAndExecute, ...). Without the
        re-import the engine's per-step lookup fails with
        "Unknown action 'retry' -- treating as failure." on the first
        verb of the chain.
        Host I/O providers are re-registered later via
        Initialize-YurunaHost (per-host Test.HostIO.<Host>.psm1 loads
        there), so Clear-HostIOProvider does not need a matching
        refresh here.
    .PARAMETER ModulesDir
        Absolute path to framework/runner/modules/. Caller passes
        $paths.ModulesDir from Initialize-YurunaEntryPoint.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions',
        '', Justification = 'ShouldProcess gates each registry write; this attribute is for the wrapper.')]
    param(
        [Parameter(Mandatory)][string]$ModulesDir
    )
    if (-not $PSCmdlet.ShouldProcess((Format-YurunaOperatorMessage -Key 'runner.operator_5dcd5b979f692173'), 'Reset + repopulate')) { return }
    Clear-SequenceAction -Confirm:$false
    Clear-HostIOProvider -Confirm:$false
    Import-Module -Name (Join-Path $ModulesDir 'Test.SequenceEngine.psm1') `
        -Global -Force -DisableNameChecking -Verbose:$false
}

function Assert-NoOtherRunner {
    <#
    .SYNOPSIS
        Return $false (and print a banner) when a live Start-TestRunner
        already owns runner.pid in the given runtime dir, another live
        one-shot run holds its lease, or a host operation holds this host's
        runner.
    .DESCRIPTION
        Start-TestRunner ([operate/Start-TestRunner.ps1](../../../operate/Start-TestRunner.ps1))
        owns runner.pid for its whole lifetime and takes over an
        OtherRunner via Stop-StaleRunner. The dev / project entry
        points (Debug-TestSequence, Invoke-ProjectCycle) need the opposite
        contract: refuse to start so they do not interfere with a
        cycle in progress, or with a host operation that is holding every
        runner spawn.

        The banner goes to the Information stream, so the success stream
        carries exactly one [bool] and `-not (Assert-NoOtherRunner ...)`
        means what it says; a banner on the success stream would turn the
        result into a nonempty array that no caller could refuse on.
    .OUTPUTS
        [bool] $true when the runtime dir is unowned or owned by us and no
        host operation holds the runner; $false otherwise (caller should exit).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$RuntimeDir,
        [Parameter(Mandatory)][string]$CallerName
    )
    if (Get-Command Get-YurunaRunnerGateState -ErrorAction SilentlyContinue) {
        $gate = Get-YurunaRunnerGateState -RuntimeDir $RuntimeDir
        if (-not $gate.SpawnAllowed) {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.no_other_runner_gate_held' -Arguments @{
                callerName = "$CallerName"; requestID = "$($gate.RequestID)"; state = "$($gate.State)" }) -InformationAction Continue
            return $false
        }
    } else {
        Write-Verbose "$CallerName : Test.SingleInstance not loaded; skipping the runner gate check."
    }
    if (-not (Get-Command Get-RunnerInstanceState -ErrorAction SilentlyContinue)) {
        Write-Verbose "$CallerName : Test.SingleInstance not loaded; skipping no-other-runner check."
        return $true
    }
    if (Get-Command Get-YurunaOneShotLeaseState -ErrorAction SilentlyContinue) {
        $lease = Get-YurunaOneShotLeaseState -RuntimeDir $RuntimeDir
        if ($lease.State -eq 'Held') {
            Write-Information (Format-YurunaOperatorMessage -Key 'runner.oneshot_lease_held' -Arguments @{
                callerName = "$CallerName"; pid = "$($lease.Pid)"; leasePath = "$($lease.PidFile)" }) -InformationAction Continue
            return $false
        }
    }
    $runnerPidFile   = Join-Path $RuntimeDir 'runner.pid'
    $runnerStartFile = Join-Path $RuntimeDir 'runner.start'
    $state = Get-RunnerInstanceState -RunnerPidFile $runnerPidFile -RunnerStartFile $runnerStartFile
    if ($state.status -ne 'OtherRunner') { return $true }
    foreach ($line in @(
        ''
        '========'
        (Format-YurunaOperatorMessage -Key 'runner.operator_5375f3983fa12ae6')
        "  PID:    $($state.pid)"
        (Format-YurunaOperatorMessage -Key 'runner.operator_225c9051c6604c3b' -Arguments @{ callerName = "$CallerName" })
        (Format-YurunaOperatorMessage -Key 'runner.operator_bc15af7415320b3e')
        (Format-YurunaOperatorMessage -Key 'runner.operator_134f1bf954b9d352')
        '========'
    )) {
        Write-Information $line -InformationAction Continue
    }
    return $false
}

function Initialize-YurunaOneShotEntryPoint {
    <#
    .SYNOPSIS
        Claim the runtime for a one-shot entry point before it changes anything.
    .DESCRIPTION
        Publishes the runtime and log directories, takes the one-shot lease,
        then runs Assert-NoOtherRunner. The lease comes first: a Start-TestRunner
        writes runner.pid and then reads the lease, so of two starts at the same
        moment at least one sees the other. A refusal releases the lease again.
        Invoke-ProjectCycle and Debug-TestSequence call this before their first
        side effect (the checkout swap, the host-service restart, VM work), and
        release the lease with Exit-YurunaOneShotLease in a finally block.
    .PARAMETER CallerName
        The entry point, for the refusal banner.
    .OUTPUTS
        [bool] $false when the caller must stop.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$CallerName)
    if (-not $PSCmdlet.ShouldProcess($CallerName, (Format-YurunaOperatorMessage -Key 'runner.oneshot_lease_take_action'))) { return $false }
    $null = Initialize-YurunaRuntimeDir
    $null = Initialize-YurunaLogDir
    $runtimeDir = $env:YURUNA_RUNTIME_DIR
    $leased = $false
    if (Get-Command Enter-YurunaOneShotLease -ErrorAction SilentlyContinue) {
        $lease = Enter-YurunaOneShotLease -RuntimeDir $runtimeDir -Confirm:$false
        if (-not $lease.Acquired) {
            $refusal = @{ callerName = "$CallerName"; pid = "$($lease.Pid)"; leasePath = "$($lease.PidFile)" }
            $refusalKey = 'runner.oneshot_lease_held'
            if ($lease.State -eq 'Unknown') { $refusalKey = 'runner.oneshot_lease_unknown'; $refusal.reason = "$($lease.Reason)" }
            Write-Information (Format-YurunaOperatorMessage -Key $refusalKey -Arguments $refusal) -InformationAction Continue
            return $false
        }
        $leased = $true
    }
    if (-not (Assert-NoOtherRunner -RuntimeDir $runtimeDir -CallerName $CallerName)) {
        if ($leased) { $null = Exit-YurunaOneShotLease -RuntimeDir $runtimeDir -Confirm:$false }
        return $false
    }
    return $true
}

function Test-CycleShutdownRequested {
    <#
    .SYNOPSIS
        Read the local stop flag and the stop file for this cycle.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][hashtable]$ShutdownState,
        [string]$CycleGeneration = $env:YURUNA_CYCLE_GENERATION
    )
    if ($ShutdownState['Requested']) { return $true }
    if (-not $env:YURUNA_RUNTIME_DIR -or -not $CycleGeneration) { return $false }
    # A file from a previous cycle must not stop a new cycle.
    $path = Join-Path $env:YURUNA_RUNTIME_DIR 'runner.cycle-shutdown'
    if ([IO.File]::Exists($path)) {
        try {
            if ([IO.File]::ReadAllText($path) -ceq $CycleGeneration) { $ShutdownState['Requested'] = $true }
        } catch [IO.IOException] { Write-Verbose $_.Exception.Message }
        catch [UnauthorizedAccessException] { Write-Verbose $_.Exception.Message }
    }
    return [bool]$ShutdownState['Requested']
}

function Register-EntryPointCancelHandler {
    <#
    .SYNOPSIS
        Register a CancelKeyPress handler that flips a shared shutdown
        flag instead of letting Ctrl+C tear down the runspace mid-step.
    .DESCRIPTION
        Same shape as Start-TestRunner.ps1's handler -- callers poll
        the returned hashtable['Requested'] at safe points (end of
        step, finally block) and surrender voluntarily.
        Register-ObjectEvent is used (not a raw .NET delegate) because
        the handler must run on the pipeline thread: a script block
        invoked as a delegate on a thread pool thread has no runspace to
        run in. Noninteractive sessions (no Console attached)
        catch the registration failure and return a state whose
        Requested flag never flips; the caller still gets a usable
        hashtable so its `if ($state['Requested'])` guard does not
        need a null check.
    .OUTPUTS
        [hashtable] Shared state with key 'Requested' = $false; flips
        to $true on the next Ctrl+C.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [string]$SourceIdentifier = 'YurunaCancelKey',
        # Label in the Ctrl+C warning: the outer runner surrenders after the current
        # 'cycle', the single-sequence entry point after the current 'step'. Rides on
        # the shared MessageData so the event-thread -Action block (which does not
        # close over this function's locals) can read it back.
        [string]$ExitAfterLabel = 'step'
    )
    $state = @{ Requested = $false; ExitAfterLabel = $ExitAfterLabel }
    try {
        Unregister-Event -SourceIdentifier $SourceIdentifier -ErrorAction SilentlyContinue
        Remove-Job -Name $SourceIdentifier -Force -ErrorAction SilentlyContinue
        $null = Register-ObjectEvent -InputObject ([Console]) -EventName CancelKeyPress `
            -SourceIdentifier $SourceIdentifier -MessageData $state -Action {
                $Event.SourceEventArgs.Cancel = $true
                $Event.MessageData['Requested'] = $true
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_0fac9c35eb687cbe' -Arguments @{ exitAfterLabel = "$($Event.MessageData['ExitAfterLabel'])" })
            }
    } catch {
        Write-Verbose "Could not register CancelKeyPress handler (noninteractive session): $($_.Exception.Message)"
    }
    return $state
}

function Unregister-EntryPointCancelHandler {
    <#
    .SYNOPSIS
        Tear down the handler registered by Register-EntryPointCancelHandler.
    .DESCRIPTION
        Safe to call from any exit path (success, failure, mid-finally)
        even when registration failed earlier -- both calls are
        SilentlyContinue.
    #>
    [CmdletBinding()]
    param(
        [string]$SourceIdentifier = 'YurunaCancelKey'
    )
    Unregister-Event -SourceIdentifier $SourceIdentifier -ErrorAction SilentlyContinue
    Remove-Job -Name $SourceIdentifier -Force -ErrorAction SilentlyContinue
}

function Resolve-HostServiceStart {
    <#
    .SYNOPSIS
        Decide whether the built-in HTTP host service should start this run and
        on which port, from test.config.yml's hostService node plus the
        caller's -NoHostService switch.
    .DESCRIPTION
        Pure decision: the single source of the gating + port-resolution rules
        the entry points share (the inner runner, Debug-TestSequence, Invoke-ProjectCycle).
        Keeping it separate from the invocation makes the gate unit-testable.
    .OUTPUTS
        [hashtable] @{ ShouldStart = [bool]; Port = [int] }
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [AllowNull()]$Config,
        [switch]$NoHostService
    )
    $svc     = if ($Config -is [System.Collections.IDictionary]) { $Config['hostService'] } else { $null }
    $enabled = [bool]($svc -is [System.Collections.IDictionary] -and $svc['enabled'])
    $port    = if ($svc -is [System.Collections.IDictionary] -and $svc['port']) { [int]$svc['port'] } else { 8080 }
    return @{ ShouldStart = ($enabled -and -not $NoHostService); Port = $port }
}

function Start-YurunaHostServiceIfEnabled {
    <#
    .SYNOPSIS
        Start (or restart) the host service when hostService.enabled and
        -NoHostService was not requested -- the one gate the entry-point trio shares
        so they honor enabled, -NoHostService, the port, and the restart policy
        identically.
    .DESCRIPTION
        -Restart forces a kill+relaunch (Debug-TestSequence, which must pick up
        file/config edits on every re-invocation). -CacheRebuild passes on that
        the caller has just removed the caching proxy it is rebuilding. Omitting -Restart lets
        Start-HostService.ps1 compare the running server's persisted
        server.sha against the current framework HEAD and skip the relaunch when
        the code in memory is still current -- zero downtime on the common
        no-change cycle (the inner runner's startup and per-cycle calls).
    .OUTPUTS
        [hashtable] the Resolve-HostServiceStart decision (ShouldStart, Port).
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Thin gate over Start-HostService.ps1, which owns its own start/restart/compare-and-skip semantics; -WhatIf here would only duplicate that.')]
    [OutputType([hashtable])]
    param(
        [AllowNull()]$Config,
        [Parameter(Mandatory)][string]$StartScript,
        [switch]$NoHostService,
        [switch]$Restart,
        [switch]$CacheRebuild
    )
    $decision = Resolve-HostServiceStart -Config $Config -NoHostService:$NoHostService
    if ($decision.ShouldStart) {
        try {
            if ($Restart) { & $StartScript -Port $decision.Port -Restart -CacheRebuild:$CacheRebuild | ForEach-Object { Write-Information $_ -InformationAction Continue } }
            else          { & $StartScript -Port $decision.Port -CacheRebuild:$CacheRebuild | ForEach-Object { Write-Information $_ -InformationAction Continue } }
        } catch {
            # Start-HostService.ps1 tags an unrecoverable status-port conflict
            # (port owned by another user / another checkout) so the cycle can
            # refuse instead of running blind without its dashboard + breakpoint
            # controls. The banner is already printed there; exit terminates the
            # calling entry point (Debug-TestSequence, the inner runner,
            # Start-CacheVM) the same way Assert-NoOtherRunner's refusal
            # does -- no stack trace. Re-throw anything that is not this tag.
            if ($_.Exception.Data -and $_.Exception.Data['YurunaPortConflict']) {
                exit (Get-EntryPointExitCode -Outcome Failure)
            }
            throw
        }
    }
    return $decision
}

function Resolve-SyzygyServiceStart {
    <#
    .SYNOPSIS
        Decide the Syzygy service port from test.config.yml's syzygyService
        node.
    .DESCRIPTION
        Pure decision, the twin of Resolve-HostServiceStart. The Syzygy
        service has no enabled switch: every service VM build reads the
        framework from it, so a builder always starts it. Default port 8081.
    .OUTPUTS
        [hashtable] @{ ShouldStart = $true; Port = [int] }
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowNull()]$Config)
    $svc  = if ($Config -is [System.Collections.IDictionary]) { $Config['syzygyService'] } else { $null }
    $port = if ($svc -is [System.Collections.IDictionary] -and $svc['port']) { [int]$svc['port'] } else { 8081 }
    return @{ ShouldStart = $true; Port = $port }
}

function Start-YurunaSyzygyService {
    <#
    .SYNOPSIS
        Start the Syzygy service a service VM build reads the framework from.
    .DESCRIPTION
        Best-effort: a service VM whose builder does not answer builds from
        the public mirror instead, so a failed start is a warning and the
        caller verifies the port itself. Start-SyzygyService.ps1 leaves a
        running service whose code is current alone.
    .OUTPUTS
        [hashtable] the Resolve-SyzygyServiceStart decision (ShouldStart, Port).
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Thin gate over Start-SyzygyService.ps1, which owns its own start/restart/compare-and-skip semantics.')]
    [OutputType([hashtable])]
    param(
        [AllowNull()]$Config,
        [Parameter(Mandatory)][string]$StartScript
    )
    $decision = Resolve-SyzygyServiceStart -Config $Config
    try {
        & $StartScript -Port $decision.Port | ForEach-Object { Write-Information $_ -InformationAction Continue }
    } catch {
        Write-Warning $_.Exception.Message
    }
    return $decision
}

function Resolve-ConfigServiceStart {
    <#
    .SYNOPSIS
        Decide whether the configuration service (mTLS NAS-credential endpoint)
        should run this host, and on which port, from test.config.yml's
        configurationService node.
    .DESCRIPTION
        Pure decision (no I/O), the twin of Resolve-HostServiceStart. The
        service defaults to ENABLED when the node/flag is absent so existing
        configs (and any host that has not adopted the configurationService node) still
        serve NAS credentials -- matching the in-code defaults in
        Start-ConfigurationService.ps1. Default port 8443.
    .OUTPUTS
        [hashtable] @{ ShouldStart = [bool]; Port = [int] }
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowNull()]$Config)
    $svc     = if ($Config -is [System.Collections.IDictionary]) { $Config['configurationService'] } else { $null }
    $enabled = $true
    if ($svc -is [System.Collections.IDictionary] -and $svc.Contains('enabled')) { $enabled = [bool]$svc['enabled'] }
    $port    = if ($svc -is [System.Collections.IDictionary] -and $svc['port']) { [int]$svc['port'] } else { 8443 }
    return @{ ShouldStart = $enabled; Port = $port }
}

function Start-YurunaConfigServiceIfEnabled {
    <#
    .SYNOPSIS
        Ensure the configuration service is running when configurationService.enabled --
        the gate every entry point shares so the mTLS NAS-credential endpoint has
        the SAME runner-managed lifecycle as the host service.
    .DESCRIPTION
        Idempotent + best-effort. Start-ConfigurationService.ps1 is a no-op when a
        healthy instance is already serving (so the runner can call this every
        cycle cheaply) and re-launches when none is, so the service self-heals
        after a host reboot or crash -- the same way the host service is kept
        alive, rather than relying on a one-shot Start-CacheVM run. A failure
        here NEVER aborts the caller: the harness keeps testing even when the
        NAS-credential channel (Extension hosts + ypool-nas rotation) is down; it
        is re-ensured on the next cycle. Pass -Restart to force a relaunch (new
        service code).
    .OUTPUTS
        [hashtable] the Resolve-ConfigServiceStart decision (ShouldStart, Port).
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Thin gate over Start-ConfigurationService.ps1, which owns its own skip-if-healthy / replace semantics.')]
    [OutputType([hashtable])]
    param(
        [AllowNull()]$Config,
        [Parameter(Mandatory)][string]$StartScript,
        [switch]$Restart
    )
    $decision = Resolve-ConfigServiceStart -Config $Config
    if ($decision.ShouldStart) {
        if (Test-Path -LiteralPath $StartScript) {
            try {
                if ($Restart) { & $StartScript -Port $decision.Port -Restart | ForEach-Object { Write-Information $_ -InformationAction Continue } }
                else          { & $StartScript -Port $decision.Port | ForEach-Object { Write-Information $_ -InformationAction Continue } }
            } catch {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_81ca660efffe92cc' -Arguments @{ message = "$($_.Exception.Message)" })
            }
        } else {
            Write-Verbose "Start-ConfigurationService.ps1 not found at '$StartScript'; skipping config-service ensure."
        }
    }
    return $decision
}

function Get-GitHubHeadingSlug {
    <# .SYNOPSIS
        Create a GitHub-compatible slug from Markdown heading text. #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Heading)
    $t = $Heading -replace '^#{1,6}\s+', ''
    $t = [regex]::Replace($t, '`([^`]*)`', '$1')
    $t = [regex]::Replace($t, '\*\*?([^*]*)\*\*?', '$1')
    $t = [regex]::Replace($t, '\[([^\]]*)\]\([^)]*\)', '$1')
    $t = $t.ToLowerInvariant()
    $t = [regex]::Replace($t, '[^\p{L}\p{Nd}_ -]', '')
    return $t.Replace(' ', '-')
}

Export-ModuleMember -Function Get-GitHubHeadingSlug, Initialize-YurunaEntryPoint, Get-EntryPointExitCode, Initialize-YurunaEntryPointModuleSet, Wait-WithProgress, Initialize-SequenceEngineRegistry, Assert-NoOtherRunner, Initialize-YurunaOneShotEntryPoint, Test-CycleShutdownRequested, Register-EntryPointCancelHandler, Unregister-EntryPointCancelHandler, Resolve-HostServiceStart, Start-YurunaHostServiceIfEnabled, Resolve-SyzygyServiceStart, Start-YurunaSyzygyService, Resolve-ConfigServiceStart, Start-YurunaConfigServiceIfEnabled
