<#PSScriptInfo
.VERSION 2026.12.18
.GUID 422a68fe-a953-4858-a4d5-e3de9fbbbaf8
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test runner inner-loop pester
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
    Pester smoke harness for the inner runner's config-reload seam and the
    cycle helpers in Test.InnerRunner.psm1 / Test.TemplateReconciliation.psm1.
.DESCRIPTION
    Guards the regression-prone mechanics the inner runner depends on:
      * the reloadable-knob resolution rules (defaults, int coercion, the
        0/absent-falls-back-to-default behavior, the -CycleDelaySeconds fallback);
      * Sync-RunnerCycleConfig's revision-based refresh, its keep-previous-on-failure
        contract, and the by-reference $State mutation the wrapped cycle body
        will rely on (the scope-collapse risk);
      * the pure config-merge / template-shape / secret-hiding contracts.

    Assertions are throw-based inside It blocks so the file runs under Pester 5+.
    Run with:  Invoke-Pester -Path framework/runner/modules/Test.InnerRunner.Tests.ps1
#>

# See https://yuruna.link/42e220c4-0014
# Global stubs and state span the runner module and InModuleScope assertions.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
    Justification = 'The global scope IS the cross-module contract under test: the runner resolves -Global-imported collaborators and its own __YurunaCycleFolder there, and the stub/assertion pair straddles an InModuleScope boundary that $script: cannot span.')]
param()

BeforeAll {

$here = Split-Path -Parent $PSCommandPath
Import-Module (Join-Path $here 'Test.Prelude.psm1')        -Force -DisableNameChecking -ErrorAction SilentlyContinue
Import-Module (Join-Path $here 'Test.InnerRunner.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $here 'Test.TemplateReconciliation.psm1')      -Force -DisableNameChecking
# The fields an infra event lifts from a kept record are checked against the
# cycle-event schema's typed fields.
Import-Module (Join-Path $here 'Test.EventSchema.psm1')     -Force -DisableNameChecking
Import-Module (Join-Path $here 'Test.LogLevel.psm1')        -Force -DisableNameChecking -Global
# -Global: the runner resolves these two through the global command table, and
# an InModuleScope body falls back to the global session state -- not to this
# file's. Without -Global, Resolve-CleanupVMNamePrefix / Get-TestVMName are
# invisible from inside the module under test.
Import-Module (Join-Path $here 'Test.Config.psm1')          -Force -DisableNameChecking -Global
Import-Module (Join-Path $here 'Test.HostDetection.psm1')   -Force -DisableNameChecking -Global
try { Import-Module powershell-yaml -Force -ErrorAction Stop } catch { Write-Warning "powershell-yaml unavailable; YAML-dependent tests will fail." }

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking
$script:ConfigFileDir = New-YurunaTestTempDir -Prefix 'yrn-cfg'

function New-TempConfigFile {
    [CmdletBinding()]
    [OutputType([string])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test helper: writes a throwaway config file under the suite temp folder; the calling It block deletes it in its finally.')]
    param([string]$Content)
    $p = Join-Path $script:ConfigFileDir ([guid]::NewGuid().ToString('N') + '.yml')
    [System.IO.File]::WriteAllText($p, $Content, [System.Text.UTF8Encoding]::new($false))
    return $p
}

# --- REGION: Get-AstNearestLoop
# See https://yuruna.link/42d69dfa-0015
function Get-AstNearestLoop {
    <#
    .SYNOPSIS
        Find the innermost loop targeted by a break or continue.
    #>
    param($Node)
    $loopNames = @('ForEachStatementAst', 'ForStatementAst', 'WhileStatementAst', 'DoWhileStatementAst', 'DoUntilStatementAst')
    $p = $Node.Parent
    while ($null -ne $p) {
        if ($loopNames -contains $p.GetType().Name) { return $p }
        $p = $p.Parent
    }
    return $null
}
# --- REGION: Get-AstEnclosingBlock
function Get-AstEnclosingBlock {
    <#
    .SYNOPSIS
        Find the statement block containing a control-flow node.
    #>
    param($Node)
    $p = $Node.Parent
    while ($null -ne $p -and $p -isnot [System.Management.Automation.Language.StatementBlockAst]) { $p = $p.Parent }
    return $p
}
# --- REGION: Get-InnerCycleControlFlow
# See https://yuruna.link/42e220c4-0014
function Get-InnerCycleControlFlow {
    <#
    .SYNOPSIS
        Collect runner and guest-iteration control-flow facts from production source.
    #>
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$Psm1Path)

    $fileAst = [System.Management.Automation.Language.Parser]::ParseFile($Psm1Path, [ref]$null, [ref]$null)
    $cyc = @($fileAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-RunnerInnerCycle' }, $true))[0]
    if (-not $cyc) { throw 'Invoke-RunnerInnerCycle not found in the psm1' }
    $helper = @($fileAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-GuestProvisionIteration' }, $true))[0]
    if (-not $helper) { throw 'Invoke-GuestProvisionIteration helper not found (the guest iteration must be extracted)' }

    $dwFalse = @($cyc.FindAll({ param($n) $n -is [System.Management.Automation.Language.DoWhileStatementAst] -and ($n.Condition.Extent.Text -match '\$false') }, $true))
    if ($dwFalse.Count -ne 1) { throw "expected exactly 1 do{...}while(`$false), found $($dwFalse.Count)" }
    $dw = $dwFalse[0]

    $dispatch = @($cyc.FindAll({ param($n) $n -is [System.Management.Automation.Language.ForEachStatementAst] }, $true) | Where-Object {
            @($_.FindAll({ param($c) $c -is [System.Management.Automation.Language.CommandAst] -and $c.GetCommandName() -eq 'Invoke-GuestProvisionIteration' }, $true)).Count -gt 0
        })
    if ($dispatch.Count -ne 1) { throw "expected exactly 1 guest-dispatch foreach, found $($dispatch.Count)" }
    $disp = $dispatch[0]

    $cycBreaks = @($cyc.FindAll({ param($n) $n -is [System.Management.Automation.Language.BreakStatementAst] }, $true))
    $cycContinues = @($cyc.FindAll({ param($n) $n -is [System.Management.Automation.Language.ContinueStatementAst] }, $true))
    $labeled = @(@($cycBreaks + $cycContinues) | Where-Object { $_.Label })
    $dwBreaks = @($cycBreaks | Where-Object { (Get-AstNearestLoop $_) -eq $dw })
    $dwContinues = @($cycContinues | Where-Object { (Get-AstNearestLoop $_) -eq $dw })
    $dispBreaks = @($cycBreaks | Where-Object { (Get-AstNearestLoop $_) -eq $disp })
    $dispContinues = @($cycContinues | Where-Object { (Get-AstNearestLoop $_) -eq $disp })

    # The extracted iteration must signal via $IterState.Control, never a loop escape.
    $helperBreaks = @($helper.FindAll({ param($n) $n -is [System.Management.Automation.Language.BreakStatementAst] }, $true))
    $helperContinues = @($helper.FindAll({ param($n) $n -is [System.Management.Automation.Language.ContinueStatementAst] }, $true))
    $helperReturns = @($helper.FindAll({ param($n) $n -is [System.Management.Automation.Language.ReturnStatementAst] }, $true))
    $helperAssigns = @($helper.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true))
    $helperControlSets = @($helperAssigns | Where-Object { $_.Left.Extent.Text -eq '$IterState.Control' })

    # Carry-back mirror lives in the helper now: the entry init line + one re-read per Sync.
    $helperSyncs = @($helper.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Sync-RunnerStepConfig' }, $true))
    $helperConfigReads = @($helperAssigns | Where-Object { $_.Left.Extent.Text -eq '$Config' -and $_.Right.Extent.Text -match '\$cfg\.Config' })
    $helperStopReads = @($helperAssigns | Where-Object { $_.Left.Extent.Text -eq '$StopOnFailure' -and $_.Right.Extent.Text -match '\$cfg\.StopOnFailure' })

    $stopIfs = @($helper.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] }, $true) | Where-Object {
            $_.Clauses[0].Item1.Extent.Text -match '^\$StopOnFailure$' -and
            @($_.Clauses[0].Item2.FindAll({ param($b) $b -is [System.Management.Automation.Language.ReturnStatementAst] }, $false)).Count -gt 0
        })
    $stopIfsWithCopy = 0
    foreach ($sif in $stopIfs) {
        $blk = Get-AstEnclosingBlock $sif
        if ($blk -and @($blk.FindAll({ param($x) $x -is [System.Management.Automation.Language.CommandAst] -and $x.GetCommandName() -eq 'Copy-FailureArtifactsToStatusLog' -and $x.Extent.EndOffset -le $sif.Extent.StartOffset }, $true)).Count -gt 0) { $stopIfsWithCopy++ }
    }

    # The thin dispatcher re-reads $Config from the shared $cfg bag and the four failure
    # fields from the iteration bag after the call (in a finally, so a throw carries back).
    $dispAssigns = @($disp.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true))
    $callerConfigRehydrate = @($dispAssigns | Where-Object { $_.Left.Extent.Text -eq '$Config' -and $_.Right.Extent.Text -match '\$cfg\.Config' })
    $callerFailureRehydrate = @($dispAssigns | Where-Object { ($_.Left.Extent.Text -in '$OverallPassed', '$FailedGuest', '$FailedStep', '$FailureMessage') -and $_.Right.Extent.Text -match '\$guestIterState\.' })

    return @{
        DoWhileBreaks             = $dwBreaks.Count
        DoWhileContinues          = $dwContinues.Count
        LabeledFlow               = $labeled.Count
        DispatchBreaks            = $dispBreaks.Count
        DispatchContinues         = $dispContinues.Count
        HelperLoopBreaks          = $helperBreaks.Count
        HelperLoopContinues       = $helperContinues.Count
        HelperReturns             = $helperReturns.Count
        HelperControlSets         = $helperControlSets.Count
        HelperRebuilds            = @($helperControlSets | Where-Object { $_.Right.Extent.Text -eq "'rebuild'" }).Count
        HelperSyncCount           = $helperSyncs.Count
        HelperConfigReads         = $helperConfigReads.Count
        HelperStopReads           = $helperStopReads.Count
        HelperStopReturns         = $stopIfs.Count
        HelperStopReturnsWithCopy = $stopIfsWithCopy
        CallerConfigRehydrate     = $callerConfigRehydrate.Count
        CallerFailureRehydrate    = $callerFailureRehydrate.Count
    }
}

# Drives a New-YurunaVM failure through the real Invoke-GuestProvisionIteration with its
# collaborators stubbed (host-contract commands are unresolved in a unit run, so global
# stubs resolve; the two module-internal collaborators that do real I/O are Mocked).
# Returns the carried-back iteration bag plus the teardown call count.
function Invoke-NewVMFailureIteration {
    param([bool]$StopOnFailure)
    $tmp = New-YurunaTestTempDir -Prefix 'yrn-gpi'
    $oldLogDir = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR'; $env:YURUNA_LOG_DIR = $tmp
    $global:__gpiRm = 0
    $global:__gpiIter = @{ OverallPassed = $true; FailedGuest = $null; FailedStep = $null; FailureMessage = $null; Control = 'proceed' }
    $global:__gpiStop = $StopOnFailure
    # Each stub mirrors the signature of the host-contract command the iteration calls by
    # name; PowerShell binds those named arguments at the call site, so a parameter cannot
    # be dropped just because this stub body has no use for its value.
    function global:New-YurunaVM {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stub mirrors the host-contract New-YurunaVM signature the iteration binds by name; dropping a parameter breaks the call.')]
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
            Justification = '-Confirm is a plain pass-through switch in the real host-contract signature being mirrored; SupportsShouldProcess would add a real confirmation prompt and hang the unattended run.')]
        param($GuestKey, $RepoRoot, $VMName, $Username, $CachingProxyUrl, [switch]$Confirm)
        @{ success = $false; errorMessage = 'boom' }
    }
    function global:Remove-GuestVMQuietly {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stub mirrors the teardown signature the iteration binds by name; the test asserts on the call COUNT, not the arguments.')]
        param($VMName, [switch]$SkipStop)
        $global:__gpiRm++
    }
    function global:Get-CycleGuestDataFolder {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stub mirrors the host-contract signature the iteration binds by name; it deliberately returns $null regardless of the VM.')]
        param($VMName)
        $null
    }
    function global:Set-GuestVMName {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Status-sink stub: mirrors the signature the iteration binds by name and swallows the call so no status file is written.')]
        param($GuestKey, $VMName)
    }
    function global:Set-GuestStatus {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Status-sink stub: mirrors the signature the iteration binds by name and swallows the call so no status file is written.')]
        param($GuestKey, $Status)
    }
    function global:Set-StepStatus {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Status-sink stub: mirrors the signature the iteration binds by name and swallows the call so no status file is written.')]
        param($GuestKey, $StepName, $Status, $ErrorMessage, [switch]$Skipped)
    }
    function global:Get-GuestProvenance {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stub mirrors the host-contract signature the iteration binds by name; it returns a fixed provenance record for any guest.')]
        param($GuestKey)
        @{ Filename = '' }
    }
    try {
        InModuleScope Test.InnerRunner {
            Mock Copy-FailureArtifactsToStatusLog {}
            Mock Sync-RunnerStepConfig {}
            $script:PoolCycle = $false; $script:CyclePlan = $null
            $cfg = @{ Config = @{}; StopOnFailure = $global:__gpiStop; VmStartTimeoutSeconds = 1; VmBootDelaySeconds = 0; GetImageRefreshSeconds = 1; CycleDelaySeconds = 0 }
            Invoke-GuestProvisionIteration -GuestKey 'g1' -IterState $global:__gpiIter -VMNames @{ g1 = 'vm1' } `
                -RepoRoot 'r' -HostPlatform 'h' -ModulesDir 'm' -LogFile 'l' -SequencesDir 's' -ScreenshotsDir 'sc' `
                -hasScreenshots $false -hasExtensions $false -cachingProxyUrl '' -cfg $cfg -ConfigPath 'c' `
                -FailedGuests ([System.Collections.Generic.HashSet[string]]::new()) -ShutdownState @{ Requested = $false } | Out-Null
        }
        return @{ Iter = $global:__gpiIter; Rm = $global:__gpiRm }
    } finally {
        Remove-Item function:New-YurunaVM, function:global:Remove-GuestVMQuietly, function:global:Get-CycleGuestDataFolder, function:global:Set-GuestVMName, function:global:Set-GuestStatus, function:global:Set-StepStatus, function:global:Get-GuestProvenance -ErrorAction SilentlyContinue
        Remove-Variable __gpiRm, __gpiIter, __gpiStop -Scope Global -ErrorAction SilentlyContinue
        Restore-YurunaTestEnvironment -Saved $oldLogDir
        Remove-YurunaTestTempDir $tmp
    }
}

# The guest foreach of Invoke-RunnerInnerCycle: the quarantine gate, the
# iteration bag, the dispatch of the iteration with its carry-back, the
# quarantine fold and the break/continue relay. Lifted so the scenarios below
# run the production statement, whatever its shape, instead of a copy of it.
function Get-GuestDispatchForeach {
    $cycle = Get-YurunaTestFunctionAst -Path (Join-Path $PSScriptRoot 'Test.InnerRunner.psm1') -FunctionName 'Invoke-RunnerInnerCycle'
    $loops = @($cycle.FindAll({ param($n) $n -is [System.Management.Automation.Language.ForEachStatementAst] }, $true) |
            Where-Object { (Get-YurunaTestCommandCallCount -Ast $_ -CommandName 'Invoke-GuestProvisionIteration') -gt 0 })
    if ($loops.Count -ne 1) { throw "expected exactly 1 guest-dispatch foreach, found $($loops.Count)" }
    return $loops[0]
}

# --- REGION: Invoke-GuestRebuildScenario
# See https://yuruna.link/42e220c4-0014
# An early failure leaves prior logs in place. A started sequence clears them.
function Invoke-GuestRebuildScenario {
    param(
        [object[]]$StartOs = @(), [object[]]$Workload = @(), [int]$NewVMFailsOn = 0,
        [string]$RecordVMName = '', [string]$InnerFailureClass = '',
        [bool]$StopOnFailure = $false, [switch]$PriorFailure, [switch]$UnreadableRecord,
        [ValidateSet('', 'own-stale', 'root-stale', 'own-fresh')][string]$SeedRecord = '',
        [switch]$ShutdownAtTeardown, [switch]$TeardownThrows, [switch]$RealTeardown,
        [ValidateSet('warm', 'cold', 'expired', 'invalid', 'occupied')][string]$Snapshot,
        [ValidateSet('fresh', 'expired', 'no-restore')][string]$Recovery,
        [string]$StateAfterStop = 'stopped',
        [string]$StateAfterRemove = 'absent', [bool]$RemovalOK = $true,
        [string[]]$GuestList = @('g1'), [hashtable]$DirectBag
    )
    $tmp = New-YurunaTestTempDir -Prefix 'yrn-rebuild'
    $log = Join-Path $tmp 'log'; $cycle = Join-Path $log 'cycle'; $runtime = Join-Path $tmp 'runtime'
    $null = New-Item -ItemType Directory -Path $cycle, $runtime -Force
    $savedEnv = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR', 'YURUNA_RUNTIME_DIR', 'YURUNA_CYCLE_GENERATION'
    $savedGlobal = Save-YurunaTestGlobal -Name '__YurunaCycleFolder', '__YurunaCycleStartTimeUtc'
    try {
        $env:YURUNA_LOG_DIR = $log; $env:YURUNA_RUNTIME_DIR = $runtime; $env:YURUNA_CYCLE_GENERATION = [guid]::NewGuid().ToString('N')
        Set-YurunaTestGlobal -Value @{ __YurunaCycleFolder = $cycle } -Remove '__YurunaCycleStartTimeUtc'
        Import-Module (Join-Path $PSScriptRoot 'Test.Log.psm1') -Force -Global -DisableNameChecking
        Import-Module (Join-Path $PSScriptRoot 'Test.WarmResume.psm1') -Force -Global -DisableNameChecking
        if ($RealTeardown) {
            # Before the stand-ins: this module exports commands of the same names
            # (Wait-VMRunning among them), and the later definition is the one a
            # caller resolves.
            Import-Module (Join-Path $PSScriptRoot 'Test.VMUtility.psm1') -Force -Global -DisableNameChecking
            Reset-GuestAddressFootprintTally -Confirm:$false
            # The ledger holds another address for this VM name: the reading a
            # keyed teardown counts as unbounded.
            $null = Register-GuestAddressObservation -RuntimeDir $runtime -Identity 'vm1' -Address '192.0.2.10' -Confirm:$false
            # The lease release opens ssh: stood in for where the real teardown calls it.
            Mock -ModuleName Test.VMUtility Invoke-GuestDhcpRelease { $false }
        }
        $global:__gr = @{
            Calls = [System.Collections.Generic.List[string]]::new(); SeenAtNewVm = [System.Collections.Generic.List[hashtable]]::new()
            Count = @{ 'New-YurunaVM' = 0; 'Invoke-GuestOSSequence' = 0; 'Invoke-GuestWorkloadSequence' = 0 }
            Plan = @{ 'Invoke-GuestOSSequence' = $StartOs; 'Invoke-GuestWorkloadSequence' = $Workload }; NewVmFailsOn = $NewVMFailsOn
            Sequence = @{ 'Invoke-GuestOSSequence' = 'start.guest.fixture'; 'Invoke-GuestWorkloadSequence' = 'workload.guest.fixture' }
            RecordVmName = $RecordVMName; InnerFailureClass = $InnerFailureClass; UnreadableRecord = [bool]$UnreadableRecord
            StopOnFailure = $StopOnFailure; PriorFailure = [bool]$PriorFailure; TeardownThrows = [bool]$TeardownThrows
            ShutdownAtTeardown = [bool]$ShutdownAtTeardown; Shutdown = @{ Requested = $false }
            GuestList = $GuestList; DirectBag = $DirectBag; Log = $log; Cycle = $cycle; Snapshot = $Snapshot
            StateAfterStop = $StateAfterStop; Recovery = $Recovery
            StateAfterRemove = $StateAfterRemove; RemovalOK = $RemovalOK
            Dispatch = (Get-GuestDispatchForeach).Extent.Text
            Degradations = [System.Collections.Generic.List[hashtable]]::new(); Summaries = [System.Collections.Generic.List[hashtable]]::new()
            RecordAtCapture = [System.Collections.Generic.List[bool]]::new(); Lines = @(); Thrown = ''; Out = $null
        }
        if ($Recovery) { $global:__gr.Sequence['Invoke-GuestWorkloadSequence'] = 'website.warm' }
        # Console frames of the first build, where the next build's waits would find them.
        $ring = Get-CycleScreenDir -VMName 'vm1' -WhatIf:$false
        Set-Content -LiteralPath (Join-Path $ring 'raw_first-build.png') -Value 'frame'
        if ($SeedRecord) {
            # A wedge record no stage of this scenario writes: in the guest's own
            # folder or at the log root, an hour old (an earlier build's or an
            # earlier cycle's) or newer than the build's start. An hour either
            # way, so no run is slow enough to move it across that start.
            $seeded = if ($SeedRecord -eq 'root-stale') { Join-Path $log 'last_failure.json' } else { Join-Path (Get-CycleGuestDataFolder -VMName 'vm1') 'last_failure.json' }
            Set-Content -LiteralPath $seeded -Value (@{ schemaVersion = 2; failureClass = 'guest_kernel_stalled'; severity = 'hard'; sequenceName = 'start.guest.earlier'
                    stepNumber = 3; vmName = 'vm1'; guestKey = 'g1'; repro = @{ resumeFromStep = 3 } } | ConvertTo-Json)
            [IO.File]::SetLastWriteTimeUtc($seeded, [datetime]::UtcNow.AddHours($(if ($SeedRecord -eq 'own-fresh') { 1 } else { -1 })))
        }

        $reader = Get-YurunaTestFunctionAst -Path (Join-Path $PSScriptRoot 'Test.Notify.psm1') -FunctionName 'Get-FailureEventData'
        . ([scriptblock]::Create('function global:Get-FailureEventData ' + $reader.Body.Extent.Text))

        function global:Invoke-GuestRebuildStage {
            param([string]$Stage, [string]$VMName, [string]$GuestKey)
            $global:__gr.Count[$Stage]++
            $call = [int]$global:__gr.Count[$Stage]
            $global:__gr.Calls.Add("$Stage#$call")
            $plan = @($global:__gr.Plan[$Stage])
            $entry = if ($call -le $plan.Count) { $plan[$call - 1] } else { 'pass' }
            if ($entry -eq 'throw') { throw 'fixture-workload-exception' }
            $wedgeStep = if ($entry -is [int]) { $entry } elseif ($entry -is [System.Collections.IDictionary]) { [int]$entry.Step } else { 0 }
            if ($wedgeStep -eq 0 -and [string]$entry -eq 'pass') { return @{ success = $true; skipped = $false } }
            $root = Join-Path $env:YURUNA_LOG_DIR 'last_failure.json'
            # A sequence start clears the log root's record; a stage that fails
            # before its sequence starts never reaches that line.
            if ($wedgeStep -gt 0 -or [string]$entry -ne 'early') { Remove-Item -LiteralPath $root -Force -ErrorAction SilentlyContinue }
            if ($wedgeStep -gt 0) {
                $class = if ($entry -is [System.Collections.IDictionary]) { [string]$entry.Class } else { 'guest_kernel_stalled' }
                $recordVM = if ($global:__gr.RecordVmName) { $global:__gr.RecordVmName } else { $VMName }
                $record = [ordered]@{ schemaVersion = 2; failureClass = $class; innerFailureClass = $global:__gr.InnerFailureClass; severity = 'hard'; reason = 'step'
                    sequenceName = $global:__gr.Sequence[$Stage]; stepNumber = $wedgeStep; vmName = $recordVM; guestKey = $GuestKey
                    repro = @{ resumeFromStep = $wedgeStep } }
                [IO.File]::WriteAllText($root, ($record | ConvertTo-Json -Depth 5))
                $null = Copy-CycleFailureRecord -LogDir $env:YURUNA_LOG_DIR
                if ($global:__gr.UnreadableRecord) {
                    [IO.File]::WriteAllText((Join-Path (Join-Path $global:__gr.Cycle $recordVM) 'last_failure.json'), '{ "failureClass": "guest_kernel_st')
                }
            }
            return @{ success = $false; skipped = $false; errorMessage = "$Stage failed on call $call" }
        }
        function global:New-YurunaVM {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the host-contract New-YurunaVM signature the iteration binds by name.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                Justification = '-Confirm is a plain pass-through switch in the host-contract signature being mirrored.')]
            param($GuestKey, $RepoRoot, $VMName, $Username, $CachingProxyUrl, [switch]$Confirm)
            $global:__gr.Count['New-YurunaVM']++
            $call = [int]$global:__gr.Count['New-YurunaVM']
            $global:__gr.Calls.Add("New-YurunaVM#$call")
            $global:__gr.Calls.Add("vm:new:$VMName")
            # What a build starts from, on disk.
            $global:__gr.SeenAtNewVm.Add(@{
                    OwnRecord   = Test-Path -LiteralPath (Join-Path (Join-Path $global:__gr.Cycle $VMName) 'last_failure.json')
                    CycleRecord = Test-Path -LiteralPath (Join-Path $global:__gr.Cycle 'last_failure.json')
                    RootRecord  = Test-Path -LiteralPath (Join-Path $global:__gr.Log 'last_failure.json')
                    Index       = Test-Path -LiteralPath (Join-Path $global:__gr.Log 'cycle_failures.json')
                    Ring        = Test-Path -LiteralPath (Join-Path $global:__gr.Cycle "screens_$VMName")
                })
            if ($global:__gr.NewVmFailsOn -eq $call) { return @{ success = $false; errorMessage = 'no disk' } }
            @{ success = $true }
        }
        function global:Start-YurunaVM {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the host-contract Start-YurunaVM signature the iteration binds by name.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                Justification = '-Confirm is a plain pass-through switch in the host-contract signature being mirrored.')]
            param($VMName, [switch]$Confirm)
            $global:__gr.Calls.Add("vm:start:$VMName")
            @{ success = $true }
        }
        function global:Invoke-GuestOSSequence {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the stage signature the iteration binds by name.')]
            param($HostPlatform, $GuestKey, $VMName, $RepoRoot, $SequencesDir, $SequenceNames, $EffectiveVariables)
            $global:__gr.Calls.Add("vm:os:${VMName}:$($SequenceNames -join ',')")
            Invoke-GuestRebuildStage -Stage 'Invoke-GuestOSSequence' -VMName $VMName -GuestKey $GuestKey
        }
        function global:Invoke-GuestWorkloadSequence {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the stage signature the iteration binds by name.')]
            param($HostPlatform, $GuestKey, $VMName, $RepoRoot, $SequencesDir, $SequenceNames, $EffectiveVariables, $ResumeFromSequence, $ResumeFromStep, [switch]$ReplanOnExpiration)
            $global:__gr.Calls.Add("vm:workload:${VMName}:$($SequenceNames -join ',')")
            $retry = $global:__gr.Recovery -and $VMName -eq 'baseline' -and $global:__gr.Count['Invoke-GuestWorkloadSequence']
            if ($retry) { Remove-Item -LiteralPath (Join-Path $global:__gr.Log 'last_failure.json') -Force -ErrorAction SilentlyContinue }
            if ($retry -and $global:__gr.Recovery -eq 'expired') {
                if ($ReplanOnExpiration -and -not $ResumeFromSequence -and $ResumeFromStep -eq 1 -and $SequenceNames.Count -eq 1) {
                    $global:__gr.Snapshot = 'pending-removal'
                    return @{ success = $false; snapshotExpired = $true }
                }
                return @{ success = $false; errorMessage = 'The snapshot is expired.' }
            }
            if ($ReplanOnExpiration -and $global:__gr.Snapshot -eq 'expired') {
                $global:__gr.Snapshot = 'cold'
                return @{ success = $false; snapshotExpired = $true }
            }
            Invoke-GuestRebuildStage -Stage 'Invoke-GuestWorkloadSequence' -VMName $VMName -GuestKey $GuestKey
        }
        function global:Set-StepStatus { param($GuestKey, $StepName, $Status, $ErrorMessage, [bool]$Skipped) $null = $Skipped; $global:__gr.Calls.Add("status:${GuestKey}:${StepName}=$Status|$ErrorMessage") }
        function global:Set-GuestStatus { param($GuestKey, $Status) $global:__gr.Calls.Add("status:${GuestKey}=$Status") }
        function global:Set-GuestVMName { param($GuestKey, $VMName) $global:__gr.Calls.Add("name:${GuestKey}:$VMName") }
        function global:Set-GuestFailureArtifact { param($GuestKey, $RelativeUrl) $null = $GuestKey, $RelativeUrl }
        function global:Set-GuestQuarantine { param($GuestKey, $Quarantined, $UntilCommit) $null = $GuestKey, $Quarantined, $UntilCommit }
        function global:Set-LastFailureSummary {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the status signature the failure tail binds by name; the test reads the class, sequence and step.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                Justification = '-Confirm is a plain pass-through switch in the signature being mirrored.')]
            param($FailureClass, $Severity, $StepNumber, $SequenceName, $ReproCommand, $RelPath, $GuestKey, $StepName, $ErrorMessage, $VMName,
                $InnerFailureClass, $ClassificationSource, $Reason, [switch]$Confirm)
            $global:__gr.Summaries.Add(@{ FailureClass = $FailureClass; SequenceName = $SequenceName; StepNumber = $StepNumber; StepName = $StepName })
            $global:__gr.Calls.Add("summary:$FailureClass")
        }
        function global:Get-GuestProvenance { param($GuestKey) $null = $GuestKey; @{ Filename = '' } }
        function global:Reset-GuestHostKeyPin {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                Justification = '-Confirm is a plain pass-through switch in the signature being mirrored.')]
            param($VMName, [switch]$Confirm) $null = $Confirm; $global:__gr.Calls.Add("pin-reset:$VMName") }
        function global:Update-GuestNeighborCache { param($VMName) $null = $VMName }
        function global:Wait-VMIP { param($VMName, $TimeoutSeconds, $PollSeconds, $StableForSeconds) $null = $VMName, $TimeoutSeconds, $PollSeconds, $StableForSeconds; '' }
        function global:Wait-VMRunning { param($VMName, $TimeoutSeconds) $null = $VMName, $TimeoutSeconds; $true }
        function global:Clear-HyperVKeyboard { $global:__gr.Calls.Add('keyboard-forgotten') }
        function global:Clear-ProvenGuestAddress {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                Justification = '-Confirm is a plain pass-through switch in the signature being mirrored.')]
            param($VMName, [switch]$Confirm) $null = $Confirm; $global:__gr.Calls.Add("address-forgotten:$VMName") }
        function global:Send-YurunaDegradation {
            # The real emitter's parameters, so a call it would refuse at
            # binding is refused here too.
            [CmdletBinding()]
            param([Parameter(Mandatory)][string]$Dependency, [Parameter(Mandatory)][string]$Primary, [Parameter(Mandatory)][string]$Fallback,
                [string]$Reason = '', [ValidateSet('soft', 'hard')][string]$Severity = 'soft', [string]$VMName = '')
            # The event the real emitter would send, built by the real builder.
            $global:__gr.Degradations.Add(@{ Dependency = $Dependency; Primary = $Primary; Fallback = $Fallback; Reason = $Reason; Severity = $Severity
                    VMName = $VMName; Shown = [string]$InformationPreference
                    Record = (New-YurunaDegradationRecord -Dependency $Dependency -Primary $Primary -Fallback $Fallback -Reason $Reason -Severity $Severity -VMName $VMName) })
            $global:__gr.Calls.Add("degradation:$Fallback")
        }
        function global:Invoke-GuestQuarantineGate {
            param($RuntimeDir, $GuestKey, $GitCommit, $ProjectGitCommit) $null = $RuntimeDir, $GitCommit, $ProjectGitCommit
            $global:__gr.Calls.Add("gate:$GuestKey"); @{ Skip = $false; Reason = '' } }
        function global:Register-GuestQuarantineOutcome {
            param($RuntimeDir, $GuestKey, $Outcome, $FailureClass, $VMName, $GitCommit, $ProjectGitCommit, $HostPlatform, $FailuresToQuarantine, $SkipCycles)
            $null = $RuntimeDir, $VMName, $GitCommit, $ProjectGitCommit, $HostPlatform, $FailuresToQuarantine, $SkipCycles
            $global:__gr.Calls.Add("outcome:${GuestKey}=$Outcome$(if ($FailureClass) { ":$FailureClass" })"); @{ NewlyQuarantined = $false } }
        function global:New-InfraFailureRecord {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global builder signature Write-CycleInfraFailure binds by name.')]
            param($Stage, $FailureClass, $Severity, $GuestKey, $VMName, $HostPlatform, $ErrorMessage, $HostMemory, $HostStorage, $DependencyFailures)
            @{ File = [ordered]@{ schemaVersion = 2; failureClass = $FailureClass; severity = $Severity; vmName = $VMName; guestKey = $GuestKey; context = @{ stage = $Stage } }
                Event = [ordered]@{ stage = $Stage } }
        }
        function global:Write-YurunaStateFile {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                Justification = '-Confirm is a plain pass-through switch in the writer signature being mirrored.')]
            param($Path, $Content, [switch]$WarnOnFailure, [switch]$Confirm) $null = $WarnOnFailure, $Confirm
            [System.IO.File]::WriteAllText($Path, $Content); $Path
        }
        function global:Send-CycleEventSafely { param($EventRecord) $null = $EventRecord }
        function global:Stop-YurunaVM {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                Justification = '-Confirm is a plain pass-through switch in the host-contract signature being mirrored.')]
            param($VMName, [switch]$Force, [switch]$Confirm) $null = $Force, $Confirm
            $global:__gr.Stopped = $true
            $global:__gr.Calls.Add("vm:stop:$VMName") }
        function global:Remove-YurunaVM {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                Justification = '-Confirm is a plain pass-through switch in the host-contract signature being mirrored.')]
            param($VMName, [switch]$Confirm) $null = $Confirm
            $global:__gr.Calls.Add("vm:remove:$VMName")
            return $global:__gr.RemovalOK }
        function global:Get-VMState {
            param($VMName)
            if ($VMName -ne 'baseline') { return $global:__gr.StateAfterRemove }
            if ($global:__gr.Stopped) { return $global:__gr.StateAfterStop }
            if ($global:__gr.Snapshot -eq 'cold') { return 'absent' }
            if ($global:__gr.Count['Invoke-GuestWorkloadSequence']) { return 'running' }
            return 'stopped'
        }
        function global:Get-VMIP { param($VMName) $null = $VMName; '192.0.2.20' }
        function global:Invoke-GuestDhcpRelease { param($VMName, $GuestKey) $null = $GuestKey; $global:__gr.Calls.Add("vm:release:$VMName"); $false }
        if (-not $RealTeardown) {
            function global:Remove-GuestVMQuietly {
                param($VMName, [switch]$SkipStop, [switch]$BestEffort, [string]$GuestKey = '') $null = $BestEffort
                $global:__gr.Calls.Add("teardown:${VMName}:key=${GuestKey}:skipStop=$SkipStop")
                if (-not $SkipStop -and $global:__gr.ShutdownAtTeardown) { $global:__gr.Shutdown.Requested = $true }
                if (-not $SkipStop -and $global:__gr.TeardownThrows) { throw 'the driver could not answer' }
            }
        }
        InModuleScope Test.InnerRunner {
            # The real capture prints its operator lines to the success stream;
            # a stand-in that prints nothing would hide a caller that reads the
            # failure tail's output as a value. It also reads the failure
            # record for its attribution, so whether the record is still there
            # is noted at each capture.
            Mock Copy-FailureArtifactsToStatusLog {
                $global:__gr.Calls.Add('evidence')
                $global:__gr.RecordAtCapture.Add((Test-Path -LiteralPath (Join-Path (Join-Path $global:__gr.Cycle $VMName) 'last_failure.json')))
                "  [evidence] saved for $VMName"
            }
            Mock Sync-RunnerStepConfig {}
            Mock Write-CycleHostNetworkReclassification {}
            # The runner imports this helper itself, so only a mock reaches it.
            Mock Set-DiagnosticVMPreservation { $global:__gr.Calls.Add("preserve:$VMName"); $true }
            $script:PoolCycle = $false; $script:CyclePlan = $null
            if ($global:__gr.Snapshot) {
                $script:CyclePlan = @([pscustomobject]@{
                    guestKey = 'g1'; topLevel = 'website.warm'; managedSnapshotId = 'baseline'
                    fullChain = @('start.guest.fixture', 'website.baseline', 'website.warm')
                    startSequences = @('start.guest.fixture'); workloadSequences = @('website.baseline', 'website.warm')
                    effectiveVariables = [ordered]@{}
                })
                function Set-GuestTopLevel {
                    [CmdletBinding(SupportsShouldProcess)]
                    param($GuestKey, $TopLevel)
                    if ($PSCmdlet.ShouldProcess($GuestKey)) { $global:__gr.Calls.Add("top:$TopLevel") }
                }
                function Get-CyclePlanSequencesForGuest { param($Plan, $GuestKey) $Plan | Where-Object { $_.guestKey -eq $GuestKey } }
                function Resolve-TestSequencePlan {
                    param($SequenceName, $OSKey)
                    $global:__gr.Calls.Add("resolve:${SequenceName}:$OSKey")
                    if ($global:__gr.Snapshot -eq 'pending-removal' -and (Get-VMState -VMName baseline) -eq 'stopped') {
                        $global:__gr.Snapshot = 'cold'
                        $global:__gr.Stopped = $false
                    }
                    @{ warmPath = $global:__gr.Snapshot -in 'warm', 'expired'; resolveFailed = $global:__gr.Snapshot -eq 'invalid'
                        requiredSnapshotId = 'baseline'; chainPlan = $script:CyclePlan[0] }
                }
                function Get-SequenceFinishedVMName {
                    if ($global:__gr.Count['Invoke-GuestWorkloadSequence']) { 'baseline' }
                }
                function Resolve-CycleReplayStep {
                    param($Decision, $Checkpoint, $SequencesDir, $HostPlatform, $RepoRoot, $VMName)
                    $null = $SequencesDir, $HostPlatform, $RepoRoot
                    $global:__gr.Calls.Add("replay:${VMName}:$($Decision.ResumeSequence):$($Checkpoint.ResumeFromStep)")
                    if ($global:__gr.Recovery -eq 'no-restore') {
                        return @{ Rewound = $false; ResumeFromStep = $Checkpoint.ResumeFromStep; BoundaryStep = 0; Actions = @('waitForText') }
                    }
                    @{ Rewound = $true; ResumeFromStep = 1; BoundaryStep = 1; Actions = @('loadDiskSnapshot', 'waitForText', 'waitForText', 'sshFetchAndExecute') }
                }
                function Stop-VMSerialCapture {
                    [CmdletBinding(SupportsShouldProcess)]
                    [OutputType([bool])]
                    param([string]$VMName)
                    if ($PSCmdlet.ShouldProcess($VMName)) { $global:__gr.Calls.Add("serial:$VMName") }
                    return $true
                }
                function Stop-VMDhcpCapture {
                    [CmdletBinding(SupportsShouldProcess)]
                    [OutputType([bool])]
                    param([string]$VMName)
                    if ($PSCmdlet.ShouldProcess($VMName)) { $global:__gr.Calls.Add("dhcp:$VMName") }
                    return $true
                }
            }
            # The names the lifted statement reads and writes in Invoke-RunnerInnerCycle.
            $GuestList = $global:__gr.GuestList; $VMNames = @{ g1 = 'vm1'; g2 = 'vm2' }
            $RepoRoot = 'r'; $HostPlatform = 'h'; $ModulesDir = 'm'; $LogFile = 'l'; $SequencesDir = 's'; $ScreenshotsDir = 'sc'
            $hasScreenshots = $false; $hasExtensions = $true; $cachingProxyUrl = ''; $ConfigPath = 'c'; $GitCommit = 'c1'; $ProjectGitCommit = 'p1'
            $FailedGuests = [System.Collections.Generic.HashSet[string]]::new(); $ShutdownState = $global:__gr.Shutdown
            $skippedGuests = [System.Collections.Generic.List[string]]::new(); $preLoopFailureClass = @{}
            $cfg = @{ Config = @{}; StopOnFailure = $global:__gr.StopOnFailure; VmStartTimeoutSeconds = 1; VmBootDelaySeconds = 0
                GetImageRefreshSeconds = 1; CycleDelaySeconds = 0; WarmResumeEnabled = [bool]$global:__gr.Recovery; WarmResumeMaxAttempts = 2
                GuestQuarantineEnabled = $true; GuestQuarantineFailures = 3; GuestQuarantineSkipCycles = 2 }
            $OverallPassed = -not $global:__gr.PriorFailure; $FailedGuest = $(if ($global:__gr.PriorFailure) { 'g0' } else { $null }); $FailedStep = $null; $FailureMessage = $null
            $guestIterState = $null
            # Named here because only the lifted text reads them.
            $null = $GuestList, $VMNames, $RepoRoot, $HostPlatform, $ModulesDir, $LogFile, $SequencesDir, $ScreenshotsDir, $hasScreenshots, $hasExtensions,
                $cachingProxyUrl, $ConfigPath, $GitCommit, $ProjectGitCommit, $FailedGuests, $ShutdownState, $skippedGuests, $preLoopFailureClass
            try {
                if ($global:__gr.DirectBag) {
                    # One call of the iteration with the caller's own bag, as a
                    # caller that does not repeat it makes.
                    $guestIterState = $global:__gr.DirectBag
                    $global:__gr.Lines = @(Invoke-GuestProvisionIteration -GuestKey 'g1' -IterState $guestIterState -VMNames $VMNames `
                            -RepoRoot $RepoRoot -HostPlatform $HostPlatform -ModulesDir $ModulesDir -LogFile $LogFile -SequencesDir $SequencesDir -ScreenshotsDir $ScreenshotsDir `
                            -hasScreenshots $hasScreenshots -hasExtensions $hasExtensions -cachingProxyUrl $cachingProxyUrl -cfg $cfg -ConfigPath $ConfigPath `
                            -FailedGuests $FailedGuests -ShutdownState $ShutdownState 3>$null 6>$null)
                    $OverallPassed = $guestIterState.OverallPassed; $FailedGuest = $guestIterState.FailedGuest
                    $FailedStep = $guestIterState.FailedStep; $FailureMessage = $guestIterState.FailureMessage
                } else {
                    $global:__gr.Lines = @(. ([scriptblock]::Create($global:__gr.Dispatch)) 3>$null 6>$null)
                }
            } catch { $global:__gr.Thrown = [string]$_.Exception.Message }
            $global:__gr.Out = @{ OverallPassed = $OverallPassed; FailedGuest = $FailedGuest; FailedStep = $FailedStep; FailureMessage = $FailureMessage
                Control = $(if ($guestIterState) { [string]$guestIterState.Control } else { '' })
                RebuildsLeft = $(if ($guestIterState) { $guestIterState['RebuildsLeft'] } else { $null }) }
            # Module state the iteration leaves behind on a failure path.
            $script:ActiveVMName = $null; $script:DiagnosticPreservedVMName = ''; $script:CyclePlan = $null
        }
        $index = Join-Path $log 'cycle_failures.json'
        $own = Join-Path (Join-Path $cycle 'vm1') 'last_failure.json'
        $saved = Join-Path $cycle 'baseline/failure-before-restore.json'
        return @{
            SavedFailure = $(if (Test-Path -LiteralPath $saved) { Get-Content -Raw -LiteralPath $saved | ConvertFrom-Json })
            BaselineFailure = (Test-Path -LiteralPath (Join-Path $cycle 'baseline/last_failure.json'))
            CycleFailure = (Test-Path -LiteralPath (Join-Path $cycle 'last_failure.json'))
            State = $global:__gr.Out; Calls = @($global:__gr.Calls); Thrown = $global:__gr.Thrown; Lines = @($global:__gr.Lines | ForEach-Object { "$_" })
            NewVm = $global:__gr.Count['New-YurunaVM']; Start = $global:__gr.Count['Invoke-GuestOSSequence']; Workload = $global:__gr.Count['Invoke-GuestWorkloadSequence']
            SeenAtNewVm = @($global:__gr.SeenAtNewVm); Degradations = @($global:__gr.Degradations); Summaries = @($global:__gr.Summaries)
            RingExists = (Test-Path -LiteralPath $ring); RecordAtCapture = @($global:__gr.RecordAtCapture)
            RootRecord = $(if (Test-Path -LiteralPath (Join-Path $log 'last_failure.json')) { Get-Content -Raw -LiteralPath (Join-Path $log 'last_failure.json') | ConvertFrom-Json } else { $null })
            OwnRecord = $(if (Test-Path -LiteralPath $own) { try { Get-Content -Raw -LiteralPath $own | ConvertFrom-Json } catch { 'unreadable' } } else { $null })
            IndexRows = @(if (Test-Path -LiteralPath $index) { (Get-Content -Raw -LiteralPath $index | ConvertFrom-Json).rows | ForEach-Object { "$($_.key)=$($_.record.failureClass)" } })
            Tally = $(if ($RealTeardown) { Get-GuestAddressFootprintTally } else { $null })
            Ledger = $(if ($RealTeardown) { Get-Content -Raw -LiteralPath (Get-GuestAddressLedgerPath -RuntimeDir $runtime) } else { '' })
        }
    } finally {
        Remove-Item -Path Function:\Get-FailureEventData, Function:\Invoke-GuestRebuildStage, Function:\New-YurunaVM, Function:\Start-YurunaVM, Function:\Invoke-GuestOSSequence,
            Function:\Invoke-GuestWorkloadSequence, Function:\Set-StepStatus, Function:\Set-GuestStatus, Function:\Set-GuestVMName, Function:\Set-GuestFailureArtifact,
            Function:\Set-GuestQuarantine, Function:\Set-LastFailureSummary, Function:\Get-GuestProvenance, Function:\Reset-GuestHostKeyPin,
            Function:\Update-GuestNeighborCache, Function:\Wait-VMIP, Function:\Wait-VMRunning,
            Function:\Clear-HyperVKeyboard, Function:\Clear-ProvenGuestAddress, Function:\Send-YurunaDegradation, Function:\Invoke-GuestQuarantineGate,
            Function:\Register-GuestQuarantineOutcome, Function:\New-InfraFailureRecord, Function:\Write-YurunaStateFile, Function:\Send-CycleEventSafely,
            Function:\Stop-YurunaVM, Function:\Remove-YurunaVM, Function:\Get-VMState, Function:\Get-VMIP, Function:\Invoke-GuestDhcpRelease,
            Function:\Remove-GuestVMQuietly -ErrorAction SilentlyContinue
        Remove-Module Test.WarmResume, Test.Log -Force -ErrorAction SilentlyContinue
        # The suite itself loads this module (through Test.HostDetection), and
        # the stand-ins replaced three of its exports: loading it again puts
        # them back and zeroes its tallies.
        Import-Module (Join-Path $PSScriptRoot 'Test.VMUtility.psm1') -Force -Global -DisableNameChecking
        Remove-Variable __gr -Scope Global -ErrorAction SilentlyContinue
        Restore-YurunaTestGlobal -Saved $savedGlobal
        Restore-YurunaTestEnvironment -Saved $savedEnv
        Remove-YurunaTestTempDir $tmp
    }
}

}

Describe 'failure diagnostic invocation provenance' {
    It 'uses leaf IDs for failed wrappers and outer IDs for a distinct crash' {
        foreach ($reason in 'step','crash') {
            @{ vmName='vm'; guestKey='guest'; reason=$reason; stepInvocationId='wrapper-step'; sequenceInvocationId='wrapper-sequence';
                originatingStepInvocationId='leaf-step'; originatingSequenceInvocationId='leaf-sequence' } |
                ConvertTo-Json | Set-Content (Join-Path $TestDrive 'last_failure.json')
            $r = & (Get-Module Test.InnerRunner) {
                param($folder) Get-FailureDiagnosticInvocation -GuestFolder $folder -VMName vm -GuestKey guest
            } $TestDrive
            $r.StepInvocationId | Should -Be ($reason -eq 'step' ? 'leaf-step' : 'wrapper-step')
            $r.SequenceInvocationId | Should -Be ($reason -eq 'step' ? 'leaf-sequence' : 'wrapper-sequence')
        }
    }
    It 'keeps the wrapper pair when the originating invocation pair is incomplete' {
        @{ vmName='vm'; guestKey='guest'; reason='step'; stepInvocationId='wrapper-step'; sequenceInvocationId='wrapper-sequence';
            originatingStepInvocationId='leaf-step' } | ConvertTo-Json | Set-Content (Join-Path $TestDrive 'last_failure.json')
        $r = & (Get-Module Test.InnerRunner) {
            param($folder) Get-FailureDiagnosticInvocation -GuestFolder $folder -VMName vm -GuestKey guest
        } $TestDrive
        $r.StepInvocationId | Should -Be 'wrapper-step'
        $r.SequenceInvocationId | Should -Be 'wrapper-sequence'
    }
    It 'uses the original failed step IDs from the matching guest cycle record' {
        foreach ($reason in 'step','crash') {
            @{ vmName='vm'; guestKey='guest'; reason=$reason; stepInvocationId='failed-step'; sequenceInvocationId='failed-sequence' } |
                ConvertTo-Json | Set-Content (Join-Path $TestDrive 'last_failure.json')
            $r = & (Get-Module Test.InnerRunner) {
                param($folder) Get-FailureDiagnosticInvocation -GuestFolder $folder -VMName vm -GuestKey guest
            } $TestDrive
            $r.StepInvocationId | Should -Be 'failed-step'
            $r.SequenceInvocationId | Should -Be 'failed-sequence'
        }
    }
    It 'does not attach stale guest IDs to infrastructure failures or unreadable records' {
        foreach ($record in @(
            '{"vmName":"another-vm","guestKey":"guest","reason":"step","stepInvocationId":"stale"}',
            '{"vmName":"vm","guestKey":"another-guest","reason":"step","stepInvocationId":"stale"}',
            '{"vmName":"vm","guestKey":"guest","reason":"infra","stepInvocationId":"stale"}',
            'invalid json')) {
            Set-Content (Join-Path $TestDrive 'last_failure.json') $record
            $r = & (Get-Module Test.InnerRunner) {
                param($folder) Get-FailureDiagnosticInvocation -GuestFolder $folder -VMName vm -GuestKey guest
            } $TestDrive
            $r.StepInvocationId | Should -Be ''
            $r.SequenceInvocationId | Should -Be ''
        }
    }
}

Describe 'Get-RunnerReloadableConfig' {
    It 'applies defaults when the parsed config is null' {
        $r = Get-RunnerReloadableConfig -Config $null -CycleDelaySecondsFallback 30
        Assert-Equal -Expected $false -Actual $r.StopOnFailure -Because 'default StopOnFailure'
        Assert-Equal -Expected 120    -Actual $r.VmStartTimeoutSeconds -Because 'default VmStartTimeoutSeconds'
        Assert-Equal -Expected 15     -Actual $r.VmBootDelaySeconds -Because 'default VmBootDelaySeconds'
        Assert-Equal -Expected 86400  -Actual $r.GetImageRefreshSeconds -Because 'default GetImageRefreshSeconds'
        Assert-Equal -Expected 30     -Actual $r.CycleDelaySeconds -Because 'CycleDelaySeconds falls back to -CycleDelaySecondsFallback'
    }
    It 'reads operator values and coerces strings to int' {
        $cfg = @{
            cycle = @{ stopOnFailure = $true; cycleDelaySeconds = '45' }
            vmStart   = @{ startTimeoutSeconds = '200'; bootDelaySeconds = 9 }
            vmImage   = @{ refreshIntervalSeconds = 6 }
        }
        $r = Get-RunnerReloadableConfig -Config $cfg -CycleDelaySecondsFallback 30
        Assert-Equal -Expected $true -Actual $r.StopOnFailure -Because 'operator StopOnFailure'
        Assert-Equal -Expected 200   -Actual $r.VmStartTimeoutSeconds -Because 'operator VmStartTimeoutSeconds'
        Assert-Equal -Expected 9     -Actual $r.VmBootDelaySeconds -Because 'operator VmBootDelaySeconds'
        Assert-Equal -Expected 6     -Actual $r.GetImageRefreshSeconds -Because 'operator GetImageRefreshSeconds'
        Assert-Equal -Expected 45    -Actual $r.CycleDelaySeconds -Because 'config cycleDelaySeconds wins over fallback'
        Assert-True ($r.VmStartTimeoutSeconds -is [int]) 'VmStartTimeoutSeconds coerced to int'
    }
    It 'treats a 0/absent value as falling back to the default' {
        $r = Get-RunnerReloadableConfig -Config @{ vmStart = @{ startTimeoutSeconds = 0 } } -CycleDelaySecondsFallback 30
        Assert-Equal -Expected 120 -Actual $r.VmStartTimeoutSeconds -Because '0 is falsy -> default 120'
    }
    It 'defaults guest quarantine ON with a 3-failure / 5-cycle threshold' {
        $r = Get-RunnerReloadableConfig -Config $null -CycleDelaySecondsFallback 30
        Assert-Equal -Expected $true -Actual $r.GuestQuarantineEnabled -Because 'quarantine default ON'
        Assert-Equal -Expected 3     -Actual $r.GuestQuarantineFailures -Because 'default failuresToQuarantine'
        Assert-Equal -Expected 5     -Actual $r.GuestQuarantineSkipCycles -Because 'default skipCycles'
    }
    It 'honors an operator-disabled quarantine block and coerces its thresholds' {
        $cfg = @{ cycle = @{ guestQuarantine = @{ enabled = $false; failuresToQuarantine = '2'; skipCycles = '10' } } }
        $r = Get-RunnerReloadableConfig -Config $cfg -CycleDelaySecondsFallback 30
        Assert-Equal -Expected $false -Actual $r.GuestQuarantineEnabled -Because 'operator disabled quarantine'
        Assert-Equal -Expected 2      -Actual $r.GuestQuarantineFailures -Because 'operator failuresToQuarantine (int-coerced)'
        Assert-Equal -Expected 10     -Actual $r.GuestQuarantineSkipCycles -Because 'operator skipCycles (int-coerced)'
    }
    It 'defaults warm-resume ON with a 2-attempt budget' {
        $r = Get-RunnerReloadableConfig -Config $null -CycleDelaySecondsFallback 30
        Assert-Equal -Expected $true -Actual $r.WarmResumeEnabled -Because 'warm-resume default ON'
        Assert-Equal -Expected 2     -Actual $r.WarmResumeMaxAttempts -Because 'default maxAttempts'
    }
    It 'honors an operator-disabled warm-resume block and coerces maxAttempts' {
        $cfg = @{ cycle = @{ warmResume = @{ enabled = $false; maxAttempts = '3' } } }
        $r = Get-RunnerReloadableConfig -Config $cfg -CycleDelaySecondsFallback 30
        Assert-Equal -Expected $false -Actual $r.WarmResumeEnabled -Because 'operator disabled warm-resume'
        Assert-Equal -Expected 3      -Actual $r.WarmResumeMaxAttempts -Because 'operator maxAttempts (int-coerced)'
    }
}

Describe 'New-RunnerConfigState' {
    It 'seeds a null config and default knobs' {
        $s = New-RunnerConfigState -CmdLineLogLevel 'Debug' -CycleDelaySecondsFallback 42
        Assert-Equal -Expected 'Debug' -Actual $s.CmdLineLogLevel -Because 'cmdline level captured'
        Assert-Equal -Expected 42      -Actual $s.CycleDelaySecondsFallback -Because 'fallback captured'
        Assert-True ($null -eq $s.Config) 'config empty'
        Assert-Equal -Expected 120 -Actual $s.VmStartTimeoutSeconds -Because 'knob default seeded'
        Assert-Equal -Expected 42  -Actual $s.CycleDelaySeconds -Because 'CycleDelaySeconds seeded to fallback'
    }
}

Describe 'Sync-RunnerCycleConfig' {
    It 'resolves knobs from a real file and mutates $State by reference' {
        $yaml = "cycle:`n  stopOnFailure: true`n  cycleDelaySeconds: 55`nvmStart:`n  startTimeoutSeconds: 300`n  bootDelaySeconds: 20`nvmImage:`n  refreshIntervalSeconds: 12`n"
        $p = New-TempConfigFile -Content $yaml
        try {
            $s = New-RunnerConfigState -CmdLineLogLevel $null -CycleDelaySecondsFallback 30
            $alias = $s   # second reference to prove by-reference mutation (the scope-collapse guard)
            $status = Sync-RunnerCycleConfig -State $s -ConfigPath $p
            Assert-Equal -Expected 'resolved' -Actual $status -Because 'parsed + dict -> resolved'
            Assert-Equal -Expected $true -Actual $s.StopOnFailure -Because 'StopOnFailure mirrored'
            Assert-Equal -Expected 300   -Actual $s.VmStartTimeoutSeconds -Because 'VmStartTimeoutSeconds mirrored'
            Assert-Equal -Expected 20    -Actual $s.VmBootDelaySeconds -Because 'VmBootDelaySeconds mirrored'
            Assert-Equal -Expected 12    -Actual $s.GetImageRefreshSeconds -Because 'GetImageRefreshSeconds mirrored'
            Assert-Equal -Expected 55    -Actual $s.CycleDelaySeconds -Because 'CycleDelaySeconds mirrored'
            Assert-Equal -Expected 300   -Actual $alias.VmStartTimeoutSeconds -Because 'the other reference sees the same mutation'
        } finally { Remove-Item $p -Force -ErrorAction SilentlyContinue }
    }
    It 'uses cached content without sharing the mutable parse with the cycle' {
        $path = New-TempConfigFile -Content "vmStart: {startTimeoutSeconds: 150}"
        try {
            $state = New-RunnerConfigState -CycleDelaySecondsFallback 30
            Assert-Equal 'resolved' (Sync-RunnerCycleConfig -State $state -ConfigPath $path)
            $first = $state.Config
            $first.vmStart.startTimeoutSeconds = 900
            Assert-Equal 'resolved' (Sync-RunnerCycleConfig -State $state -ConfigPath $path)
            Assert-False ([object]::ReferenceEquals($first, $state.Config))
            Assert-Equal 150 $state.VmStartTimeoutSeconds
        } finally { Remove-Item -LiteralPath $path -Force }
    }
    It 'reloads changed content when a writer preserves the file timestamp' {
        $path = New-TempConfigFile -Content "vmStart: {startTimeoutSeconds: 150}"
        try {
            $mtime = [IO.File]::GetLastWriteTimeUtc($path)
            $state = New-RunnerConfigState -CycleDelaySecondsFallback 30
            Assert-Equal 'resolved' (Sync-RunnerCycleConfig -State $state -ConfigPath $path)
            Assert-Equal 150 $state.VmStartTimeoutSeconds
            [IO.File]::WriteAllText($path, "vmStart: {startTimeoutSeconds: 175}")
            [IO.File]::SetLastWriteTimeUtc($path, $mtime)
            Assert-Equal 'resolved' (Sync-RunnerCycleConfig -State $state -ConfigPath $path)
            Assert-Equal 175 $state.VmStartTimeoutSeconds
        } finally { Remove-Item -LiteralPath $path -Force }
    }
    It 'keeps previously resolved values and returns failed when a later read fails' {
        $yaml = "vmStart:`n  startTimeoutSeconds: 175`n"
        $p = New-TempConfigFile -Content $yaml
        try {
            $s = New-RunnerConfigState -CmdLineLogLevel $null -CycleDelaySecondsFallback 30
            $null = Sync-RunnerCycleConfig -State $s -ConfigPath $p
            Assert-Equal -Expected 175 -Actual $s.VmStartTimeoutSeconds -Because 'resolved good value first'
            $prevConfig = $s.Config
            Remove-Item $p -Force -ErrorAction SilentlyContinue   # force a read failure on the next sync
            $status = Sync-RunnerCycleConfig -State $s -ConfigPath $p
            Assert-Equal -Expected 'failed' -Actual $status -Because 'read failure -> failed'
            Assert-Equal -Expected 175 -Actual $s.VmStartTimeoutSeconds -Because 'knob kept at last-known-good'
            Assert-True ([object]::ReferenceEquals($prevConfig, $s.Config)) 'Config kept (not wiped) on failure'
        } finally { Remove-Item $p -Force -ErrorAction SilentlyContinue }
    }
    It 'returns failed on malformed YAML without throwing' {
        $p = New-TempConfigFile -Content "vmStart: [unterminated"
        try {
            $s = New-RunnerConfigState -CmdLineLogLevel $null -CycleDelaySecondsFallback 30
            $status = Sync-RunnerCycleConfig -State $s -ConfigPath $p -WarningAction SilentlyContinue
            Assert-Equal -Expected 'failed' -Actual $status -Because 'malformed yaml -> failed'
            Assert-True ($null -eq $s.Config) 'Config stays null when first parse fails'
        } finally { Remove-Item $p -Force -ErrorAction SilentlyContinue }
    }
    It 'returns nondict when the parsed value is a scalar' {
        $p = New-TempConfigFile -Content "just-a-scalar-string"
        try {
            $s = New-RunnerConfigState -CmdLineLogLevel $null -CycleDelaySecondsFallback 30
            $prior = @{ cycle = @{ cycleDelaySeconds = 48 } }
            $s.Config = $prior
            $status = Sync-RunnerCycleConfig -State $s -ConfigPath $p
            Assert-Equal -Expected 'nondict' -Actual $status -Because 'scalar config -> nondict'
            Assert-True ([object]::ReferenceEquals($prior, $s.Config)) 'the scalar cannot replace the usable config'
        } finally { Remove-Item $p -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Convert-LocalRepoUrlToPath' {
    It 'maps file:// URLs and bare drive paths, rejects remote/empty' {
        Assert-Equal -Expected 'c:\git\yuruna-project' -Actual (Convert-LocalRepoUrlToPath -Url 'file:///c:/git/yuruna-project') -Because 'file:// stripped'
        Assert-Equal -Expected 'c:\git\yuruna' -Actual (Convert-LocalRepoUrlToPath -Url 'c:\git\yuruna') -Because 'drive path passes through'
        Assert-True ($null -eq (Convert-LocalRepoUrlToPath -Url 'https://github.com/x/y')) 'remote url -> null'
        Assert-True ($null -eq (Convert-LocalRepoUrlToPath -Url '')) 'empty -> null'
    }
}

Describe 'Assert-CachingProxyServiceStillReachable' {
    It 'no-ops without warning on an empty or non-http URL' {
        $out = @()
        $out += Assert-CachingProxyServiceStillReachable -ProxyUrl '' -StepName 'New-YurunaVM' -GuestKey 'g' 3>&1
        $out += Assert-CachingProxyServiceStillReachable -ProxyUrl 'not-a-url' -StepName 'New-YurunaVM' -GuestKey 'g' 3>&1
        $warnings = @($out | Where-Object { $_ -is [System.Management.Automation.WarningRecord] })
        Assert-Equal -Expected 0 -Actual $warnings.Count -Because 'no warnings on the no-op paths'
    }
    It 'warns when the proxy URL does not answer (1s probe to TEST-NET-1)' {
        $out = Assert-CachingProxyServiceStillReachable -ProxyUrl 'http://192.0.2.1:3128' -StepName 'New-YurunaVM' -GuestKey 'g' 3>&1
        $warnings = @($out | Where-Object { $_ -is [System.Management.Automation.WarningRecord] })
        Assert-True ($warnings.Count -ge 1) 'unreachable proxy surfaces a warning'
    }
}

Describe 'Write-InnerLog' {
    It 'appends an [inner]-tagged line to outer.log under YURUNA_RUNTIME_DIR' {
        $d = New-YurunaTestTempDir -Prefix 'yrn-il'
        $old = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $env:YURUNA_RUNTIME_DIR = $d
        try {
            Write-InnerLog 'hello-innerlog-test'
            $log = Join-Path $d 'outer.log'
            Assert-True (Test-Path $log) 'outer.log created'
            Assert-True ([bool]((Get-Content $log -Raw) -match '\[inner\] hello-innerlog-test')) 'line is [inner]-tagged and present'
        } finally {
            Restore-YurunaTestEnvironment -Saved $old
            Remove-YurunaTestTempDir $d
        }
    }
    It 'retains a redacted error and stack when an unexpected failure precedes the cycle transcript' {
        Import-Module (Join-Path $here 'Test.RecoveryContract.psm1') -Global -DisableNameChecking
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $here 'Test.InnerRunner.psm1'), [ref]$null, [ref]$null)
        $branch = $ast.Find({ param($node)
            $node -is [Management.Automation.Language.IfStatementAst] -and
                $node.Clauses[0].Item1.Extent.Text -eq '-not $script:CycleRestartHandled'
        }, $true)
        $statements = @($branch.Clauses[0].Item2.Statements)
        $prefix = [Collections.Generic.List[string]]::new()
        foreach ($statement in $statements) {
            if ($statement.Extent.Text -eq 'Write-Output ""') { break }
            $prefix.Add($statement.Extent.Text)
        }
        $handler = [scriptblock]::Create($prefix -join "`n")
        $priorRuntime = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $env:YURUNA_RUNTIME_DIR = Join-Path $TestDrive 'pre-transcript-runtime'
        $null = New-Item -ItemType Directory -Path $env:YURUNA_RUNTIME_DIR
        $CycleCount = 42
        $ConsecutiveCrashes = 0
        $null = @($CycleCount, $ConsecutiveCrashes) # Inputs consumed by the production catch prefix.
        try {
            try { throw 'fixture pre-transcript crash password=diagnostic-secret https://user:diagnostic-url-secret@example.invalid/repo' }
            catch { & $handler }
            $log = Get-Content -LiteralPath (Join-Path $env:YURUNA_RUNTIME_DIR 'outer.log') -Raw
            $log | Should -Match '\[inner\].*cycle 42.*fixture pre-transcript crash'
            $log | Should -Match 'Test.InnerRunner.Tests.ps1'
            $log | Should -Not -Match 'diagnostic-secret|diagnostic-url-secret'
        } finally { Restore-YurunaTestEnvironment -Saved $priorRuntime }
    }
}

Describe 'Inner-cycle child-script import discipline' {
    # Regression guard for the eviction class: scripts the inner cycle &-invokes
    # from inside the Test.InnerRunner module must import the host contract /
    # driver with -Global, or a -Force import pulls it out of the global table
    # and a later contract call from a foreign module (Invoke-Sequence) fails.
    # Inspect Import-Module command nodes to keep quoted script text outside the scan.
    It 'host-contract/driver -Force imports in the &-invoked cycle scripts use -Global' {
        $testRoot = Join-Path $here '../../../operate'
        foreach ($rel in @('Remove-TestVM.ps1', 'service/Start-HostService.ps1')) {
            $path = Join-Path $testRoot $rel
            $name = Split-Path -Leaf $rel
            Assert-True (Test-Path $path) "cycle script exists: $name"
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
            $imports = $ast.FindAll({ param($n)
                $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Import-Module' }, $true)
            foreach ($imp in $imports) {
                $text = $imp.Extent.Text
                if (($text -match 'Test\.HostContract|Yuruna\.Host') -and ($text -match '-Force')) {
                    Assert-True ($text -match '-Global') "$name : host-contract/driver -Force import must use -Global -> $text"
                }
            }
        }
    }
}

Describe 'gitCommits array-shape (double-wrap regression guard)' {
    # New-CycleGitCommitList returns its list via a unary comma (`return ,$list`)
    # so a one-element list does not unroll -- the helper already hands back an
    # array. The status doc's gitCommits must be a FLAT array of {sha,repoUrl}
    # ([{...},{...}]); a nested array ([[{...}]]) is rejected by the status schema
    # reader and by the pool aggregator (json: cannot unmarshal array into the
    # gitCommits struct), which then cannot parse the whole status.json and drops
    # the host from the pool view. Guards the array-double-wrap trap class.
    It 'New-CycleGitCommitList assigned directly yields a flat array of {sha,repoUrl}' {
        InModuleScope Test.InnerRunner {
            $list = New-CycleGitCommitList -GitCommit 'aaaa111' -FrameworkUrl 'https://f/x' `
                -ProjectGitCommit 'bbbb222' -ProjectUrl 'https://p/y'
            if (@($list).Count -ne 2) { throw "expected 2 commits, got $(@($list).Count)" }
            if ($null -eq $list[0].sha) { throw 'element 0 is not a {sha,...} object (nested/double-wrapped)' }
            if ($list[0].sha -ne 'aaaa111') { throw "framework sha wrong: $($list[0].sha)" }
        }
    }
    It 'one-element list (framework only) stays an array, not a bare dict' {
        InModuleScope Test.InnerRunner {
            $list = New-CycleGitCommitList -GitCommit 'aaaa111' -FrameworkUrl 'https://f/x' `
                -ProjectGitCommit $null -ProjectUrl $null
            if (@($list).Count -ne 1) { throw "expected 1 commit, got $(@($list).Count)" }
            if ($null -eq $list[0].sha) { throw 'element 0 is not a {sha,...} object' }
        }
    }
    It 'publishes source evidence only for the actual commit and excludes private proof' {
        InModuleScope Test.InnerRunner {
            $selection = @{selectedSha=('a'*40);source='mirror';verification='mirror-stale';refreshAgeSeconds=300;fallbackReason='origin-transport-failed';proof=@{receipt='private-receipt'};fetchUrl='http://mirror/private';detail='private-output'}
            $list = New-CycleGitCommitList -GitCommit ('a'*40) -FrameworkUrl 'https://user:fixture-secret@example.invalid/framework.git' -FrameworkSelection $selection
            $list[0].verification | Should -BeExactly 'mirror-stale'
            $list[0].refreshAgeSeconds | Should -Be 300
            $list[0].fallbackReason | Should -BeExactly 'origin-transport-failed'
            ($list | ConvertTo-Json -Depth 10) | Should -Not -Match 'fixture-secret|private-receipt|private-output|"proof"|"fetchUrl"'
            { New-CycleGitCommitList -GitCommit ('b'*40) -FrameworkUrl 'https://example.invalid/framework.git' -FrameworkSelection $selection } |
                Should -Throw '*source-provenance-head-mismatch*'
        }
    }
    It 'the call site assigns the helper directly, never wrapped in @() (the trap)' {
        $src = Get-Content -LiteralPath (Join-Path $here 'Test.InnerRunner.psm1') -Raw
        Assert-True ($src -match '\$GitCommitsList\s*=\s*New-CycleGitCommitList') `
            'the call site must assign New-CycleGitCommitList directly'
        Assert-True (-not ($src -match '=\s*@\(\s*New-CycleGitCommitList')) `
            'New-CycleGitCommitList must NOT be wrapped in @() -- that double-wraps gitCommits to [[...]]'
    }
    # Build commit provenance before choosing the cycle branch so orchestration
    # can publish the same source fields as guest cycles.
    It 'builds the list for an orchestration cycle too and hands it to the orchestrator' {
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $here 'Test.InnerRunner.psm1'), [ref]$null, [ref]$null)
        $assignment = $ast.Find({ param($node)
            $node -is [Management.Automation.Language.AssignmentStatementAst] -and
                $node.Left.Extent.Text -eq '$GitCommitsList' -and
                $node.Right.Extent.Text -match '^New-CycleGitCommitList\b'
        }, $true)
        Assert-NotNull $assignment 'fixture sanity: the helper is assigned'
        for ($node = $assignment.Parent; $node; $node = $node.Parent) {
            if ($node -is [Management.Automation.Language.IfStatementAst]) {
                Assert-False (@($node.Clauses | ForEach-Object { $_.Item1.Extent.Text }) -contains '$isOrchestrationCycle') `
                    'the list is built outside the branch that separates orchestration cycles'
            }
        }
        $dispatch = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-OrchestrationSequence' }, $true))
        Assert-Equal -Expected 1 -Actual $dispatch.Count -Because 'fixture sanity: one orchestration dispatch'
        $elements = $dispatch[0].CommandElements
        $index = -1
        for ($i = 0; $i -lt $elements.Count; $i++) {
            if ($elements[$i] -is [Management.Automation.Language.CommandParameterAst] -and $elements[$i].ParameterName -eq 'GitCommits') { $index = $i }
        }
        Assert-True ($index -gt 0) 'the dispatch passes -GitCommits'
        Assert-StringEqual '$GitCommitsList' $elements[$index + 1].Extent.Text 'the dispatch hands over the list the helper built'
    }
    It 'the call site passes the web-resolved project URL, not the raw configured value' {
        # repositories.projectUrl may be a local clone path or an ssh remote --
        # valid clone sources a browser cannot open. The status page and pool
        # dashboard only link http(s) repoUrl values, so the call site must hand
        # New-CycleGitCommitList the shared project reference's resolved URL
        # (which retains non-web provenance when nothing resolves) or the project
        # commit renders unlinked on every status surface.
        $src = Get-Content -LiteralPath (Join-Path $here 'Test.InnerRunner.psm1') -Raw
        Assert-True ($src -match 'Get-ProjectGitCommitReference\s+-RepoRoot\s+\$RepoRoot\s+-ProjectUrl\s+\$projUrl') `
            'the runner must resolve project provenance through the shared helper'
        Assert-True ($src -match '\$projLinkUrl\s*=\s*if\s*\(\$projectCommitReference\)\s*\{\s*\$projectCommitReference\.repoUrl\s*\}') `
            'the commit link must use the shared reference URL'
        Assert-True ($src -match '-ProjectUrl\s+\$projLinkUrl') `
            'New-CycleGitCommitList must receive the resolved $projLinkUrl'
        Assert-True (-not ($src -match '-ProjectGitCommit\s+\$ProjectGitCommit\s+-ProjectUrl\s+\$projUrl\b')) `
            'the raw $projUrl must not reach New-CycleGitCommitList directly'
    }
}

Describe 'Cycle source provenance with installed Git revisions' {
    BeforeAll {
        Import-Module (Join-Path $here 'Test.HostGit.psm1') -Global -DisableNameChecking
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $here 'Test.InnerRunner.psm1'), [ref]$null, [ref]$null)
        $assignment = $ast.Find({ param($node)
            $node -is [Management.Automation.Language.AssignmentStatementAst] -and
                $node.Left.Extent.Text -eq '$GitCommitsList' -and
                $node.Right.Extent.Text -match '^New-CycleGitCommitList\b'
        }, $true)
        $assignment | Should -Not -BeNullOrEmpty
        $script:ProvenanceProduction = [scriptblock]::Create(@'
param($Fixture)
$RepoRoot = $Fixture.RepoRoot
$Config = @{repositories=@{frameworkUrl='https://github.com/fixture/framework'}}
$GitCommit = Get-CurrentGitCommit -RepoRoot $RepoRoot
$projectReference = Get-ProjectGitCommitReference -RepoRoot $RepoRoot -ProjectUrl 'https://github.com/fixture/project'
$ProjectGitCommit = $projectReference.sha
$projLinkUrl = $projectReference.repoUrl
$sourceHandoff = @{framework=$Fixture.Framework}
$projectSourceSelection = $Fixture.Project
'@ + "`n" + $assignment.Extent.Text + "`nreturn ,`$GitCommitsList")
    }
    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $project = Join-Path $root 'data/work/project'
        foreach ($path in @($root, $project)) {
            $null = New-YurunaTestGitRepository -Path $path -File @{ 'source.txt' = $path } -CommitMessage 'source'
        }
        $script:ProvenanceFixture = @{
            RepoRoot=$root
            Framework=@{selectedSha=([string](& git -C $root rev-parse HEAD)).Trim();source='origin';verification='origin-direct';fallbackReason='mirror-untrusted'}
            Project=@{selectedSha=([string](& git -C $project rev-parse HEAD)).Trim();source='origin';verification='origin-direct';fallbackReason='mirror-untrusted'}
        }
    }
    It 'publishes full source selections while preserving the actual short display hashes' {
        $list = & (Get-Module Test.InnerRunner) $script:ProvenanceProduction $script:ProvenanceFixture
        $list.Count | Should -Be 2
        $list[0].sha | Should -BeExactly (Get-CurrentGitCommit -RepoRoot $script:ProvenanceFixture.RepoRoot)
        $list[1].sha | Should -BeExactly (Get-ProjectGitCommitReference -RepoRoot $script:ProvenanceFixture.RepoRoot -ProjectUrl 'https://github.com/fixture/project').sha
        $list[0].sha.Length | Should -BeLessThan 40
        $list[1].sha.Length | Should -BeLessThan 40
        $list[0].selectedSha | Should -BeExactly $script:ProvenanceFixture.Framework.selectedSha
        $list[1].selectedSha | Should -BeExactly $script:ProvenanceFixture.Project.selectedSha
        @($list | Where-Object fallbackReason -NE mirror-untrusted).Count | Should -Be 0
    }
    It 'rejects a different full <Kind> revision even when its display prefix matches' -ForEach @(
        @{Kind='Framework'}, @{Kind='Project'}
    ) {
        $selection = $script:ProvenanceFixture[$Kind]
        $last = if ($selection.selectedSha.EndsWith('0')) { '1' } else { '0' }
        $selection.selectedSha = $selection.selectedSha.Substring(0, 39) + $last
        { & (Get-Module Test.InnerRunner) $script:ProvenanceProduction $script:ProvenanceFixture } |
            Should -Throw '*source-provenance-head-mismatch*'
    }
    It 'does not attest the framework checkout as a project when project metadata is missing' {
        Remove-Item -LiteralPath (Join-Path $script:ProvenanceFixture.RepoRoot 'data/work/project/.git') -Recurse -Force
        $script:ProvenanceFixture.Project.selectedSha = $script:ProvenanceFixture.Framework.selectedSha
        # Keep a project entry to exercise the attestation boundary even when
        # the metadata producer correctly refuses the missing checkout.
        $code = $script:ProvenanceProduction.ToString().Replace('$ProjectGitCommit = $projectReference.sha', '$ProjectGitCommit = $GitCommit').
            Replace('$projLinkUrl = $projectReference.repoUrl', '$projLinkUrl = "https://github.com/fixture/project"')
        { & (Get-Module Test.InnerRunner) ([scriptblock]::Create($code)) $script:ProvenanceFixture } |
            Should -Throw '*source-provenance-head-mismatch*'
    }
}

Describe 'Cycle VM naming strategy (one naming prefix vs many sweep prefixes)' {
    # Composing a VM name takes exactly ONE prefix; sweeping disposable VMs
    # matches MANY. Feeding the sweep list to the name composer binds a
    # [string[]] to a [string] parameter, which an advanced function refuses
    # ("Cannot process argument transformation on parameter 'Prefix'. Cannot
    # convert value to type System.String") -- a simple function would silently
    # join the entries with a space instead and mis-name every guest. Either way
    # the cycle dies before its first guest, and ANY config whose
    # vmStart.cleanupVMNamePrefixes adds a second prefix reaches that state.
    It 'keeps Prefix a single string while SweepPrefixes carries every disposable prefix' {
        InModuleScope Test.InnerRunner {
            $cfg = @{ vmStart = @{
                testVMNamePrefix      = 'test-'
                cleanupVMNamePrefixes = @('amisad-', 'test-')
            } }
            $strategy = Resolve-CycleVMNamingStrategy -Config $cfg -PoolCycle $false -HostID ''
            if ($strategy.Prefix -isnot [string]) {
                throw "Prefix must be a single string, got [$($strategy.Prefix.GetType().Name)]"
            }
            if ($strategy.Prefix -ne 'test-') { throw "naming prefix wrong: $($strategy.Prefix)" }
            $sweep = @($strategy.SweepPrefixes)
            # Two, not three: the sweep set always carries the naming prefix and
            # de-duplicates, so the 'test-' repeated in cleanupVMNamePrefixes
            # collapses into the one contributed by testVMNamePrefix.
            if ($sweep.Count -ne 2) { throw "expected 2 sweep prefixes, got $($sweep.Count): $($sweep -join ',')" }
            if ($sweep -notcontains 'amisad-') { throw 'the project prefix must stay in the sweep set' }
        }
    }
    It 'composes the VM name map when several cleanup prefixes are configured' {
        InModuleScope Test.InnerRunner {
            $cfg = @{ vmStart = @{
                testVMNamePrefix      = 'test-'
                cleanupVMNamePrefixes = @('amisad-', 'test-')
            } }
            $strategy = Resolve-CycleVMNamingStrategy -Config $cfg -PoolCycle $false -HostID ''
            $map = New-CycleVMNameMap -GuestList @('ubuntu2404') -Prefix $strategy.Prefix -HostID $strategy.PoolHostId
            if ($map['ubuntu2404'] -ne 'test-ubuntu2404-01') {
                throw "expected 'test-ubuntu2404-01', got '$($map['ubuntu2404'])'"
            }
        }
    }
    It 'the sweep call sites receive the sweep list, not the naming prefix' {
        $src = Get-Content -LiteralPath (Join-Path $here 'Test.InnerRunner.psm1') -Raw
        Assert-True ($src -match 'Remove-CycleStartOrphanVM\s+-TestRoot\s+\$TestRoot\s+-Prefix\s+\$_sweepPrefixes') `
            'the cycle-start sweep must get every disposable prefix, not just the naming one'
        Assert-True ($src -match 'Remove-CycleTeardownOrphanVM\s+.*-Prefix\s+\$_sweepPrefixes') `
            'the teardown sweep must get every disposable prefix, not just the naming one'
        Assert-True ($src -match 'New-CycleVMNameMap\s+-GuestList\s+\$GuestList\s+-Prefix\s+\$Prefix\b') `
            'the name composer must get the single naming prefix, never the sweep list'
    }
}

Describe 'Cycle pause after VM cleanup' {
    BeforeAll {
        $source = Get-Content -LiteralPath (Join-Path $here 'Test.InnerRunner.psm1') -Raw
        $start = $source.IndexOf('    Write-InnerLog "[cycle $CycleCount] cycle-end accounting complete')
        $end = $source.IndexOf('    # Cycle worker:', $start)
        $script:Boundary = 'do {' + $source.Substring($start, $end - $start) + '} while ($false)'
    }
    BeforeEach {
        $script:BoundaryEnv = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR', 'YURUNA_CYCLE_GENERATION'
        $root = New-YurunaTestTempDir -Prefix 'yrn-boundary'
        $env:YURUNA_RUNTIME_DIR = $root
        $env:YURUNA_CYCLE_GENERATION = 'a' * 32 + ':7'
        $null = New-Item -ItemType Directory -Path (Join-Path $root 'operate'), (Join-Path $root 'framework/runner')
    }
    AfterEach {
        Restore-YurunaTestEnvironment -Saved $script:BoundaryEnv
        Remove-YurunaTestTempDir $root
    }
    It 'makes an inventory check for a pause after an update (<Inventory>)' -ForEach @(
        @{ Inventory = 'empty'; Expected = $true }
        @{ Inventory = 'temporary VM'; Expected = $false }
        @{ Inventory = 'error'; Expected = $false }
        @{ Inventory = 'diagnostic hold'; Expected = $false }
    ) {
        InModuleScope Test.InnerRunner -Parameters @{ Inventory = $Inventory; Expected = $Expected } {
            param($Inventory, $Expected)
            $null = $Inventory, $Expected
            $root = $env:YURUNA_RUNTIME_DIR
            $flag = Join-Path $root 'control.cycle-pause'
            $null = Write-YurunaRunnerCycleRecord -RuntimeDir $root -Process (Get-Process -Id $PID).Parent `
                -Cycle 7 -CycleGeneration $env:YURUNA_CYCLE_GENERATION -Confirm:$false
            Set-Content -LiteralPath $flag -Value ([datetime]::UtcNow.ToString('o'))
            function Get-VMName {
                param($Prefix)
                if (($Prefix -join ',') -ne 'test-,extra-') { throw 'prefix' }
                if ($Inventory -eq 'error') { throw 'inventory' }
                if ($Inventory -eq 'temporary VM') { 'extra-guest' }
            }
            function Get-DiagnosticVMPreservation { $Inventory -eq 'diagnostic hold' }
            function Get-PauseFlagStamp { [IO.File]::ReadAllText($flag).Trim() }
            $config = @{ vmStart = @{ cleanupVMNamePrefixes = @('extra-') } }
            $result = Wait-YurunaHeldControlBarrier -RuntimeDir $root -StepHeartbeatFile (Join-Path $root 'heartbeat') `
                -ShutdownState @{ Requested = $false } -Config $config -PollDelay {
                    Assert-Equal $Expected (Test-YurunaCyclePauseReached -RuntimeDir $root)
                    [IO.File]::Delete($flag)
                    1
                } 6>$null
            Assert-Equal 'released' $result.Outcome
            Assert-False (Test-Path -LiteralPath (Join-Path $root 'runner.cycle-pause.json'))
        }
    }
    It 'sends the correct pause signal during <Case>' -ForEach @(
        @{ Case = 'shutdown'; Sweep = 'exit 0'; Expected = 'cleanup' }
        @{ Case = 'a VM removal failure'; Sweep = 'exit 1'; Expected = 'cleanup,waiting' }
        @{ Case = 'an inventory error'; Sweep = 'throw "inventory"'; Expected = 'cleanup,waiting' }
        @{ Case = 'a diagnostic hold'; Sweep = 'exit 0'; Expected = 'waiting' }
        @{ Case = 'a stop failure for a managed VM'; Sweep = 'exit 0'; Expected = 'cleanup,waiting' }
        @{ Case = 'an exception with a managed VM'; Sweep = 'exit 0'; Expected = 'cleanup,waiting' }
        @{ Case = 'a pause at the end of a cycle'; Sweep = 'exit 0'; Expected = 'cleanup,sequence_paused,confirmed,sequence_resumed' }
        @{ Case = 'a pause in the interval between cycles'; Sweep = 'exit 0'; Expected = 'cleanup,sequence_paused,confirmed,sequence_resumed' }
        @{ Case = 'a stop during the pause'; Sweep = 'exit 0'; Expected = 'cleanup,sequence_paused,confirmed' }
        @{ Case = 'a new request between polls'; Sweep = 'exit 0'; Expected = 'cleanup,sequence_paused,confirmed,sequence_paused,confirmed,sequence_resumed' }
    ) {
        Set-Content -LiteralPath (Join-Path $root 'operate/Remove-TestVM.ps1') -Value @(
            'param($Prefix, [switch]$Quiet)'
            'if ($Prefix -ne "test-" -or -not $Quiet) { throw "prefix" }'
            '$calls.Add("cleanup")', $Sweep)
        $calls = [Collections.Generic.List[string]]::new()
        InModuleScope Test.InnerRunner -Parameters @{ Case = $Case; Calls = $calls; Code = $script:Boundary } {
            param($Case, $Calls, $Code)
            $root = $env:YURUNA_RUNTIME_DIR
            $TestRoot = Join-Path $root 'framework/runner'
            $flag = Join-Path $root 'control.cycle-pause'
            $CycleCount = 7
            $CycleDelaySeconds = [int]($Case -eq 'a pause in the interval between cycles')
            $StepHeartbeatFile = Join-Path $root 'heartbeat'
            $ShutdownState = @{ Requested = $Case -eq 'shutdown' }
            $_sweepPrefixes = @('test-')
            $guestIterState = if ($Case -eq 'a stop failure for a managed VM') { @{ ManagedSnapshotId = 'baseline'; Control = 'break' } } else { @{} }
            if ($Case -eq 'an exception with a managed VM') { $guestIterState = @{ ManagedSnapshotId = 'baseline'; Control = 'proceed' } }
            function Get-VMState { if ($Case -eq 'an exception with a managed VM') { 'running' } else { 'unknown' } }
            $script:DiagnosticPreservedVMName = ''
            $null = $Calls, $TestRoot, $CycleCount, $StepHeartbeatFile, $_sweepPrefixes, $guestIterState
            $null = Write-YurunaRunnerCycleRecord -RuntimeDir $root -Process (Get-Process -Id $PID).Parent `
                -Cycle 7 -CycleGeneration $env:YURUNA_CYCLE_GENERATION -Confirm:$false
            if (-not $CycleDelaySeconds) { Set-Content -LiteralPath $flag -Value ([datetime]::UtcNow.ToString('o')) }
            function Get-DiagnosticVMPreservation { $Case -eq 'a diagnostic hold' }
            function Write-InnerLog { }
            function Wait-WithProgress { Set-Content -LiteralPath $flag -Value ([datetime]::UtcNow.ToString('o')) }
            function Get-PauseFlagStamp { [IO.File]::ReadAllText($flag).Trim() }
            function Get-PollDelayMs {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
                    Justification = 'The test uses the name of the runner function.')]
                param()
                1
            }
            function Send-CyclePauseEvent { param($EventName) $Calls.Add($EventName) }
            function Write-RunnerStepHeartbeat {
                if (Test-YurunaCyclePauseReached -RuntimeDir $root) { $Calls.Add('confirmed') } else { $Calls.Add('waiting') }
                if ($Case -eq 'a stop during the pause') { $ShutdownState.Requested = $true }
                elseif ($Case -eq 'a new request between polls' -and $Calls.Count -eq 3) {
                    Set-Content -LiteralPath $flag -Value ([datetime]::UtcNow.AddSeconds(5).ToString('o'))
                    Assert-False (Test-YurunaCyclePauseReached -RuntimeDir $root)
                }
                else { [IO.File]::Delete($flag) }
            }
            $null = . ([scriptblock]::Create($Code)) 3>$null 6>$null
            Assert-False (Test-Path -LiteralPath (Join-Path $root 'runner.cycle-pause.json'))
        }
        Assert-Equal $Expected ($calls -join ',')
    }
}

Describe 'Get-GitHubConnectivityDiagnostic' {
    # The DNS/TCP probe lifted out of the git-pull-failure path. It does real
    # network I/O, so the guard is on the STABLE contract shape (three typed
    # keys) -- true both online (DnsResolved/TcpConnected true, empty Message) and offline
    # (false + a message), so the assertion is network-independent.
    It 'returns a hashtable with typed DnsResolved/TcpConnected/Message' {
        InModuleScope Test.InnerRunner {
            $r = Get-GitHubConnectivityDiagnostic
            if ($r -isnot [hashtable]) { throw "expected hashtable, got $($r.GetType().Name)" }
            foreach ($k in 'DnsResolved', 'TcpConnected', 'Message') {
                if (-not $r.ContainsKey($k)) { throw "missing key: $k" }
            }
            if ($r.DnsResolved -isnot [bool]) { throw 'DnsResolved not [bool]' }
            if ($r.TcpConnected -isnot [bool]) { throw 'TcpConnected not [bool]' }
            if ($null -eq $r.Message) { throw 'Message is null' }
            # Message is empty only when both probes pass; nonempty otherwise.
            if (($r.DnsResolved -and $r.TcpConnected) -and $r.Message -ne '') { throw "Message should be empty on success: '$($r.Message)'" }
            if ((-not ($r.DnsResolved -and $r.TcpConnected)) -and $r.Message -eq '') { throw 'Message should describe the failing probe' }
        }
    }
}

Describe 'Framework update failure details' {
    It 'prints the actual <Kind> reason without unrelated rebase or network advice' -TestCases @(
        @{ Kind = 'operator-file collision'; Reason = "Framework update would replace operator path 'local.txt'. No files were replaced." }
        @{ Kind = 'configured-remote failure'; Reason = 'Framework fetch failed: file:///operator/releases is unavailable.' }
    ) {
        param($Reason)
        InModuleScope Test.InnerRunner -Parameters @{ Reason = $Reason } {
            param($Reason)
            $output = @(Write-GitPullFailureBanner -ErrorMessage $Reason)
            $output | Should -Contain $Reason
            ($output -join "`n") | Should -Not -Match 'rebase|merge manually|ping|8\.8\.8\.8'
        }
    }
}

Describe 'Write-CycleInfraFailure' {
    # See https://yuruna.link/42e220c4-0014
    # Global builder stubs must resolve from the module before an infra record is written.
    It 'resolves the -Global builders from module scope and writes last_failure.json' {
        $tmp = New-YurunaTestTempDir -Prefix 'yrn-infra'
        $oldLogDir = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR'
        $env:YURUNA_LOG_DIR = $tmp
        $global:__yrnInfraEventSent = $false
        # Each stub mirrors the signature of the -Global builder Write-CycleInfraFailure
        # binds by name; a parameter cannot be dropped just because this body ignores it.
        function global:New-InfraFailureRecord {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global builder signature Write-CycleInfraFailure binds by name; the test asserts only on the fields it does thread through.')]
            param($Stage, $FailureClass, $Severity, $GuestKey, $VMName, $HostPlatform, $ErrorMessage)
            @{ File  = [ordered]@{ stage = $Stage; failureClass = $FailureClass; hostPlatform = $HostPlatform; errorMessage = $ErrorMessage }
               Event = [ordered]@{ stage = $Stage } }
        }
        function global:Write-YurunaStateFile {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global writer signature bound by name; -Confirm is part of that contract even though this stub writes unconditionally.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                Justification = '-Confirm is a plain pass-through switch in the real builder signature being mirrored; SupportsShouldProcess would add a real confirmation prompt and hang the unattended run.')]
            param($Path, $Content, [switch]$Confirm)
            [System.IO.File]::WriteAllText($Path, $Content); $Path
        }
        function global:Send-CycleEventSafely {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global event-sink signature bound by name; the test asserts the call HAPPENED, not the record contents.')]
            param($EventRecord)
            $global:__yrnInfraEventSent = $true
        }
        function global:Set-LastFailureSummary {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global summary-sink signature bound by name; it deliberately swallows the call so no summary file is written.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                Justification = '-Confirm is a plain pass-through switch in the real builder signature being mirrored; SupportsShouldProcess would add a real confirmation prompt and hang the unattended run.')]
            param($FailureClass, $Severity, $SequenceName, $GuestKey, $StepName, $ErrorMessage, $VMName, [switch]$Confirm)
        }
        try {
            InModuleScope Test.InnerRunner {
                Write-CycleInfraFailure -Stage 'TestStage' -FailureClass 'test_class' -Severity 'hard' `
                    -GuestKey '(gk)' -VMName '(vm)' -ErrorMessage 'boom' -HostPlatform 'host.test'
            }
            $failFile = Join-Path $tmp 'last_failure.json'
            if (-not (Test-Path -LiteralPath $failFile)) {
                throw 'last_failure.json was NOT written: Write-CycleInfraFailure could not resolve the -Global builders (silent-failure regression).'
            }
            $doc = Get-Content -LiteralPath $failFile -Raw | ConvertFrom-Json
            if ($doc.failureClass -ne 'test_class') { throw "failureClass not recorded: '$($doc.failureClass)'" }
            if ($doc.hostPlatform -ne 'host.test') { throw "HostPlatform not threaded into the record: '$($doc.hostPlatform)'" }
            if (-not $global:__yrnInfraEventSent) { throw 'Send-CycleEventSafely was not invoked.' }
        } finally {
            Remove-Item function:New-InfraFailureRecord, function:global:Write-YurunaStateFile, function:global:Send-CycleEventSafely, function:global:Set-LastFailureSummary -ErrorAction SilentlyContinue
            Remove-Variable -Name __yrnInfraEventSent -Scope Global -ErrorAction SilentlyContinue
            Restore-YurunaTestEnvironment -Saved $oldLogDir
            Remove-YurunaTestTempDir $tmp
        }
    }
    It 'is a no-op (never throws) when no record dir is resolvable' {
        $oldLogDir = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR'
        Remove-Item Env:YURUNA_LOG_DIR -ErrorAction SilentlyContinue
        $savedCycleGlobals = Save-YurunaTestGlobal -Name '__YurunaCycleFolder'
        Set-YurunaTestGlobal -Value @{ __YurunaCycleFolder = $null }
        try {
            InModuleScope Test.InnerRunner {
                Write-CycleInfraFailure -Stage 'S' -FailureClass 'C' -HostPlatform 'H'
            }
            # reaching here == did not throw
        } finally {
            Restore-YurunaTestEnvironment -Saved $oldLogDir
            Restore-YurunaTestGlobal -Saved $savedCycleGlobals
        }
    }
    # A provisioning failure on the second guest must not be filed under the
    # first guest's record, which the root still holds.
    It 'replaces <Case>' -TestCases @(
        @{ Case = 'another guest''s record from before this iteration'; RecordedGuest = 'guest.a'; IterationOffsetSeconds = 60; Replaced = $true }
        @{ Case = 'this guest''s record from an earlier iteration'; RecordedGuest = 'guest.b'; IterationOffsetSeconds = 60; Replaced = $true }
        @{ Case = 'nothing written during this iteration'; RecordedGuest = 'guest.a'; IterationOffsetSeconds = -60; Replaced = $false }
        @{ Case = 'nothing outside a guest iteration'; RecordedGuest = 'guest.a'; IterationOffsetSeconds = $null; Replaced = $false }
    ) {
        param($Case, $RecordedGuest, $IterationOffsetSeconds, $Replaced)
        $null = $Case
        $tmp = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        $oldLogDir = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR'
        $env:YURUNA_LOG_DIR = $tmp
        $failFile = Join-Path $tmp 'last_failure.json'
        Set-Content -LiteralPath $failFile -Value (@{ guestKey = $RecordedGuest; failureClass = 'ocr_timeout'; stage = 'Sequence' } | ConvertTo-Json)
        function global:New-InfraFailureRecord {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global builder signature Write-CycleInfraFailure binds by name; the test reads back only the fields it threads through.')]
            param($Stage, $FailureClass, $Severity, $GuestKey, $VMName, $HostPlatform, $ErrorMessage, $HostMemory, $HostStorage, $DependencyFailures)
            @{ File = [ordered]@{ guestKey = $GuestKey; failureClass = $FailureClass; stage = $Stage }; Event = [ordered]@{ stage = $Stage } }
        }
        function global:Write-YurunaStateFile {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global writer signature bound by name; -Confirm is part of that contract even though this stub writes unconditionally.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                Justification = '-Confirm is a plain pass-through switch in the real builder signature being mirrored; SupportsShouldProcess would add a real confirmation prompt and hang the unattended run.')]
            param($Path, $Content, [switch]$Confirm)
            [System.IO.File]::WriteAllText($Path, $Content); $Path
        }
        try {
            InModuleScope Test.InnerRunner -Parameters @{ Offset = $IterationOffsetSeconds } {
                param($Offset)
                $prior = $script:GuestIterationStartedUtc
                try {
                    $script:GuestIterationStartedUtc = if ($null -eq $Offset) { $null } else { [datetime]::UtcNow.AddSeconds($Offset) }
                    Write-CycleInfraFailure -Stage 'Start-YurunaVM' -FailureClass 'provisioning_failure' -GuestKey 'guest.b' -HostPlatform 'host.test'
                } finally { $script:GuestIterationStartedUtc = $prior }
            }
            $doc = Get-Content -LiteralPath $failFile -Raw | ConvertFrom-Json
            if ($Replaced) {
                $doc.guestKey | Should -Be 'guest.b'
                $doc.failureClass | Should -Be 'provisioning_failure'
            } else {
                $doc.failureClass | Should -Be 'ocr_timeout' -Because 'a record this iteration wrote, or one nothing shows to be stale, is kept'
            }
        } finally {
            Remove-Item function:global:New-InfraFailureRecord, function:global:Write-YurunaStateFile -ErrorAction SilentlyContinue
            Restore-YurunaTestEnvironment -Saved $oldLogDir
        }
    }

    It 'forwards the installer cause of a kept record on the only event the pool receives' -TestCases @(
        @{ Case = 'a cause on record'; Recorded = @{ kind = 'apt-unreachable'; summary = 'apt could not connect to 192.0.2.1:3128' }; Expected = 'apt-unreachable: apt could not connect to 192.0.2.1:3128' },
        @{ Case = 'no cause on record'; Recorded = $null; Expected = $null }
    ) {
        param($Case, $Recorded, $Expected)
        $null = $Case
        # A lab stage's sequence runs apart from the cycle's event stream, so its
        # failure reaches the pool only through this stage's infra event.
        $tmp = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        $oldLogDir = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR'
        $env:YURUNA_LOG_DIR = $tmp
        Set-Content -LiteralPath (Join-Path $tmp 'last_failure.json') -Value (
            @{ reason = 'step'; context = @{ causeDetail = @{ installerFailure = $Recorded } } } | ConvertTo-Json -Depth 6)
        $script:sentEvent = $null
        function global:New-InfraFailureRecord {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global builder signature Write-CycleInfraFailure binds by name; the test reads back only the event.')]
            param($Stage, $FailureClass, $Severity, $GuestKey, $VMName, $HostPlatform, $ErrorMessage, $HostMemory, $HostStorage, $DependencyFailures)
            @{ File = [ordered]@{ stage = $Stage }; Event = @{ stage = $Stage } }
        }
        function global:Write-YurunaStateFile {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global writer signature; a kept record must never reach it.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                Justification = '-Confirm is a plain pass-through switch in the real builder signature being mirrored.')]
            param($Path, $Content, [switch]$Confirm)
            throw 'a record this iteration wrote must be kept'
        }
        function global:Send-CycleEventSafely { param($EventRecord) $global:__InfraEventSent = $EventRecord }
        try {
            InModuleScope Test.InnerRunner {
                $prior = $script:GuestIterationStartedUtc
                try {
                    $script:GuestIterationStartedUtc = [datetime]::UtcNow.AddMinutes(-5)
                    Write-CycleInfraFailure -Stage 'initialize-lab' -FailureClass 'pattern_matched_failure' -GuestKey '(orchestration)' -HostPlatform 'host.test'
                } finally { $script:GuestIterationStartedUtc = $prior }
            }
            $global:__InfraEventSent | Should -Not -BeNullOrEmpty -Because 'the event still goes out'
            $global:__InfraEventSent['causeInstallerFailure'] | Should -Be $Expected
        } finally {
            Remove-Item function:global:New-InfraFailureRecord, function:global:Write-YurunaStateFile, function:global:Send-CycleEventSafely -ErrorAction SilentlyContinue
            Remove-Variable -Scope Global -Name __InfraEventSent -ErrorAction SilentlyContinue
            Restore-YurunaTestEnvironment -Saved $oldLogDir
        }
    }

    It 'names the VM, sequence, step and nested run of the engine record the stage''s run kept on its event (<Case>)' -TestCases @(
        @{ Case = 'a host action that named no VM'; StageVm = ''; ExpectedVm = 'test-guest.ubuntu.server.24-01' },
        @{ Case = 'a stage that named its own VM'; StageVm = 'stage-vm'; ExpectedVm = 'stage-vm' }
    ) {
        param($Case, $StageVM, $ExpectedVM)
        $null = $Case
        # Every lab stage's VM shares one name and one start sequence, so the
        # nested run is what tells the pool which stage failed, and the step
        # and the apt stall read inside it say what failed there.
        $tmp = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        $oldLogDir = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR'
        $env:YURUNA_LOG_DIR = $tmp
        $action = 'fetchAndExecute: "/usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/ubuntu.server.24/ubuntu.server.24.update.sh"'
        $stall = 'attempt 1,2 of 2 killed at 300s (rc=124) via 192.0.2.10:3128; pending archive.ubuntu.com/ubuntu resolute-backports'
        Set-Content -LiteralPath (Join-Path $tmp 'last_failure.json') -Value (@{
            reason = 'step'; vmName = 'test-guest.ubuntu.server.24-01'; sequenceName = 'start.guest.ubuntu.server.24'; action = $action
            context = @{ nestedNode = 'initialize-lab_workload.guest.ubuntu.server.24.lab-core.deploy'; causeDetail = @{ aptUpdateStall = @{ summary = $stall } } }
        } | ConvertTo-Json -Depth 6)
        function global:New-InfraFailureRecord {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global builder signature Write-CycleInfraFailure binds by name; the test reads back only the event.')]
            param($Stage, $FailureClass, $Severity, $GuestKey, $VMName, $HostPlatform, $ErrorMessage, $HostMemory, $HostStorage, $DependencyFailures)
            @{ File = [ordered]@{ stage = $Stage }
               Event = @{ timestamp = '2026-01-02T03:04:05Z'; event = 'step_failure'; actionVerb = $Stage; action = $Stage; vmName = $VMName; sequenceName = '' } }
        }
        function global:Write-YurunaStateFile {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global writer signature; a kept record must never reach it.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                Justification = '-Confirm is a plain pass-through switch in the real builder signature being mirrored.')]
            param($Path, $Content, [switch]$Confirm)
            throw 'a record this iteration wrote must be kept'
        }
        function global:Send-CycleEventSafely { param($EventRecord) $global:__InfraEventSent = $EventRecord }
        try {
            InModuleScope Test.InnerRunner -Parameters @{ StageVm = $StageVM } {
                param($StageVM)
                $prior = $script:GuestIterationStartedUtc
                try {
                    # An orchestration cycle runs no guest iteration.
                    $script:GuestIterationStartedUtc = $null
                    Write-CycleInfraFailure -Stage 'initialize-lab' -FailureClass 'pattern_matched_failure' -GuestKey '(orchestration)' -VMName $StageVM -HostPlatform 'host.test' `
                        -SinceUtc ([datetime]::UtcNow.AddMinutes(-5))
                } finally { $script:GuestIterationStartedUtc = $prior }
            }
            $sent = $global:__InfraEventSent
            $sent['vmName'] | Should -Be $ExpectedVM -Because 'a VM the stage named itself is kept'
            $sent['sequenceName'] | Should -Be 'start.guest.ubuntu.server.24'
            $sent['action'] | Should -Be $action
            $sent['actionVerb'] | Should -Be 'initialize-lab' -Because 'the stage stays named'
            $sent['nestedNode'] | Should -Be 'initialize-lab_workload.guest.ubuntu.server.24.lab-core.deploy'
            $sent['causeAptUpdateStall'] | Should -Be $stall
            @(Get-CycleEventSchemaViolation -Record $sent) | Should -BeNullOrEmpty -Because 'the lifted fields must satisfy the typed-field contract'
        } finally {
            Remove-Item function:global:New-InfraFailureRecord, function:global:Write-YurunaStateFile, function:global:Send-CycleEventSafely -ErrorAction SilentlyContinue
            Remove-Variable -Scope Global -Name __InfraEventSent -ErrorAction SilentlyContinue
            Restore-YurunaTestEnvironment -Saved $oldLogDir
        }
    }

    It 'keeps the stage''s own step and VM on its event when the kept record is <Case>' -TestCases @(
        @{ Case = 'an engine record from before the stage began'; Reason = 'step'; RecordAgeMinutes = 60; Stage = 'initialize-lab'; StageStartedMinutesAgo = 0 },
        @{ Case = 'an engine record and the stage runs no engine'; Reason = 'step'; RecordAgeMinutes = 0; Stage = 'GitPull'; StageStartedMinutesAgo = $null },
        @{ Case = 'another stage''s infra record'; Reason = 'infra'; RecordAgeMinutes = 0; Stage = 'GetImage'; StageStartedMinutesAgo = 5 }
    ) {
        param($Case, $Reason, $RecordAgeMinutes, $Stage, $StageStartedMinutesAgo)
        $null = $Case
        # Nothing marks a guest iteration before the first guest starts or in an
        # orchestration cycle, so any record at the log root is kept; only one
        # the engine wrote while this stage ran describes this failure.
        $tmp = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        $oldLogDir = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR'
        $env:YURUNA_LOG_DIR = $tmp
        $failFile = Join-Path $tmp 'last_failure.json'
        $kept = if ($Reason -eq 'infra') {
            @{ reason = 'infra'; action = 'folder-check'; actionVerb = 'folder-check'; vmName = ''; sequenceName = ''; guestKey = 'guest.a'; context = @{ stage = 'folder-check' } }
        } else {
            @{ reason = 'step'; vmName = 'test-guest.ubuntu.server.24-01'; sequenceName = 'start.guest.ubuntu.server.24'
               action = 'fetchAndExecute: "/usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/ubuntu.server.24/ubuntu.server.24.update.sh"'
               context = @{ nestedNode = 'initialize-lab_workload.guest.ubuntu.server.24.lab-core.deploy'
                   causeDetail = @{ aptUpdateStall = @{ summary = 'attempt 1,2 of 2 killed at 300s (rc=124) via 192.0.2.10:3128' } } } }
        }
        Set-Content -LiteralPath $failFile -Value ($kept | ConvertTo-Json -Depth 6)
        if ($RecordAgeMinutes -gt 0) { (Get-Item -LiteralPath $failFile).LastWriteTimeUtc = [datetime]::UtcNow.AddMinutes(-$RecordAgeMinutes) }
        function global:New-InfraFailureRecord {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global builder signature Write-CycleInfraFailure binds by name; the test reads back only the event.')]
            param($Stage, $FailureClass, $Severity, $GuestKey, $VMName, $HostPlatform, $ErrorMessage, $HostMemory, $HostStorage, $DependencyFailures)
            @{ File = [ordered]@{ stage = $Stage }; Event = @{ actionVerb = $Stage; action = $Stage; vmName = $VMName; sequenceName = '' } }
        }
        function global:Write-YurunaStateFile {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global writer signature; a kept record must never reach it.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                Justification = '-Confirm is a plain pass-through switch in the real builder signature being mirrored.')]
            param($Path, $Content, [switch]$Confirm)
            throw 'a record kept outside a guest iteration must never be replaced'
        }
        function global:Send-CycleEventSafely { param($EventRecord) $global:__InfraEventSent = $EventRecord }
        try {
            InModuleScope Test.InnerRunner -Parameters @{ Stage = $Stage; StartedMinutesAgo = $StageStartedMinutesAgo } {
                param($Stage, $StartedMinutesAgo)
                $prior = $script:GuestIterationStartedUtc
                try {
                    $script:GuestIterationStartedUtc = $null
                    $since = @{}
                    if ($null -ne $StartedMinutesAgo) { $since.SinceUtc = [datetime]::UtcNow.AddMinutes(-$StartedMinutesAgo) }
                    Write-CycleInfraFailure -Stage $Stage -FailureClass 'network_timeout' -GuestKey 'guest.b' -HostPlatform 'host.test' @since
                } finally { $script:GuestIterationStartedUtc = $prior }
            }
            $sent = $global:__InfraEventSent
            $sent['action'] | Should -Be $Stage -Because 'the kept record names another failure''s step'
            $sent['vmName'] | Should -Be ''
            $sent['sequenceName'] | Should -Be ''
            $sent['nestedNode'] | Should -BeNullOrEmpty
            $sent['causeAptUpdateStall'] | Should -BeNullOrEmpty
        } finally {
            Remove-Item function:global:New-InfraFailureRecord, function:global:Write-YurunaStateFile, function:global:Send-CycleEventSafely -ErrorAction SilentlyContinue
            Remove-Variable -Scope Global -Name __InfraEventSent -ErrorAction SilentlyContinue
            Restore-YurunaTestEnvironment -Saved $oldLogDir
        }
    }
    It 'every call site threads -HostPlatform $HostPlatform and the closure is gone' {
        $src = Get-Content -LiteralPath (Join-Path $here 'Test.InnerRunner.psm1') -Raw
        Assert-True (-not ($src -match '\$writeInfraFailure')) 'the $writeInfraFailure closure must be fully removed'
        $calls = [regex]::Matches($src, 'Write-CycleInfraFailure\s+-Stage[^\r\n]*')
        Assert-True ($calls.Count -ge 10) "expected >=10 Write-CycleInfraFailure call sites, found $($calls.Count)"
        foreach ($c in $calls) {
            Assert-True ($c.Value -match '-HostPlatform \$HostPlatform') "call site missing -HostPlatform `$HostPlatform: $($c.Value)"
        }
    }

    # The record is written to the SHARED log root, which the next guest's first
    # sequence start clears. On a host that runs several guests per cycle and
    # does not stop at the first failure, that clear lands between the record and
    # anything that reads it, so the write is only half the job: the copy in the
    # cycle folder is the one that survives. The real mirror is used here rather
    # than a stand-in, because what is under test is that the two compose.
    It 'mirrors the record into the cycle folder, out of reach of the next sequence start' {
        $tmp = New-YurunaTestTempDir -Prefix 'yrn-mirror'
        $cycle = Join-Path $tmp 'cycle'
        New-Item -ItemType Directory -Path $cycle -Force | Out-Null
        $oldLogDir = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR'
        $savedCycleGlobals = Save-YurunaTestGlobal -Name '__YurunaCycleFolder'
        $env:YURUNA_LOG_DIR = $tmp
        Set-YurunaTestGlobal -Value @{ __YurunaCycleFolder = $cycle }
        Import-Module (Join-Path $here 'Test.Log.psm1') -Force -Global -DisableNameChecking
        function global:New-InfraFailureRecord {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global builder signature Write-CycleInfraFailure binds by name; the test asserts only on the fields it does thread through.')]
            param($Stage, $FailureClass, $Severity, $GuestKey, $VMName, $HostPlatform, $ErrorMessage, $HostMemory)
            @{ File  = [ordered]@{ stage = $Stage; guestKey = $GuestKey; failureClass = $FailureClass }
               Event = [ordered]@{ stage = $Stage } }
        }
        function global:Write-YurunaStateFile {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global writer signature bound by name; -Confirm is part of that contract even though this stub writes unconditionally.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                Justification = '-Confirm is a plain pass-through switch in the real builder signature being mirrored; SupportsShouldProcess would add a real confirmation prompt and hang the unattended run.')]
            param($Path, $Content, [switch]$Confirm)
            [System.IO.File]::WriteAllText($Path, $Content); $Path
        }
        function global:Send-CycleEventSafely {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global event-sink signature bound by name; this test asserts on the files, not the stream.')]
            param($EventRecord)
        }
        function global:Set-LastFailureSummary {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global summary-sink signature bound by name; it deliberately swallows the call so no summary file is written.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                Justification = '-Confirm is a plain pass-through switch in the real builder signature being mirrored; SupportsShouldProcess would add a real confirmation prompt and hang the unattended run.')]
            param($FailureClass, $Severity, $SequenceName, $GuestKey, $StepName, $ErrorMessage, $VMName, [switch]$Confirm)
        }
        try {
            InModuleScope Test.InnerRunner {
                Write-CycleInfraFailure -Stage 'Start-YurunaVM' -FailureClass 'provisioning_failure' -Severity 'hard' `
                    -GuestKey 'guest.a' -VMName '(vm)' -ErrorMessage 'refused' -HostPlatform 'host.test'
            }
            $root = Join-Path $tmp 'last_failure.json'
            $mirror = Join-Path $cycle 'last_failure.json'
            Assert-True (Test-Path -LiteralPath $root) 'the record must still be written to the log root the routing consumers read'
            Assert-True (Test-Path -LiteralPath $mirror) 'the record must also reach the cycle folder, or a later sequence start erases the only copy'
            Assert-Equal -Expected 'guest.a' -Actual ((Get-Content -Raw -LiteralPath $mirror | ConvertFrom-Json).guestKey) `
                -Because 'the mirror must be this failure, not an empty file'
        } finally {
            Remove-Item function:New-InfraFailureRecord, function:global:Write-YurunaStateFile, function:global:Send-CycleEventSafely, function:global:Set-LastFailureSummary -ErrorAction SilentlyContinue
            Remove-Module Test.Log -Force -ErrorAction SilentlyContinue
            Restore-YurunaTestGlobal -Saved $savedCycleGlobals
            Restore-YurunaTestEnvironment -Saved $oldLogDir
            Remove-YurunaTestTempDir $tmp
        }
    }

    # The never-clobber rule has to extend to the mirror. A record already at the
    # log root is the engine's own, richer one; the suppressed write must not
    # reach past it and overwrite the copy in the cycle folder either, or the
    # cycle keeps a poorer account of the same failure than it already had.
    It 'leaves the cycle folder copy alone when the write is suppressed' {
        $tmp = New-YurunaTestTempDir -Prefix 'yrn-mirror'
        $cycle = Join-Path $tmp 'cycle'
        New-Item -ItemType Directory -Path $cycle -Force | Out-Null
        $oldLogDir = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR'
        $savedCycleGlobals = Save-YurunaTestGlobal -Name '__YurunaCycleFolder'
        $env:YURUNA_LOG_DIR = $tmp
        Set-YurunaTestGlobal -Value @{ __YurunaCycleFolder = $cycle }
        Import-Module (Join-Path $here 'Test.Log.psm1') -Force -Global -DisableNameChecking
        function global:New-InfraFailureRecord {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global builder signature Write-CycleInfraFailure binds by name; this branch must never reach the writer at all.')]
            param($Stage, $FailureClass, $Severity, $GuestKey, $VMName, $HostPlatform, $ErrorMessage, $HostMemory)
            @{ File = [ordered]@{ guestKey = 'guest.late' }; Event = [ordered]@{ stage = $Stage } }
        }
        function global:Write-YurunaStateFile {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global writer signature bound by name; -Confirm is part of that contract even though this stub writes unconditionally.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                Justification = '-Confirm is a plain pass-through switch in the real builder signature being mirrored; SupportsShouldProcess would add a real confirmation prompt and hang the unattended run.')]
            param($Path, $Content, [switch]$Confirm)
            [System.IO.File]::WriteAllText($Path, $Content); $Path
        }
        function global:Send-CycleEventSafely {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global event-sink signature bound by name; this test asserts on the files, not the stream.')]
            param($EventRecord)
        }
        function global:Set-LastFailureSummary {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global summary-sink signature bound by name; it deliberately swallows the call so no summary file is written.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                Justification = '-Confirm is a plain pass-through switch in the real builder signature being mirrored; SupportsShouldProcess would add a real confirmation prompt and hang the unattended run.')]
            param($FailureClass, $Severity, $SequenceName, $GuestKey, $StepName, $ErrorMessage, $VMName, [switch]$Confirm)
        }
        try {
            [System.IO.File]::WriteAllText((Join-Path $tmp 'last_failure.json'), '{"guestKey":"guest.engine"}')
            [System.IO.File]::WriteAllText((Join-Path $cycle 'last_failure.json'), '{"guestKey":"guest.engine"}')
            InModuleScope Test.InnerRunner {
                Write-CycleInfraFailure -Stage 'Start-YurunaVM' -FailureClass 'provisioning_failure' `
                    -GuestKey 'guest.late' -ErrorMessage 'later' -HostPlatform 'host.test'
            }
            Assert-Equal -Expected 'guest.engine' -Actual ((Get-Content -Raw -LiteralPath (Join-Path $cycle 'last_failure.json') | ConvertFrom-Json).guestKey) `
                -Because 'the richer record already in the cycle folder must survive a suppressed write'
        } finally {
            Remove-Item function:New-InfraFailureRecord, function:global:Write-YurunaStateFile, function:global:Send-CycleEventSafely, function:global:Set-LastFailureSummary -ErrorAction SilentlyContinue
            Remove-Module Test.Log -Force -ErrorAction SilentlyContinue
            Restore-YurunaTestGlobal -Saved $savedCycleGlobals
            Restore-YurunaTestEnvironment -Saved $oldLogDir
            Remove-YurunaTestTempDir $tmp
        }
    }

    # Only the driver that made the failing call can measure the machine at the
    # instant it failed, so the stage has to carry that reading through rather
    # than take one of its own, a teardown and several seconds later.
    It 'forwards the driver reading to the record builder untouched' {
        $tmp = New-YurunaTestTempDir -Prefix 'yrn-hostmem'
        $oldLogDir = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR'
        $env:YURUNA_LOG_DIR = $tmp
        $global:__yrnSeenHostMemory = 'not called'
        $global:__yrnSeenHostStorage = 'not called'
        function global:New-InfraFailureRecord {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global builder signature Write-CycleInfraFailure binds by name; the test asserts only on the reading it records.')]
            param($Stage, $FailureClass, $Severity, $GuestKey, $VMName, $HostPlatform, $ErrorMessage, $HostMemory, $HostStorage)
            $global:__yrnSeenHostMemory = $HostMemory
            $global:__yrnSeenHostStorage = $HostStorage
            @{ File = [ordered]@{ stage = $Stage }; Event = [ordered]@{ stage = $Stage } }
        }
        function global:Write-YurunaStateFile {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global writer signature bound by name; -Confirm is part of that contract even though this stub writes unconditionally.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                Justification = '-Confirm is a plain pass-through switch in the real builder signature being mirrored; SupportsShouldProcess would add a real confirmation prompt and hang the unattended run.')]
            param($Path, $Content, [switch]$Confirm)
            [System.IO.File]::WriteAllText($Path, $Content); $Path
        }
        try {
            InModuleScope Test.InnerRunner {
                Write-CycleInfraFailure -Stage 'Start-YurunaVM' -FailureClass 'provisioning_failure' -GuestKey 'guest.a' `
                    -VMName '(vm)' -ErrorMessage 'refused' -HostPlatform 'host.test' `
                    -HostMemory @{ availableMb = 1192; committedBytes = 46236958720; commitLimitBytes = 48257269760
                                   commitAvailableBytes = 2020311040; source = 'Win32_OperatingSystem' } `
                    -HostStorage @{ status = 'insufficient'; volumes = @(@{ freeBytes = 10GB; requiredBytes = 14GB }) }
            }
            Assert-True ($global:__yrnSeenHostMemory -is [hashtable]) "the builder must receive the reading; got: $($global:__yrnSeenHostMemory)"
            Assert-Equal -Expected 48257269760 -Actual $global:__yrnSeenHostMemory['commitLimitBytes'] `
                -Because 'the reading must arrive unaltered'
            $global:__yrnSeenHostStorage.status | Should -Be 'insufficient'
            $global:__yrnSeenHostStorage.volumes[0].freeBytes | Should -Be 10GB
        } finally {
            Remove-Item function:New-InfraFailureRecord, function:global:Write-YurunaStateFile -ErrorAction SilentlyContinue
            Remove-Variable -Name __yrnSeenHostMemory -Scope Global -ErrorAction SilentlyContinue
            Remove-Variable -Name __yrnSeenHostStorage -Scope Global -ErrorAction SilentlyContinue
            Restore-YurunaTestEnvironment -Saved $oldLogDir
            Remove-YurunaTestTempDir $tmp
        }
    }

    # The KVM and UTM drivers return a start result with no hostMemory key at
    # all. Under Set-StrictMode -Version Latest an absent key read as a PROPERTY
    # is a terminating error, and this read happens on the failure path -- where
    # it would replace the real failure with its own. The indexer is the form
    # that survives, so the call site is pinned to it.
    It 'reads the driver reading with the indexer, which an absent key survives' {
        $src = Get-Content -LiteralPath (Join-Path $here 'Test.InnerRunner.psm1') -Raw
        $call = [regex]::Match($src, "Complete-GuestStepFailure [^\r\n]*-StepName 'Start-YurunaVM'[^\r\n]*")
        Assert-True $call.Success 'the Start-YurunaVM failure path must record through the shared failure tail'
        Assert-True ($call.Value.Contains("-HostMemory `$r['hostMemory']")) `
            "the Start-YurunaVM call site must index the reading out of the driver result: $($call.Value)"
        $probe = & ([scriptblock]::Create(@'
Set-StrictMode -Version Latest
$result = @{ success = $false; errorMessage = 'boom' }
$threw = $false
try { $null = $result.hostMemory } catch { $threw = $true }
@{ Indexed = $result['hostMemory']; PropertyThrew = $threw }
'@))
        Assert-Null $probe.Indexed 'the indexer answers null for a key a driver did not set'
        Assert-True $probe.PropertyThrew 'the property form is what strict mode turns into a terminating error, which is why the indexer is required'
    }
}

Describe 'last_failure.json writers mirror into the cycle folder' {
    # The root copy is cleared at every sequence start, so a writer that does not
    # mirror leaves a cycle with no record of the failure it had. That is a
    # whole-file rule rather than a property of any one writer, and a new writer
    # added without the mirror would reintroduce the loss silently -- so it is
    # asserted over the source of both modules that write the record.
    It 'follows every record write with a mirror' {
        $modules = @('Test.SequenceEngine.psm1', 'Test.InnerRunner.psm1')
        $writers = 0
        $offenders = [Collections.Generic.List[string]]::new()
        foreach ($module in $modules) {
            $lines = Get-Content -LiteralPath (Join-Path $here $module)
            for ($i = 0; $i -lt $lines.Count; $i++) {
                $call = [regex]::Match($lines[$i], 'Write-YurunaStateFile\s+-Path\s+(?<target>\$\w+|\(Join-Path[^)]*\))')
                if (-not $call.Success) { continue }
                $target = $call.Groups['target'].Value
                if ($target -notmatch 'last_failure\.json') {
                    # A variable target: read it back to the assignment that named the file.
                    $assignment = $null
                    for ($j = $i; $j -ge 0; $j--) {
                        if ($lines[$j] -match ('^\s*' + [regex]::Escape($target) + '\s*=')) { $assignment = $lines[$j]; break }
                    }
                    if (-not $assignment -or $assignment -notmatch 'last_failure\.json') { continue }
                }
                $writers++
                $mirrored = $false
                for ($k = $i + 1; $k -lt [Math]::Min($i + 13, $lines.Count); $k++) {
                    if ($lines[$k] -match 'Copy-CycleFailureRecord') { $mirrored = $true; break }
                }
                if (-not $mirrored) { $offenders.Add("${module}:$($i + 1)  $($lines[$i].Trim())") }
            }
        }
        Assert-True ($writers -ge 5) "expected the known last_failure.json writers, found $writers -- a rule matching nothing passes vacuously"
        Assert-True ($offenders.Count -eq 0) @"
these writes of last_failure.json are not followed by a mirror into the cycle
folder, so the next sequence start erases the record they just made:
$($offenders -join "`n")
"@
    }
}

Describe 'Invoke-RunnerBootstrapFailureGate (shared bootstrap-failure gating)' {
    # The GitPull + ProjectClone failure paths shared this consecutive-failure
    # notification gating verbatim. It is the operator-facing alert path, so these
    # tests stub Send-CycleFailureNotification (no real email) and assert the counter
    # math + the armed/threshold/disarm rule across every branch -- a regression in
    # WHEN alerts fire would fail loudly here. The helper mutates the passed gating
    # bag in place; | Out-Null discards its console lines (the mutation is the contract).
    It 'sends one notification when armed and the count reaches the threshold, then disarms' {
        $global:__gateNotifyCount = 0; $global:__gateNotifyArgs = $null
        # Mirrors the operator-alert signature the gate binds by name; the stub records the
        # subset the assertions read, but every parameter must stay for the call to bind.
        function global:Send-CycleFailureNotification {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the Send-CycleFailureNotification signature the gate binds by name; only the recorded subset is asserted, but dropping a parameter breaks the call.')]
            param($HostPlatform, $SubjectSuffix, $GuestKey, $StepName, $ErrorMessage, $CycleStartTimeUtc, $GitCommit, $DefaultFailureClass, $DefaultSeverity)
            $global:__gateNotifyCount++
            $global:__gateNotifyArgs = @{ SubjectSuffix = $SubjectSuffix; FailureClass = $DefaultFailureClass; ErrorMessage = $ErrorMessage; GitCommit = $GitCommit }
        }
        try {
            InModuleScope Test.InnerRunner {
                $bag = @{ ConsecutiveFailures = 2; ConsecutiveSuccesses = 5; AlertArmed = $true; FailuresBeforeAlert = 3; SuccessesBeforeRearm = 2 }
                Invoke-RunnerBootstrapFailureGate -GatingState $bag -Stage 'GitPull' -ErrorMessage 'boom' -GitCommit 'abc123' -FailureClass 'network_timeout' -HostPlatform 'host.test' | Out-Null
                if ($bag.ConsecutiveFailures -ne 3) { throw "ConsecutiveFailures not bumped: $($bag.ConsecutiveFailures)" }
                if ($bag.ConsecutiveSuccesses -ne 0) { throw "ConsecutiveSuccesses not reset: $($bag.ConsecutiveSuccesses)" }
                if ($bag.AlertArmed -ne $false) { throw 'AlertArmed must disarm after sending' }
            }
            if ($global:__gateNotifyCount -ne 1) { throw "expected 1 notification, got $($global:__gateNotifyCount)" }
            if ($global:__gateNotifyArgs.SubjectSuffix -ne 'GitPull') { throw "wrong SubjectSuffix: $($global:__gateNotifyArgs.SubjectSuffix)" }
            if ($global:__gateNotifyArgs.FailureClass -ne 'network_timeout') { throw "wrong FailureClass: $($global:__gateNotifyArgs.FailureClass)" }
        } finally {
            Remove-Item function:Send-CycleFailureNotification -ErrorAction SilentlyContinue
            Remove-Variable __gateNotifyCount, __gateNotifyArgs -Scope Global -ErrorAction SilentlyContinue
        }
    }
    It 'suppresses the notification below the threshold but still bumps counters' {
        $global:__gateNotifyCount = 0
        function global:Send-CycleFailureNotification {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the Send-CycleFailureNotification signature the gate binds by name; this case asserts only the call COUNT, but dropping a parameter breaks the call.')]
            param($HostPlatform, $SubjectSuffix, $GuestKey, $StepName, $ErrorMessage, $CycleStartTimeUtc, $GitCommit, $DefaultFailureClass, $DefaultSeverity)
            $global:__gateNotifyCount++
        }
        try {
            InModuleScope Test.InnerRunner {
                $bag = @{ ConsecutiveFailures = 0; ConsecutiveSuccesses = 3; AlertArmed = $true; FailuresBeforeAlert = 3; SuccessesBeforeRearm = 2 }
                Invoke-RunnerBootstrapFailureGate -GatingState $bag -Stage 'ProjectClone' -ErrorMessage 'x' -GitCommit $null -FailureClass 'bootstrap_sync' -HostPlatform 'h' | Out-Null
                if ($bag.ConsecutiveFailures -ne 1) { throw "ConsecutiveFailures: $($bag.ConsecutiveFailures)" }
                if ($bag.ConsecutiveSuccesses -ne 0) { throw "ConsecutiveSuccesses: $($bag.ConsecutiveSuccesses)" }
                if ($bag.AlertArmed -ne $true) { throw 'AlertArmed must stay armed below threshold' }
            }
            if ($global:__gateNotifyCount -ne 0) { throw "expected 0 notifications below threshold, got $($global:__gateNotifyCount)" }
        } finally {
            Remove-Item function:Send-CycleFailureNotification -ErrorAction SilentlyContinue
            Remove-Variable __gateNotifyCount -Scope Global -ErrorAction SilentlyContinue
        }
    }
    It 'does not notify when disarmed even at/above threshold' {
        $global:__gateNotifyCount = 0
        function global:Send-CycleFailureNotification {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the Send-CycleFailureNotification signature the gate binds by name; this case asserts only the call COUNT, but dropping a parameter breaks the call.')]
            param($HostPlatform, $SubjectSuffix, $GuestKey, $StepName, $ErrorMessage, $CycleStartTimeUtc, $GitCommit, $DefaultFailureClass, $DefaultSeverity)
            $global:__gateNotifyCount++
        }
        try {
            InModuleScope Test.InnerRunner {
                $bag = @{ ConsecutiveFailures = 9; ConsecutiveSuccesses = 0; AlertArmed = $false; FailuresBeforeAlert = 3; SuccessesBeforeRearm = 2 }
                Invoke-RunnerBootstrapFailureGate -GatingState $bag -Stage 'GitPull' -ErrorMessage 'y' -GitCommit 'c' -FailureClass 'network_timeout' -HostPlatform 'h' | Out-Null
                if ($bag.ConsecutiveFailures -ne 10) { throw "ConsecutiveFailures: $($bag.ConsecutiveFailures)" }
                if ($bag.AlertArmed -ne $false) { throw 'AlertArmed must stay disarmed' }
            }
            if ($global:__gateNotifyCount -ne 0) { throw "expected 0 notifications when disarmed, got $($global:__gateNotifyCount)" }
        } finally {
            Remove-Item function:Send-CycleFailureNotification -ErrorAction SilentlyContinue
            Remove-Variable __gateNotifyCount -Scope Global -ErrorAction SilentlyContinue
        }
    }
    It 'every pre-cycle failure site uses the shared helper; the inline gating blocks are gone' {
        $src = Get-Content -LiteralPath (Join-Path $here 'Test.InnerRunner.psm1') -Raw
        $callCount = ([regex]::Matches($src, 'Invoke-RunnerBootstrapFailureGate\s+-GatingState')).Count
        # One per pre-cycle stage that can end the cycle before its first guest:
        # HostCondition, HypervisorControl, OcrKnownAnswer, GitPull, ProjectAccess,
        # ProjectClone. A deliberate golden -- bump it when a stage is added or
        # removed, so a site that quietly re-inlines its own gating shows up here.
        Assert-True ($callCount -eq 6) "expected 6 Invoke-RunnerBootstrapFailureGate call sites, found $callCount"
        Assert-True (-not ($src -match "-SubjectSuffix\s+'GitPull'")) 'inline GitPull notification block must be gone (helper uses -SubjectSuffix $Stage)'
        Assert-True (-not ($src -match "-SubjectSuffix\s+'ProjectClone'")) 'inline ProjectClone notification block must be gone'
    }
}

Describe 'Inner-cycle control-flow shape (guest dispatch + single-pass invariant)' {
    # Count cycle exits separately from guest decisions relayed through $IterState.Control.
    # See https://yuruna.link/42e220c4-0014
    It 'runs the cycle body once via do{...}while($false): 20 unlabeled breaks, 0 continues' {
        $f = Get-InnerCycleControlFlow -Psm1Path (Join-Path $here 'Test.InnerRunner.psm1')
        Assert-True ($f.DoWhileBreaks -eq 20) "do/while must have 20 break arms, found $($f.DoWhileBreaks)"
        Assert-True ($f.DoWhileContinues -eq 0) "do/while must have 0 continue arms (a continue would re-run the single-pass body), found $($f.DoWhileContinues)"
        Assert-True ($f.LabeledFlow -eq 0) "inner cycle must have 0 labeled break/continue, found $($f.LabeledFlow)"
    }
    It 'guest work dispatches to Invoke-GuestProvisionIteration via a 1-break + 2-continue foreach' {
        $f = Get-InnerCycleControlFlow -Psm1Path (Join-Path $here 'Test.InnerRunner.psm1')
        Assert-True ($f.DispatchBreaks -eq 1) "dispatch foreach must have exactly 1 break, found $($f.DispatchBreaks)"
        # Two continues: the quarantine circuit-breaker skip-gate at the top of the
        # foreach, and the $IterState.Control -eq 'continue' relay after the iteration.
        Assert-True ($f.DispatchContinues -eq 2) "dispatch foreach must have exactly 2 continue, found $($f.DispatchContinues)"
    }
    It 'the extracted iteration signals via $IterState.Control, never a loop escape' {
        $f = Get-InnerCycleControlFlow -Psm1Path (Join-Path $here 'Test.InnerRunner.psm1')
        Assert-True ($f.HelperLoopBreaks -eq 0) "iteration must contain 0 break statements (escapes route through `$IterState.Control), found $($f.HelperLoopBreaks)"
        Assert-True ($f.HelperLoopContinues -eq 0) "iteration must contain 0 continue statements, found $($f.HelperLoopContinues)"
        Assert-True ($f.HelperReturns -eq 10) "The iteration must have 10 returns (1 shutdown, 1 skip, 6 step failures, 1 cleanup stop, 1 rebuild). Found $($f.HelperReturns)."
        Assert-True ($f.HelperControlSets -eq 5) "The iteration must have 5 assignments to `$IterState.Control. Found $($f.HelperControlSets)."
        Assert-True ($f.HelperRebuilds -eq 1) "The iteration must have 1 rebuild for an expired snapshot. Found $($f.HelperRebuilds)."
    }
}

Describe 'Inner-cycle status-document lifetime (the orchestration-cycle window)' {
    # The status document lives in Test.Status module state, so the -Force
    # re-import that propagates a mid-run `git pull` discards it. A per-guest
    # cycle rebuilds it a few regions later at Initialize-StatusDocument; a cycle
    # whose top-level is an orchestration sequence skips that block entirely and
    # would run every status write -- infra-failure records included -- against no
    # document until the orchestrator installs its own. These two guards pin the
    # rebuild and the empty-guest-list gate that go with it; both are invisible to
    # a green per-guest cycle, so only source text can hold them in place.
    It 'rebuilds the status document after the per-cycle module re-import and before the first status write' {
        # Position math, not a (?s) regex: the cycle-start Reset also matches the
        # call text, so only "which one comes after the re-import" distinguishes
        # the rebuild from it.
        $src      = Get-Content -LiteralPath (Join-Path $here 'Test.InnerRunner.psm1') -Raw
        $reimport = $src.IndexOf('Update-CycleModuleImport -RepoRoot')
        Assert-True ($reimport -ge 0) 'the per-cycle module re-import call must be present'
        $rebuild  = $src.IndexOf('Reset-StatusDocumentForCycleStart -StatusFilePath $StatusFile', $reimport)
        $stamp    = $src.IndexOf('Set-LastImageRefreshTime', $reimport)
        Assert-True ($rebuild -gt $reimport) `
            'the re-import must be followed by a Reset-StatusDocumentForCycleStart, or the rest of the cycle mutates no document'
        Assert-True ($stamp -gt $rebuild) `
            'the rebuild must precede the first status mutator the cycle reaches'
    }
    It 'stamps the Save-YurunaVMImage refresh window only when the cycle actually had guests' {
        $src = Get-Content -LiteralPath (Join-Path $here 'Test.InnerRunner.psm1') -Raw
        # The guests the quarantine skips fetch nothing, so they do not count
        # toward the guests that make a stamp true; with none skipped the guard
        # is a nonempty guest list.
        Assert-True ($src -match 'if\s*\(\s*\$OverallPassed\s+-and\s+\$GuestList\.Count\s+-gt\s+\$quarantineSkipGuests\.Count\s*\)') `
            'Set-LastImageRefreshTime must be gated on a guest that fetched an image'
        Assert-True ($src -notmatch 'if\s*\(\s*\$OverallPassed\s*\)\s*\{\s*\r?\n\s*Set-LastImageRefreshTime') `
            'an ungated stamp opens a fresh refresh window for images an orchestration cycle never fetched'
    }
}

Describe 'Inner-cycle guest-iteration failure-path invariants (carry-back + artifact copy)' {
    # See https://yuruna.link/42e220c4-0014
    # Verify config carry-back on throws and artifact capture before stopOnFailure.
    It 'the iteration re-reads $StopOnFailure after every per-step Sync (fresh stop-guard)' {
        $f = Get-InnerCycleControlFlow -Psm1Path (Join-Path $here 'Test.InnerRunner.psm1')
        Assert-True ($f.HelperSyncCount -ge 6) "expected >=6 per-step Sync-RunnerStepConfig in the iteration, found $($f.HelperSyncCount)"
        Assert-True ($f.HelperStopReads -eq ($f.HelperSyncCount + 1)) "iteration must re-read `$StopOnFailure once per Sync plus the entry init (Sync=$($f.HelperSyncCount), reads=$($f.HelperStopReads))"
        Assert-True ($f.HelperConfigReads -eq 0) "iteration must NOT keep a `$Config mirror -- `$Config carries back to the caller via the shared `$cfg (found $($f.HelperConfigReads))"
    }
    It 'cycle state carries back to caller scope after the iteration (pass + throw paths)' {
        $f = Get-InnerCycleControlFlow -Psm1Path (Join-Path $here 'Test.InnerRunner.psm1')
        Assert-True ($f.CallerConfigRehydrate -ge 1) "dispatcher must re-read `$Config from `$cfg after the iteration, found $($f.CallerConfigRehydrate)"
        Assert-True ($f.CallerFailureRehydrate -eq 4) "dispatcher must carry back the 4 failure fields from the iteration bag, found $($f.CallerFailureRehydrate)"
    }
    It 'failure artifacts are copied before every stopOnFailure return (both paths)' {
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $here 'Test.InnerRunner.psm1'), [ref]$null, [ref]$null)
        $iteration = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-GuestProvisionIteration'}, $true)
        $calls = @($iteration.FindAll({param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Complete-GuestStepFailure'}, $true))
        Assert-Equal 6 $calls.Count 'each failed provision step delegates to the shared failure tail'
        foreach ($stage in @('New-YurunaVM','Start-YurunaVM','Invoke-GuestOSSequence','New-YurunaVM.Resource','Screenshots','Invoke-GuestWorkloadSequence')) {
            Assert-Equal 1 @($calls | Where-Object { $_.Extent.Text -match ("-StepName '" + [regex]::Escape($stage) + "'") }).Count "one failure delegation for $stage"
        }
        $failure = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Complete-GuestStepFailure'}, $true).Extent.Text
        $stopExit = $failure.LastIndexOf('if ($StopOnFailure)')
        Assert-True ($failure.IndexOf('Set-DiagnosticVMPreservation') -lt $failure.IndexOf('Copy-FailureArtifactsToStatusLog')) 'arm durable preservation before diagnostic capture can fail'
        Assert-True ($failure.IndexOf('Copy-FailureArtifactsToStatusLog') -lt $stopExit) 'copy evidence before either exit'
        Assert-True ($stopExit -lt $failure.IndexOf('Remove-GuestVMQuietly')) 'leave the failed guest for stopOnFailure investigation'
        Assert-True ($failure.Contains("`$IterState.Control = 'break'") -and $failure.Contains("`$IterState.Control = 'continue'")) 'both paths carry their control result back'
    }
}

Describe 'Invoke-GuestProvisionIteration failure dispatch (runtime -- the paths a green cycle never hits)' {
    # A green pool cycle never fails a step, so the break-vs-continue dispatch on a
    # step failure runs ONLY here. This drives a New-YurunaVM failure through the real helper
    # with its collaborators stubbed (host-contract commands are unresolved in a unit
    # run, so global stubs resolve; the two module-internal collaborators that do real
    # I/O are Mocked). It asserts the control signal, the carried-back failure fields,
    # and the teardown asymmetry: stopOnFailure=true leaves the VM for
    # investigation (pre-cleanup only), false tears it down before the next guest.
    # The driver itself is Invoke-NewVMFailureIteration, defined at file scope above.
    It 'New-YurunaVM failure + stopOnFailure=true signals break, carries the failure back, leaves the VM' {
        $o = Invoke-NewVMFailureIteration -StopOnFailure $true
        Assert-True ($o.Iter.Control -eq 'break') "expected Control=break, got $($o.Iter.Control)"
        Assert-True ($o.Iter.OverallPassed -eq $false) 'OverallPassed must carry back false'
        Assert-True ($o.Iter.FailedStep -eq 'New-YurunaVM') "FailedStep must be New-YurunaVM, got $($o.Iter.FailedStep)"
        Assert-True ($o.Iter.FailedGuest -eq 'g1') "FailedGuest must be g1, got $($o.Iter.FailedGuest)"
        Assert-True ($o.Rm -eq 1) "stopOnFailure=true must NOT tear down (pre-cleanup only); Remove-GuestVMQuietly calls=$($o.Rm)"
    }
    It 'New-YurunaVM failure + stopOnFailure=false signals continue and tears the VM down' {
        $o = Invoke-NewVMFailureIteration -StopOnFailure $false
        Assert-True ($o.Iter.Control -eq 'continue') "expected Control=continue, got $($o.Iter.Control)"
        Assert-True ($o.Iter.OverallPassed -eq $false) 'OverallPassed must carry back false'
        Assert-True ($o.Iter.FailedStep -eq 'New-YurunaVM') "FailedStep must be New-YurunaVM, got $($o.Iter.FailedStep)"
        Assert-True ($o.Rm -eq 2) "stopOnFailure=false must tear down (pre-cleanup + post-fail); Remove-GuestVMQuietly calls=$($o.Rm)"
    }
}

Describe 'Guest VM with a managed snapshot' {
    It 'makes one new baseline if the snapshot expires during recovery from <Class> (<Snapshot>)' -ForEach @(
        @{ Snapshot = 'warm'; Class = 'network_timeout'; Builds = 1 }
        @{ Snapshot = 'warm'; Class = 'guest_kernel_stalled'; Builds = 1 }
        @{ Snapshot = 'cold'; Class = 'network_timeout'; Builds = 2 }
    ) {
        $o = Invoke-GuestRebuildScenario -Snapshot $Snapshot -Recovery expired -RecordVMName baseline -Workload @(@{ Step = 4; Class = $Class }, 'pass')
        $o.Thrown | Should -BeNullOrEmpty
        $o.State.OverallPassed | Should -BeTrue
        $o.NewVm | Should -Be $Builds
        $o.State.RebuildsLeft | Should -Be 0
        ($o.Calls -match '^(replay|evidence|resolve|vm:stop)') | Should -Be @(
            'resolve:website.warm:g1', 'replay:baseline:website.warm:4', 'evidence', 'vm:stop:baseline', 'resolve:website.warm:g1', 'vm:stop:baseline'
        )
        @($o.Calls -like 'vm:workload:*')[-2..-1] | Should -Be @('vm:workload:baseline:website.warm', 'vm:workload:vm1:website.baseline,website.warm')
        $o.RecordAtCapture | Should -Be @($true)
        $o.SavedFailure.failureClass | Should -Be $Class
        $o.SavedFailure.stepNumber | Should -Be 4
        $o.SeenAtNewVm[-1].Index | Should -BeFalse
        $o.SeenAtNewVm[-1].CycleRecord | Should -BeFalse
        $o.RootRecord | Should -BeNullOrEmpty
        @($o.Calls -like 'outcome:g1=*').Count | Should -Be 1
    }

    It 'restores the baseline after a kernel stall only if step 1 restores the disk (<Recovery>)' -ForEach @(
        @{ Recovery = 'fresh'; Passed = $true; Calls = 2 }
        @{ Recovery = 'no-restore'; Passed = $false; Calls = 1 }
    ) {
        $o = Invoke-GuestRebuildScenario -Snapshot warm -Recovery $Recovery -Workload @(4, 'pass')
        $o.Thrown | Should -BeNullOrEmpty
        $o.State.OverallPassed | Should -Be $Passed
        $o.Workload | Should -Be $Calls
        $o.NewVm | Should -Be 0
        $o.Calls | Should -Contain 'replay:baseline:website.warm:4'
        if ($Passed) {
            $o.IndexRows | Should -BeNullOrEmpty
            $o.BaselineFailure | Should -BeFalse
            $o.CycleFailure | Should -BeFalse
            $o.SavedFailure.failureClass | Should -Be 'guest_kernel_stalled'
        } else {
            $o.IndexRows.Count | Should -Be 1
            $o.BaselineFailure | Should -BeTrue
            $o.CycleFailure | Should -BeTrue
        }
    }

    It 'stops the cycle if the VM does not stop after the snapshot expires' {
        $o = Invoke-GuestRebuildScenario -Snapshot warm -Recovery expired -Workload 4 -StateAfterStop running -GuestList g1, g2
        $o.Thrown | Should -BeNullOrEmpty
        $o.State.OverallPassed | Should -BeFalse
        $o.State.Control | Should -Be 'break'
        $o.NewVm | Should -Be 0
        @($o.Calls -like 'resolve:*').Count | Should -Be 1
        $o.IndexRows.Count | Should -Be 1
        $o.Calls | Should -Not -Contain 'gate:g2'
    }

    It 'does not rebuild a second time if the next snapshot also expires' {
        $o = Invoke-GuestRebuildScenario -Snapshot warm -Recovery expired -RecordVMName baseline -Workload @(4, 4)
        $o.Thrown | Should -BeNullOrEmpty
        $o.State.OverallPassed | Should -BeFalse
        $o.NewVm | Should -Be 1
        $o.State.RebuildsLeft | Should -Be 0
        @($o.Calls -like 'resolve:*').Count | Should -Be 2
    }

    It 'does not restore a managed snapshot for a <Class> record from a different VM' -ForEach @(
        @{ Class = 'network_timeout' }
        @{ Class = 'guest_kernel_stalled' }
    ) {
        $o = Invoke-GuestRebuildScenario -Snapshot warm -Recovery fresh -RecordVMName another -Workload @(@{ Step = 4; Class = $Class }, 'pass')
        $o.Thrown | Should -BeNullOrEmpty
        $o.State.OverallPassed | Should -BeFalse
        $o.Workload | Should -Be 1
        $o.NewVm | Should -Be 0
    }

    It 'keeps the VM for inspection when the kernel stalls and stopOnFailure is set' {
        $o = Invoke-GuestRebuildScenario -Snapshot warm -Recovery expired -StopOnFailure $true -Workload 4
        $o.Thrown | Should -BeNullOrEmpty
        $o.State.OverallPassed | Should -BeFalse
        $o.Calls | Should -Contain 'preserve:baseline'
        @($o.Calls -like 'vm:workload:*').Count | Should -Be 1
        $o.NewVm | Should -Be 0
    }

    It 'uses the temporary VM for a new baseline if the snapshot is expired at the first restore' {
        $o = Invoke-GuestRebuildScenario -Snapshot expired
        $o.Thrown | Should -BeNullOrEmpty
        $o.State.OverallPassed | Should -BeTrue
        ($o.Calls -match '^(resolve|vm):') | Should -Be @(
            'resolve:website.warm:g1', 'vm:workload:baseline:website.warm',
            'resolve:website.warm:g1', 'vm:new:vm1', 'vm:start:vm1', 'vm:os:vm1:start.guest.fixture',
            'vm:workload:vm1:website.baseline,website.warm', 'vm:stop:baseline'
        )
        $o.State.RebuildsLeft | Should -Be 0
        $o.RootRecord | Should -BeNullOrEmpty
        @($o.Calls -like 'teardown:baseline:*').Count | Should -Be 0
        @($o.Calls -like 'outcome:g1=*').Count | Should -Be 1
    }

    It 'runs only website.warm on the baseline VM and then stops the VM' {
        $o = Invoke-GuestRebuildScenario -Snapshot warm
        Assert-Equal '' $o.Thrown
        Assert-True $o.State.OverallPassed
        Assert-Equal 'resolve:website.warm:g1' ($o.Calls -like 'resolve:*' -join ',')
        Assert-True ($o.Calls -contains 'top:website.warm')
        Assert-Equal 'vm:workload:baseline:website.warm,vm:stop:baseline' ($o.Calls -like 'vm:*' -join ',')
        Assert-Equal 0 @($o.Calls -like 'teardown:*').Count
        ($o.Calls -match '^(serial|dhcp):' | Sort-Object) | Should -Be @('dhcp:baseline', 'serial:baseline')
    }

    It 'keeps the baseline VM after the workload changes the VM name' {
        $o = Invoke-GuestRebuildScenario -Snapshot cold
        Assert-Equal '' $o.Thrown
        Assert-True $o.State.OverallPassed
        ($o.Calls -like 'vm:*') | Should -Be @(
            'vm:new:vm1', 'vm:start:vm1', 'vm:os:vm1:start.guest.fixture',
            'vm:workload:vm1:website.baseline,website.warm', 'vm:stop:baseline'
        )
        Assert-Equal 'name:g1:baseline' @($o.Calls -like 'name:g1:*')[-1]
        Assert-Equal 0 @($o.Calls -like 'teardown:baseline:*').Count
        ($o.Calls -match '^(serial|dhcp):' | Sort-Object) | Should -Be @('dhcp:baseline', 'dhcp:vm1', 'serial:baseline', 'serial:vm1')
    }

    It 'stops before VM setup if <Reason>' -ForEach @(
        @{ Snapshot = 'invalid'; Reason = 'the snapshot check gives an error' }
        @{ Snapshot = 'occupied'; Reason = 'a different VM has the snapshot name' }
    ) {
        $o = Invoke-GuestRebuildScenario -Snapshot $Snapshot
        Assert-Equal '' $o.Thrown
        Assert-False $o.State.OverallPassed
        Assert-Equal 'plan_invalid' $o.RootRecord.failureClass
        Assert-Equal 0 @($o.Calls -like 'vm:*').Count
        Assert-Equal 0 @($o.Calls -like '*:baseline*').Count
        Assert-Equal 0 @($o.Calls -like 'teardown:*').Count
        Assert-Equal 0 @($o.Calls -match '^(serial|dhcp):').Count
    }

    It 'stops the baseline VM after a workload error' {
        $o = Invoke-GuestRebuildScenario -Snapshot warm -Workload 10
        Assert-Equal '' $o.Thrown
        Assert-False $o.State.OverallPassed
        Assert-Equal 'Invoke-GuestWorkloadSequence' $o.State.FailedStep
        Assert-Equal 'guest_kernel_stalled' $o.RootRecord.failureClass
        Assert-Equal 'vm:workload:baseline:website.warm,vm:stop:baseline' ($o.Calls -like 'vm:*' -join ',')
        Assert-Equal 0 @($o.Calls -like 'teardown:*').Count
    }

    It 'does not start the next guest after a cleanup failure (<State>, removal = <OK>)' -ForEach @(
        @{ State = 'stopped'; OK = $true }
        @{ State = 'unknown'; OK = $true }
        @{ State = 'running'; OK = $true }
        @{ State = 'absent';  OK = $false }
    ) {
        $o = Invoke-GuestRebuildScenario -GuestList g1,g2 -StateAfterRemove $State -RemovalOK $OK
        Assert-Equal '' $o.Thrown
        Assert-False $o.State.OverallPassed
        Assert-Equal 'Cleanup' $o.State.FailedStep
        Assert-Equal 1 $o.NewVm
    }

    It 'stops the cycle at <Step> when the VM state is "<State>"' -ForEach @(
        @{ State = 'unknown'; Workload = 'pass'; Step = 'Cleanup' }
        @{ State = 'running'; Workload = 'pass'; Step = 'Cleanup' }
        @{ State = 'unknown'; Workload = 10; Step = 'Invoke-GuestWorkloadSequence' }
        @{ State = 'running'; Workload = 10; Step = 'Invoke-GuestWorkloadSequence' }
    ) {
        $o = Invoke-GuestRebuildScenario -Snapshot warm -Workload $Workload -StateAfterStop $State
        Assert-Equal '' $o.Thrown
        Assert-False $o.State.OverallPassed
        Assert-Equal $Step $o.State.FailedStep
        Assert-Equal 'break' $o.State.Control
        if ($Step -eq 'Invoke-GuestWorkloadSequence') { Assert-Equal 'guest_kernel_stalled' $o.RootRecord.failureClass }
        Assert-Equal 'vm:workload:baseline:website.warm,vm:stop:baseline' ($o.Calls -like 'vm:*' -join ',')
        Assert-Equal 0 @($o.Calls -like 'teardown:*').Count
    }

    It 'stops the baseline VM after a workload exception on the <Snapshot> path' -ForEach @(
        @{ Snapshot = 'warm' }, @{ Snapshot = 'cold' }
    ) {
        $o = Invoke-GuestRebuildScenario -Snapshot $Snapshot -Workload 'throw'
        Assert-Equal 'fixture-workload-exception' $o.Thrown
        Assert-Equal 'vm:stop:baseline' ($o.Calls -like 'vm:stop:*' -join ',')
        Assert-Equal 0 @($o.Calls -like 'vm:remove:*').Count
        Assert-Equal 0 @($o.Calls -like 'teardown:baseline:*').Count
    }
}

Describe 'A guest whose kernel wedged is built again once in the same cycle' {
    # A wedged guest kernel never recovers on the boot that wedged, and a guest
    # built again boots anew. These scenarios run the production guest foreach,
    # the real iteration and the real failure tail over stand-in stages.

    It 'recovers a wedge in <Stage>: the guest is built again, runs every stage again, and passes' -ForEach @(
        @{ Stage = 'Invoke-GuestOSSequence'; Arguments = @{ StartOs = @(7) }; Start = 2; Workload = 1; Reason = 'guest_kernel_stalled in Invoke-GuestOSSequence at start.guest.fixture step 7' }
        @{ Stage = 'Invoke-GuestWorkloadSequence'; Arguments = @{ Workload = @(10) }; Start = 2; Workload = 2; Reason = 'guest_kernel_stalled in Invoke-GuestWorkloadSequence at workload.guest.fixture step 10' }
    ) {
        $o = Invoke-GuestRebuildScenario @Arguments
        Assert-Equal -Expected '' -Actual $o.Thrown
        Assert-Equal -Expected 2 -Actual $o.NewVm -Because 'the wedged build is replaced by exactly one more'
        Assert-Equal -Expected $Start -Actual $o.Start -Because 'the rebuilt guest runs its start sequences: its installer-seeded password is expired until they rotate it'
        Assert-Equal -Expected $Workload -Actual $o.Workload
        Assert-True $o.State.OverallPassed 'a guest that passed on its second build leaves the cycle passing'
        Assert-Null $o.State.FailedGuest 'the recovered wedge names no failed guest'
        Assert-Null $o.State.FailedStep
        Assert-Null $o.State.FailureMessage
        Assert-Equal -Expected 'proceed' -Actual $o.State.Control -Because 'the dispatch ends on the second build''s own result'
        Assert-Equal -Expected 0 -Actual @($o.Calls -match '=fail').Count -Because 'a step error message and a failed status cannot be withdrawn from the status document, so none is written for the build that is replaced'
        Assert-Equal -Expected 0 -Actual $o.Summaries.Count -Because 'the last-failure summary cannot be withdrawn either'
        Assert-Equal -Expected 1 -Actual @($o.Calls -eq 'evidence').Count -Because 'the wedged build''s evidence is captured before its VM is removed'
        Assert-Equal -Expected 1 -Actual @($o.Lines -eq '  [evidence] saved for vm1').Count -Because 'the capture''s operator lines still reach the transcript'
        Assert-Equal -Expected 'status:g1=pass' -Actual @($o.Calls -like 'status:g1=*')[-1] -Because 'the guest ends as passed'
        Assert-Equal -Expected 1 -Actual $o.Degradations.Count
        Assert-Equal -Expected $Reason -Actual $o.Degradations[0].Reason
        Assert-Equal -Expected 1 -Actual @($o.Calls -eq 'gate:g1').Count -Because 'the quarantine gate spends its skip budget once per guest per cycle'
        Assert-Equal -Expected 'outcome:g1=pass' -Actual (@($o.Calls -like 'outcome:*') -join ',') -Because 'the quarantine fold sees the guest once, with its final outcome'
    }

    It 'starts the second build from what a first build starts from, and says so once' {
        $o = Invoke-GuestRebuildScenario -StartOs 7
        $at = { param($entry) [array]::IndexOf($o.Calls, $entry) }
        $teardown = & $at 'teardown:vm1:key=g1:skipStop=False'
        Assert-True ($teardown -gt (& $at 'evidence')) 'evidence first, then the teardown, with the guest key every keyed teardown passes'
        Assert-True $o.RecordAtCapture[0] 'the capture reads the wedge''s record for its attribution, so the record is removed only after it'
        Assert-Equal -Expected 2 -Actual @($o.Calls -eq 'pin-reset:vm1').Count -Because 'the rebuilt guest has new host keys: its pin is reset before each build'
        # The stage that wedged is no longer running: it reads skipped until the
        # second build reaches it, and stays so if that build ends earlier.
        foreach ($entry in 'status:g1:Invoke-GuestOSSequence=skipped|', 'keyboard-forgotten', 'address-forgotten:vm1', 'degradation:guest-rebuild') {
            Assert-Equal -Expected 1 -Actual @($o.Calls -eq $entry).Count -Because "$entry happens once"
            Assert-True ((& $at $entry) -gt $teardown -and (& $at $entry) -lt (& $at 'New-YurunaVM#2')) "$entry falls between the teardown and the second build"
        }
        Assert-True $o.SeenAtNewVm[0].Ring 'the fixture seeds console frames for the first build'
        $second = $o.SeenAtNewVm[1]
        Assert-False $second.Ring 'the first build''s console frames are gone, so the second build''s waits keep their own earliest frames'
        Assert-False $second.OwnRecord 'the wedge''s record is gone from the guest folder, where a later failure with no record of its own would be read from'
        Assert-False $second.CycleRecord 'and from the cycle folder'
        Assert-False $second.RootRecord 'and from the log root'
        Assert-False $second.Index 'no failure of the cycle stands, so the failure index holds nothing'
        $d = $o.Degradations[0]
        Assert-Equal -Expected 'guest-kernel' -Actual $d.Dependency
        Assert-Equal -Expected 'first-build' -Actual $d.Primary
        Assert-Equal -Expected 'guest-rebuild' -Actual $d.Fallback
        Assert-Equal -Expected 'vm1' -Actual $d.VMName
        Assert-Equal -Expected 'Continue' -Actual $d.Shown -Because 'the operator line is printed at any log level, like the failure lines around it'
        Assert-Equal -Expected 'degradation' -Actual $d.Record.event
        Assert-Equal -Expected 0 -Actual @(Get-CycleEventSchemaViolation -Record $d.Record).Count -Because 'the event the emitter builds from these arguments is schema-valid'
    }

    It 'does not let the removed guest''s address reading end the recovered cycle' {
        $o = Invoke-GuestRebuildScenario -StartOs 7 -RealTeardown
        Assert-Equal -Expected '' -Actual $o.Thrown
        Assert-True $o.State.OverallPassed 'the scenario recovered'
        Assert-Match '192\.0\.2\.20' $o.Ledger 'the teardown did read the wedged guest, at an address the ledger did not hold'
        Assert-Equal -Expected 0 -Actual $o.Tally.unbounded -Because 'Complete-CycleRun turns a passing cycle into dhcp_identity_unbounded on this count'
        Assert-Equal -Expected 0 -Actual $o.Tally.checked
        Assert-Equal -Expected 0 -Actual @($o.Tally.moves).Count
    }

    It 'builds a guest again only once: a second wedge is the guest''s failure' {
        $o = Invoke-GuestRebuildScenario -StartOs 7, 9
        Assert-Equal -Expected 2 -Actual $o.NewVm -Because 'one rebuild per guest per cycle'
        Assert-False $o.State.OverallPassed 'the second wedge fails the cycle'
        Assert-Equal -Expected 'g1' -Actual $o.State.FailedGuest
        Assert-Equal -Expected 'Invoke-GuestOSSequence' -Actual $o.State.FailedStep
        Assert-Equal -Expected 'Invoke-GuestOSSequence failed on call 2' -Actual $o.State.FailureMessage -Because 'the cycle carries the second build''s failure, not the first''s'
        Assert-Equal -Expected 'continue' -Actual $o.State.Control
        Assert-Equal -Expected 0 -Actual $o.State.RebuildsLeft -Because 'the rebuild was spent'
        Assert-Equal -Expected 1 -Actual $o.Summaries.Count
        Assert-Equal -Expected 'guest_kernel_stalled' -Actual $o.Summaries[0].FailureClass -Because 'the cycle is filed under the class, so the unattended retry and its budget still apply'
        Assert-Equal -Expected 9 -Actual $o.Summaries[0].StepNumber -Because 'with the second build''s step'
        Assert-Equal -Expected 1 -Actual $o.Degradations.Count
        Assert-Equal -Expected 2 -Actual @($o.Calls -eq 'evidence').Count -Because 'each failed build has its evidence captured'
        Assert-Equal -Expected 2 -Actual @($o.Calls -eq 'teardown:vm1:key=g1:skipStop=False').Count
        Assert-Equal -Expected 'vm:vm1=guest_kernel_stalled' -Actual ($o.IndexRows -join ',')
        Assert-Equal -Expected 'outcome:g1=fail:guest_kernel_stalled' -Actual (@($o.Calls -like 'outcome:*') -join ',') -Because 'one quarantine outcome for a guest built twice'
    }

    It 'files a rebuilt guest that cannot be built as its own failure, on disk and in the index' {
        $o = Invoke-GuestRebuildScenario -StartOs 7 -NewVMFailsOn 2
        Assert-Equal -Expected 2 -Actual $o.NewVm
        Assert-False $o.State.OverallPassed
        Assert-Equal -Expected 'New-YurunaVM' -Actual $o.State.FailedStep
        Assert-Equal -Expected 'no disk' -Actual $o.State.FailureMessage
        Assert-Equal -Expected 'continue' -Actual $o.State.Control
        Assert-Equal -Expected 'provisioning_failure' -Actual $o.RootRecord.failureClass -Because 'the record at the log root is the build failure''s'
        Assert-Equal -Expected 'provisioning_failure' -Actual $o.OwnRecord.failureClass -Because 'and so is the guest''s own copy'
        Assert-Equal -Expected 'vm:vm1=provisioning_failure' -Actual ($o.IndexRows -join ',') -Because 'the index row the outer runner routes on is the build failure''s'
    }

    It 'does not file a rebuilt guest that fails with no record of its own as the wedge' {
        $o = Invoke-GuestRebuildScenario -StartOs 7, 'norecord'
        Assert-False $o.State.OverallPassed
        Assert-Equal -Expected 'Invoke-GuestOSSequence failed on call 2' -Actual $o.State.FailureMessage
        Assert-Equal -Expected 1 -Actual $o.Summaries.Count
        Assert-Equal -Expected 'unknown' -Actual $o.Summaries[0].FailureClass -Because 'the first build''s record was removed with it'
        Assert-Null $o.OwnRecord
        Assert-Equal -Expected 0 -Actual $o.IndexRows.Count
        Assert-Equal -Expected 'outcome:g1=fail:unknown' -Actual (@($o.Calls -like 'outcome:*') -join ',')
    }

    It 'does not let a recovered guest route a later guest''s failure' {
        $o = Invoke-GuestRebuildScenario -GuestList 'g1', 'g2' -StartOs 7, 'pass', @{ Step = 4; Class = 'wait_timeout' }
        Assert-Equal -Expected 3 -Actual $o.NewVm -Because 'g1 twice, g2 once'
        Assert-Equal -Expected 'g2' -Actual $o.State.FailedGuest
        Assert-Equal -Expected 'vm:vm2=wait_timeout' -Actual ($o.IndexRows -join ',') -Because 'the outer runner routes the cycle on the first row of the index'
        Assert-Equal -Expected 'wait_timeout' -Actual $o.RootRecord.failureClass
        Assert-Equal -Expected 'outcome:g1=pass,outcome:g2=fail:wait_timeout' -Actual (@($o.Calls -like 'outcome:*') -join ',')
    }

    It 'leaves the failure standing when <Case>' -ForEach @(
        @{ Case = 'stopOnFailure keeps the VM'; Arguments = @{ StartOs = @(7); StopOnFailure = $true }; Control = 'break'; Teardowns = 0 }
        @{ Case = 'the class is a step timeout'; Arguments = @{ Workload = @(@{ Step = 10; Class = 'wait_timeout' }) }; Control = 'continue'; Teardowns = 1 }
        @{ Case = 'exhausted retries wrap the wedge'; Arguments = @{ StartOs = @(@{ Step = 7; Class = 'retry_exhausted' }); InnerFailureClass = 'guest_kernel_stalled' }; Control = 'continue'; Teardowns = 1 }
        @{ Case = 'the sequence renamed its VM, so the record is not this build''s'; Arguments = @{ Workload = @(10); RecordVmName = 'vm1-baseline' }; Control = 'continue'; Teardowns = 1 }
        @{ Case = 'the guest''s own record cannot be read'; Arguments = @{ StartOs = @(7); UnreadableRecord = $true }; Control = 'continue'; Teardowns = 1 }
        @{ Case = 'the guest''s own record predates this build'; Arguments = @{ StartOs = @('norecord'); SeedRecord = 'own-stale' }; Control = 'continue'; Teardowns = 1 }
        @{ Case = 'the only record is an earlier cycle''s at the log root'; Arguments = @{ StartOs = @('early'); SeedRecord = 'root-stale' }; Control = 'continue'; Teardowns = 1 }
        @{ Case = 'the stage that failed runs no sequence'; Arguments = @{ NewVmFailsOn = 1; SeedRecord = 'own-fresh' }; Control = 'continue'; Teardowns = 1 }
        @{ Case = 'another failure of the cycle stands'; Arguments = @{ StartOs = @(7); PriorFailure = $true }; Control = 'continue'; Teardowns = 1 }
    ) {
        $o = Invoke-GuestRebuildScenario @Arguments
        Assert-Equal -Expected '' -Actual $o.Thrown
        Assert-Equal -Expected 1 -Actual $o.NewVm -Because 'no second build'
        Assert-False $o.State.OverallPassed 'the failure stands'
        Assert-Equal -Expected 'g1' -Actual $o.State.FailedGuest
        Assert-Equal -Expected $Control -Actual $o.State.Control
        Assert-Equal -Expected 1 -Actual @($o.Calls -eq 'status:g1=fail').Count -Because 'the guest is marked failed once'
        Assert-Equal -Expected $Teardowns -Actual @($o.Calls -eq 'teardown:vm1:key=g1:skipStop=False').Count
        Assert-Equal -Expected 0 -Actual $o.Degradations.Count -Because 'nothing claims a rebuild'
        Assert-True $o.RingExists 'the failed guest keeps its console frames'
        Assert-Equal -Expected 0 -Actual @($o.Calls -match 'forgotten').Count
        Assert-Equal -Expected 0 -Actual @($o.Calls -like '*=skipped|*').Count -Because 'the failed stage keeps its failed status'
        Assert-Equal -Expected 1 -Actual @($o.Calls -like 'outcome:g1=fail*').Count
    }

    It 'leaves the failure standing for a caller whose bag grants no rebuild: <Case>' -ForEach @(
        @{ Case = 'no budget key'; Bag = @{ OverallPassed = $true; FailedGuest = $null; FailedStep = $null; FailureMessage = $null; Control = 'proceed' } }
        @{ Case = 'the budget is spent'; Bag = @{ OverallPassed = $true; FailedGuest = $null; FailedStep = $null; FailureMessage = $null; Control = 'proceed'; RebuildsLeft = 0 } }
    ) {
        $o = Invoke-GuestRebuildScenario -StartOs 7 -DirectBag $Bag
        Assert-Equal -Expected '' -Actual $o.Thrown
        Assert-Equal -Expected 'continue' -Actual $o.State.Control -Because 'a caller that does not repeat the iteration is never asked to'
        Assert-False $o.State.OverallPassed
        Assert-Equal -Expected 'Invoke-GuestOSSequence' -Actual $o.State.FailedStep
        Assert-Equal -Expected 'guest_kernel_stalled' -Actual $o.Summaries[0].FailureClass
        Assert-Equal -Expected 0 -Actual $o.Degradations.Count
    }

    It 'ends the cycle at the second build when shutdown was requested while the first was removed' {
        $o = Invoke-GuestRebuildScenario -StartOs 7 -ShutdownAtTeardown
        Assert-Equal -Expected 1 -Actual $o.NewVm -Because 'the second run of the iteration stops at its entry'
        Assert-False $o.State.OverallPassed
        Assert-Equal -Expected 'shutdown' -Actual $o.State.FailedStep
        Assert-Null $o.State.FailedGuest
        Assert-Equal -Expected 'break' -Actual $o.State.Control
        Assert-Equal -Expected 0 -Actual @($o.Calls -match '=fail').Count
        Assert-Equal -Expected 1 -Actual $o.Degradations.Count -Because 'the event is sent when the first build is removed, before the second is attempted'
        Assert-Equal -Expected 0 -Actual @($o.Calls -like 'outcome:*').Count -Because 'a guest that neither passed nor failed registers no quarantine outcome'
    }

    It 'asks for no rebuild when the teardown faults' {
        $o = Invoke-GuestRebuildScenario -StartOs 7 -TeardownThrows
        Assert-Equal -Expected 'the driver could not answer' -Actual $o.Thrown -Because 'the fault leaves the dispatch'
        Assert-Equal -Expected 1 -Actual $o.NewVm -Because 'no build over a VM whose removal faulted'
        Assert-Equal -Expected 0 -Actual $o.Degradations.Count
        Assert-Equal -Expected 0 -Actual @($o.Calls -match 'forgotten').Count
        Assert-Equal -Expected 0 -Actual @($o.Calls -like '*=skipped|*').Count
        # Nothing about the wedged build is forgotten until its VM is gone.
        Assert-Equal -Expected 'guest_kernel_stalled' -Actual $o.RootRecord.failureClass -Because 'the wedge''s record stays at the log root'
        Assert-Equal -Expected 'vm:vm1=guest_kernel_stalled' -Actual ($o.IndexRows -join ',') -Because 'and its row stays in the failure index'
        Assert-True $o.RingExists 'and its console frames stay'
    }
}

Describe 'Guest rebuild dispatch shape (the loop repeats the iteration and nothing else)' {
    BeforeAll {
        $script:GuestForeach = Get-GuestDispatchForeach
        $script:RebuildLoops = @($script:GuestForeach.FindAll({ param($n) $n -is [System.Management.Automation.Language.DoWhileStatementAst] }, $true))
    }

    It 'repeats the iteration while it asks for a rebuild' {
        Assert-Equal -Expected 1 -Actual $script:RebuildLoops.Count -Because 'one loop inside the guest foreach'
        $loop = $script:RebuildLoops[0]
        Assert-Equal -Expected "`$guestIterState.Control -eq 'rebuild'" -Actual $loop.Condition.Extent.Text
        Assert-Equal -Expected 1 -Actual $loop.Body.Statements.Count -Because 'the loop holds the iteration''s try/finally and nothing else'
        Assert-True ($loop.Body.Statements[0] -is [System.Management.Automation.Language.TryStatementAst]) 'the carry-back runs after every run of the iteration'
        Assert-Equal -Expected 1 -Actual (Get-YurunaTestCommandCallCount -Ast $loop -CommandName 'Invoke-GuestProvisionIteration')
        $escapes = @($loop.FindAll({ param($n) $n -is [System.Management.Automation.Language.BreakStatementAst] -or $n -is [System.Management.Automation.Language.ContinueStatementAst] }, $true))
        Assert-Equal -Expected 0 -Actual $escapes.Count -Because 'the loop ends on the control value alone'
    }

    It 'keeps the quarantine gate, the quarantine fold and the iteration bag outside the loop' {
        # One gate decision and one folded outcome per guest per cycle: a gate
        # inside the loop would spend the skip budget twice, a fold inside it
        # would count the replaced build, and a bag created inside it would
        # grant a rebuild at every run.
        Assert-Equal -Expected 1 -Actual $script:RebuildLoops.Count
        $loop = $script:RebuildLoops[0]
        foreach ($name in 'Invoke-GuestQuarantineGate', 'Register-GuestQuarantineOutcome') {
            Assert-Equal -Expected 0 -Actual (Get-YurunaTestCommandCallCount -Ast $loop -CommandName $name) -Because "$name runs once per guest"
            Assert-True ((Get-YurunaTestCommandCallCount -Ast $script:GuestForeach -CommandName $name) -ge 1) "$name is still in the guest foreach"
        }
        $bags = @($script:GuestForeach.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$guestIterState' }, $true))
        Assert-Equal -Expected 1 -Actual $bags.Count
        Assert-True ($bags[0].Extent.EndOffset -lt $loop.Extent.StartOffset) 'the bag is created before the loop'
        Assert-Match 'RebuildsLeft\s*=\s*1\b' $bags[0].Right.Extent.Text 'the dispatcher grants one rebuild per guest'
    }

    It 'defers the failure before any status write and asks for the rebuild only after the teardown returned' {
        $failure = (Get-YurunaTestFunctionAst -Path (Join-Path $here 'Test.InnerRunner.psm1') -FunctionName 'Complete-GuestStepFailure').Extent.Text
        $decided = $failure.IndexOf('$rebuild =')
        Assert-True ($decided -ge 0 -and $decided -lt $failure.IndexOf('Set-StepStatus')) 'the decision precedes the first status write'
        $asked = $failure.IndexOf("`$IterState.Control = 'rebuild'")
        Assert-True ($asked -gt $failure.IndexOf('Remove-GuestVMQuietly')) 'a teardown that throws asks for no rebuild'
        $spent = $failure.IndexOf('$IterState.RebuildsLeft = 0')
        Assert-True ($spent -ge 0 -and $spent -lt $asked) 'the rebuild is spent before it is asked for'
    }
}

# A quarantined guest is skipped and its cycle ends degraded, with no failure
# pause. The image stage runs before the quarantine gate, so it must leave such
# a guest alone: a missing image would otherwise fail every cycle the skip is
# meant to end degraded.
Describe 'Save-YurunaVMImage and the guest quarantine' {
    BeforeAll {
        # The image stage of Invoke-RunnerInnerCycle: every statement after the
        # folder-check abort up to and including the Save-YurunaVMImage refresh/existence
        # branch. Lifted by those two anchors, so whatever the stage prepares before it
        # fetches runs too.
        function Get-GetImageStageText {
            $cycle = Get-YurunaTestFunctionAst -Path (Join-Path $PSScriptRoot 'Test.InnerRunner.psm1') -FunctionName 'Invoke-RunnerInnerCycle'
            $stage = $cycle.Find({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '$needGetImage' }, $true)
            if (-not $stage) { throw 'no Save-YurunaVMImage stage found' }
            $statements = @($stage.Parent.Statements)
            $end = [array]::IndexOf($statements, $stage)
            $start = -1
            for ($i = 0; $i -lt $end; $i++) {
                if ($statements[$i] -is [System.Management.Automation.Language.IfStatementAst] -and
                    $statements[$i].Clauses[0].Item1.Extent.Text -eq '$StopOnFailure -and -not $OverallPassed') { $start = $i + 1 }
            }
            if ($start -lt 0) { throw 'no folder-check abort precedes the Save-YurunaVMImage stage' }
            return (@($statements[$start..$end] | ForEach-Object { $_.Extent.Text }) -join "`n")
        }

        # Runs the production image stage and then the production guest foreach, with
        # the real quarantine module on a temporary runtime folder and the real
        # Invoke-GuestProvisionIteration for a guest that failed before the loop. Each
        # guest in -Quarantined is quarantined at -QuarantinedAtCommit with a skip
        # budget of 2; the cycle runs at commit c1. -ImageFails maps a guest to the
        # failure class its Save-YurunaVMImage returns ('' returns none); any other guest's
        # Save-YurunaVMImage succeeds. No image is cached on disk. A guest that reaches its
        # build passes it.
        function Invoke-GetImageQuarantineScenario {
            param(
                [string[]]$GuestList = @('g1', 'g2'), [string[]]$Quarantined = @(), [string]$QuarantinedAtCommit = 'c1',
                [hashtable]$ImageFails = @{}, [switch]$WithinRefreshWindow, [switch]$DisableQuarantineAfterImages
            )
            $tmp = New-YurunaTestTempDir -Prefix 'yrn-getimage'
            $runtime = Join-Path $tmp 'runtime'; $log = Join-Path $tmp 'log'
            $null = New-Item -ItemType Directory -Path $runtime, $log -Force
            $savedEnv = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR', 'YURUNA_RUNTIME_DIR'
            $hadQuarantine = [bool](Get-Module Test.GuestQuarantine)
            try {
                $env:YURUNA_LOG_DIR = $log; $env:YURUNA_RUNTIME_DIR = $runtime
                Import-Module (Join-Path $PSScriptRoot 'Test.GuestQuarantine.psm1') -Force -Global -DisableNameChecking
                function global:Send-CycleEventSafely { param($EventRecord) $null = $EventRecord }
                foreach ($g in $Quarantined) {
                    $null = Register-GuestQuarantineOutcome -RuntimeDir $runtime -GuestKey $g -Outcome 'fail' -FailureClass 'plan_invalid' `
                        -GitCommit $QuarantinedAtCommit -ProjectGitCommit 'p1' -FailuresToQuarantine 1 -SkipCycles 2
                }
                $global:__gq = @{
                    GuestList = $GuestList; ImageFails = $ImageFails; Window = [bool]$WithinRefreshWindow; Image = (Join-Path $tmp 'absent.img')
                    DisableAfterImages = [bool]$DisableQuarantineAfterImages
                    Fetched = [System.Collections.Generic.List[string]]::new(); Provisioned = [System.Collections.Generic.List[string]]::new()
                    Infra = [System.Collections.Generic.List[string]]::new(); Stamps = 0
                    Status = @{}
                    Stage = (Get-GetImageStageText); Dispatch = (Get-GuestDispatchForeach).Extent.Text; Out = $null
                }
                function global:Get-LastImageRefreshTime {
                    param($StatusFilePath) $null = $StatusFilePath
                    if ($global:__gq.Window) { (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture) } else { $null }
                }
                function global:Save-YurunaVMImage {
                    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                        Justification = '-Confirm is a plain pass-through switch in the host-contract signature being mirrored.')]
                    param($GuestKey, $RepoRoot, [switch]$Force, [switch]$Confirm) $null = $RepoRoot, $Force, $Confirm
                    $global:__gq.Fetched.Add([string]$GuestKey)
                    if (-not $global:__gq.ImageFails.ContainsKey($GuestKey)) { return @{ success = $true } }
                    $r = @{ success = $false; errorMessage = "no image for $GuestKey" }
                    if ($global:__gq.ImageFails[$GuestKey]) { $r.failureClass = [string]$global:__gq.ImageFails[$GuestKey] }
                    return $r
                }
                function global:Get-YurunaVMImagePath { param($GuestKey) $null = $GuestKey; $global:__gq.Image }
                function global:Set-LastImageRefreshTime { $global:__gq.Stamps++ }
                function global:Set-GuestStatus { param($GuestKey, $Status) $global:__gq.Status[$GuestKey] = $Status }
                function global:Set-GuestQuarantine { param($GuestKey, $Quarantined, $UntilCommit) $null = $GuestKey, $Quarantined, $UntilCommit }
                InModuleScope Test.InnerRunner {
                    Mock Write-CycleInfraFailure { $global:__gq.Infra.Add("${GuestKey}:${Stage}:$FailureClass") }
                    # A guest that failed before the loop reaches the real iteration,
                    # which hands it back with 'continue'; any other guest builds and passes.
                    $global:__gq.RealIteration = (Get-Command Invoke-GuestProvisionIteration -CommandType Function).ScriptBlock
                    Mock Invoke-GuestProvisionIteration {
                        if ($FailedGuests.Contains($GuestKey)) {
                            & $global:__gq.RealIteration -GuestKey $GuestKey -IterState $IterState -VMNames $VMNames -cfg $cfg `
                                -FailedGuests $FailedGuests -ShutdownState $ShutdownState
                            return
                        }
                        $global:__gq.Provisioned.Add([string]$GuestKey); $IterState.Control = 'proceed'
                    }
                    # The names the lifted statements read and write in Invoke-RunnerInnerCycle.
                    $GuestList = $global:__gq.GuestList; $VMNames = @{ g1 = 'vm1'; g2 = 'vm2' }
                    $RepoRoot = 'r'; $HostPlatform = 'h'; $ModulesDir = 'm'; $LogFile = 'l'; $SequencesDir = 's'; $ScreenshotsDir = 'sc'; $StatusFile = 'st'
                    $hasScreenshots = $false; $hasExtensions = $false; $cachingProxyUrl = ''; $ConfigPath = 'c'; $GitCommit = 'c1'; $ProjectGitCommit = 'p1'
                    $StopOnFailure = $false; $GetImageRefreshSeconds = 86400
                    $FailedGuests = [System.Collections.Generic.HashSet[string]]::new(); $preLoopFailureClass = @{}
                    $ShutdownState = @{ Requested = $false }; $skippedGuests = [System.Collections.Generic.List[string]]::new()
                    $cfg = @{ Config = @{}; StopOnFailure = $false; VmStartTimeoutSeconds = 1; GetImageRefreshSeconds = 86400; CycleDelaySeconds = 0
                        GuestQuarantineEnabled = $true; GuestQuarantineFailures = 3; GuestQuarantineSkipCycles = 2 }
                    $OverallPassed = $true; $FailedGuest = $null; $FailedStep = $null; $FailureMessage = $null
                    $null = $GuestList, $VMNames, $RepoRoot, $HostPlatform, $ModulesDir, $LogFile, $SequencesDir, $ScreenshotsDir, $StatusFile, $hasScreenshots, $hasExtensions,
                        $cachingProxyUrl, $ConfigPath, $GitCommit, $ProjectGitCommit, $StopOnFailure, $GetImageRefreshSeconds, $FailedGuests, $preLoopFailureClass,
                        $ShutdownState, $skippedGuests, $cfg, $FailureMessage
                    $null = @(. ([scriptblock]::Create($global:__gq.Stage)) 3>$null 6>$null)
                    # A config reload between the Save-YurunaVMImage stage and the guest loop.
                    if ($global:__gq.DisableAfterImages) { $cfg.GuestQuarantineEnabled = $false }
                    $null = @(. ([scriptblock]::Create($global:__gq.Dispatch)) 3>$null 6>$null)
                    $verdict = Resolve-CycleVerdict -FinalStatus $(if ($OverallPassed) { 'pass' } else { 'fail' }) -SkippedGuestCount $skippedGuests.Count
                    $global:__gq.Out = @{ OverallPassed = $OverallPassed; FailedGuest = $FailedGuest; FailedStep = $FailedStep
                        Skipped = @($skippedGuests); Verdict = [string]$verdict.Verdict }
                }
                return @{
                    Out = $global:__gq.Out; Fetched = @($global:__gq.Fetched); Provisioned = @($global:__gq.Provisioned)
                    Infra = @($global:__gq.Infra); Stamps = $global:__gq.Stamps
                    Status = $global:__gq.Status
                    Ledger = (Read-GuestQuarantineState -Path (Join-Path $runtime 'runner.quarantine.json')).guests
                }
            } finally {
                Remove-Item -Path Function:\Get-LastImageRefreshTime, Function:\Save-YurunaVMImage, Function:\Get-YurunaVMImagePath, Function:\Set-LastImageRefreshTime,
                    Function:\Set-GuestStatus, Function:\Set-GuestQuarantine, Function:\Send-CycleEventSafely -ErrorAction SilentlyContinue
                if (-not $hadQuarantine) { Remove-Module Test.GuestQuarantine -Force -ErrorAction SilentlyContinue }
                Remove-Variable __gq -Scope Global -ErrorAction SilentlyContinue
                Restore-YurunaTestEnvironment -Saved $savedEnv
                Remove-YurunaTestTempDir $tmp
            }
        }
    }

    It 'fetches no image for a quarantined guest and ends the cycle degraded (<Case>)' -ForEach @(
        @{ Case = 'refresh due'; Window = $false }
        @{ Case = 'within the refresh window'; Window = $true }
    ) {
        $r = Invoke-GetImageQuarantineScenario -Quarantined 'g1' -ImageFails @{ g1 = 'plan_invalid' } -WithinRefreshWindow:$Window
        Assert-Equal -Expected 'g2' -Actual ($r.Fetched -join ',') -Because 'only the guest the gate runs fetches an image'
        Assert-Equal -Expected 0 -Actual $r.Infra.Count -Because 'the skipped guest records no Save-YurunaVMImage failure'
        Assert-Equal -Expected $true -Actual $r.Out.OverallPassed
        Assert-True ([string]::IsNullOrEmpty($r.Out.FailedGuest)) 'no guest failed'
        Assert-Equal -Expected 'g1' -Actual ($r.Out.Skipped -join ',') -Because 'the gate still skips the guest in the guest loop'
        Assert-Equal -Expected 'g2' -Actual ($r.Provisioned -join ',')
        Assert-Equal -Expected 'degraded' -Actual $r.Out.Verdict
        Assert-Equal -Expected 1 -Actual ([int]$r.Ledger['g1'].skipCyclesRemaining) -Because 'the gate, not the image stage, spends the skip budget, once'
        Assert-Equal -Expected $true -Actual ([bool]$r.Ledger['g1'].quarantined)
    }

    It 'stamps the refresh window only when a guest fetched an image' {
        $both = Invoke-GetImageQuarantineScenario -Quarantined 'g1'
        Assert-Equal -Expected 1 -Actual $both.Stamps -Because 'a skipped guest does not hold the stamp back for the guest that fetched'
        $none = Invoke-GetImageQuarantineScenario -GuestList @()
        Assert-Equal -Expected 0 -Actual $none.Stamps -Because 'a cycle with no guests in its plan refreshed nothing'
        $alone = Invoke-GetImageQuarantineScenario -GuestList 'g1' -Quarantined 'g1'
        Assert-Equal -Expected 0 -Actual $alone.Fetched.Count
        Assert-Equal -Expected 0 -Actual $alone.Stamps -Because 'nothing was refreshed when the quarantine skipped every guest'
        Assert-Equal -Expected 'degraded' -Actual $alone.Out.Verdict
    }

    It 'fetches the image of a guest the gate releases, in the cycle that releases it' {
        $r = Invoke-GetImageQuarantineScenario -Quarantined 'g1' -QuarantinedAtCommit 'c0' -WithinRefreshWindow
        Assert-Equal -Expected 'g1,g2' -Actual ($r.Fetched -join ',') -Because 'a new commit releases the guest before its image is checked'
        Assert-Equal -Expected 'g1,g2' -Actual ($r.Provisioned -join ',')
        Assert-Equal -Expected 0 -Actual $r.Out.Skipped.Count
        Assert-Equal -Expected 'passed' -Actual $r.Out.Verdict
        Assert-True (-not $r.Ledger.Contains('g1')) 'the release and the pass leave no entry'
    }

    It 'still skips a guest it fetched no image for when a reload turns the quarantine off' {
        $r = Invoke-GetImageQuarantineScenario -Quarantined 'g1' -DisableQuarantineAfterImages
        Assert-Equal -Expected 'g2' -Actual ($r.Fetched -join ',')
        Assert-Equal -Expected 'g2' -Actual ($r.Provisioned -join ',') -Because 'g1 has no image from this cycle to build from'
        Assert-Equal -Expected 'g1' -Actual ($r.Out.Skipped -join ',')
        Assert-Equal -Expected 'degraded' -Actual $r.Out.Verdict
    }

    It 'reports missing Windows media before provisioning and still runs the other guest' -ForEach @($true,$false) {
        $r = Invoke-GetImageQuarantineScenario -ImageFails @{ g1 = 'image_media_required' } -WithinRefreshWindow:$_
        $r.Infra | Should -Contain 'g1:GetImage:image_media_required'
        $r.Status.g1 | Should -BeExactly 'fail'
        $r.Provisioned | Should -Be @('g2')
        $r.Ledger.Contains('g1') | Should -BeFalse
        $r.Out.Verdict | Should -BeExactly 'failed'
    }
    It 'registers every Save-YurunaVMImage failure of the cycle with its own class (<Branch>)' -TestCases @(
        @{ Branch = 'refresh due'; Window = $false }
        @{ Branch = 'missing image within the refresh window'; Window = $true }
    ) {
        # Each branch records the class at its own failure site, so each one
        # is exercised: the scenario's image is always absent.
        $r = Invoke-GetImageQuarantineScenario -ImageFails @{ g1 = 'source_integrity'; g2 = '' } -WithinRefreshWindow:$Window
        Assert-Equal -Expected 'g1:GetImage:source_integrity,g2:GetImage:network_timeout' -Actual ($r.Infra -join ',')
        Assert-Equal -Expected 'fail' -Actual $r.Status.g1
        Assert-Equal -Expected 'fail' -Actual $r.Status.g2
        Assert-Equal -Expected 'g1' -Actual $r.Out.FailedGuest -Because 'the cycle still names its first failure'
        Assert-Equal -Expected 'failed' -Actual $r.Out.Verdict
        Assert-Equal -Expected 0 -Actual $r.Provisioned.Count
        foreach ($case in @(@{ Guest = 'g1'; Class = 'source_integrity' }, @{ Guest = 'g2'; Class = 'network_timeout' })) {
            Assert-True $r.Ledger.Contains($case.Guest) "$($case.Guest) is counted"
            Assert-Equal -Expected $case.Class -Actual ([string]$r.Ledger[$case.Guest].failureClass)
            Assert-Equal -Expected 1 -Actual ([int]$r.Ledger[$case.Guest].consecutiveFailures)
        }
    }
}

Describe 'Warm-resume restart point (call-site wiring)' {

    # The pure rewind is covered in Test.WarmResume; what cannot be asserted
    # there is that the runner actually USES it. Reverting the call site to the
    # raw checkpoint leaves every warm-resume unit test green while quietly
    # restoring the behavior the rewind exists to prevent -- replaying a failed
    # step onto the residue it left -- so the wiring is pinned against the source.
    It 'restarts the workload at the rewound step, not the recorded checkpoint' {
        $src = Get-Content -LiteralPath (Join-Path $here 'Test.InnerRunner.psm1') -Raw
        # The rewind is part of the replay plan every entry point shares; the call
        # site asks the plan and restarts where the plan says.
        Assert-True ($src -match 'Resolve-CycleReplayStep -Decision \$wrDec -Checkpoint \$wrCp') `
            'the call site must consult the shared replay plan before restarting'
        Assert-True ($src -match '\$wrStep\s+= \[int\]\$wrPlan\.ResumeFromStep') `
            'the restart step must come from the plan'
        Assert-True ($src -match '-ResumeFromSequence \$wrDec\.ResumeSequence -ResumeFromStep \$wrStep') `
            'Invoke-GuestWorkloadSequence must restart at the planned step'
        Assert-True (-not ($src -match '-ResumeFromSequence \$wrDec\.ResumeSequence -ResumeFromStep \(\[int\]\$wrCp\.ResumeFromStep\)')) `
            'restarting straight from the checkpoint is the behavior the rewind replaces'
        $plan = Get-Content -LiteralPath (Join-Path $here 'Test.WarmResume.psm1') -Raw
        Assert-True ($plan -match 'Get-WarmResumeRewindStep') `
            'the replay plan must consult the rewind'
    }

    It 'strips a .yml suffix before resolving, since the resolver appends its own' {
        # A workload-list entry may carry the extension, and Get-WarmResumeDecision
        # returns that entry verbatim. Resolve-SequencePath builds <name>.yml, so a
        # suffixed name looks for <name>.yml.yml and resolves to nothing -- which is
        # indistinguishable from a sequence that has no restore point, so the rewind
        # would be dropped in silence rather than reported.
        # The plan owns the stripping now, so the call site must hand it the entry
        # verbatim and the plan must strip it before it resolves.
        $src = Get-Content -LiteralPath (Join-Path $here 'Test.InnerRunner.psm1') -Raw
        $plan = Get-Content -LiteralPath (Join-Path $here 'Test.WarmResume.psm1') -Raw
        # Exact substrings, not a regex: the line being pinned is itself full of
        # regex punctuation, and escaping it twice is how a guard ends up matching
        # nothing and passing for the wrong reason.
        Assert-True ($src.Contains('Resolve-CycleReplayStep -Decision $wrDec')) `
            'the call site must pass the decision, with the list entry as it came, to the replay plan'
        Assert-True ($plan.Contains('$sequenceName = [string]$Decision.ResumeSequence -replace')) `
            'the resume sequence name must have its extension stripped before resolution'
        Assert-True ($plan.Contains('-Name $sequenceName')) `
            'the resolver must receive the stripped name, not the raw list entry'
    }

    It 'records the original checkpoint on the event so a replay is queryable' {
        $src = Get-Content -LiteralPath (Join-Path $here 'Test.InnerRunner.psm1') -Raw
        Assert-True ($src -match '-CheckpointStep \(\[int\]\$wrCp\.ResumeFromStep\)') `
            'the event must carry the pre-rewind checkpoint, or replayed work is invisible in telemetry'
    }
}

Describe 'The cycle reports the guest set it resolved, not the fallback key' {

    # test.config.yml's guestSequence is read only when no plan resolves from
    # test/test.runner.yml in the project repository, so a transcript that
    # echoes the config and nothing else can name guests the cycle never ran.
    # Two halves stop that, and both are pinned here: the guest set carries
    # which input produced it, and the config echo states that input.

    It 'names the plan as the source when one resolved' {
        InModuleScope Test.InnerRunner {
            # Stand-ins for the planner helpers, so this asserts the labeling
            # rather than a second copy of the planner's own behavior.
            function Get-CyclePlanGuestList { param($Plan) , @(@($Plan) | ForEach-Object { "guest.$_" }) }
            function Get-CyclePlanSequenceList { param($Plan) , @(@($Plan) | ForEach-Object { [ordered]@{ name = "workload.$_"; guests = @("guest.$_") } }) }
            $r = Get-CycleGuestAndSequenceList -PlannerFatal $false -CyclePlan @('one', 'two') -Config $null 6>$null
            Assert-True ($r.Source -eq 'plan') "expected Source 'plan', got '$($r.Source)'"
            Assert-True ((@($r.GuestList) -join ',') -eq 'guest.one,guest.two') 'the resolved plan must supply the guest list'
            Assert-True (@($r.SequenceList).Count -eq 2) 'the resolved plan must supply the sequence list'
        }
    }

    It 'names the fallback key as the source when no plan resolved' {
        InModuleScope Test.InnerRunner {
            $cfg = @{ guestSequence = @('guest.ubuntu.server.24') }
            $r = Get-CycleGuestAndSequenceList -PlannerFatal $false -CyclePlan @() -Config $cfg
            Assert-True ($r.Source -eq 'guestSequence') "expected Source 'guestSequence', got '$($r.Source)'"
            Assert-True ((@($r.GuestList) -join ',') -eq 'guest.ubuntu.server.24') 'the fallback list must supply the guest list'
        }
    }

    It 'names neither when the plan could not be resolved at all' {
        InModuleScope Test.InnerRunner {
            $r = Get-CycleGuestAndSequenceList -PlannerFatal $true -CyclePlan @('e1') -Config $null
            Assert-True ($r.Source -eq 'none') "expected Source 'none', got '$($r.Source)'"
            Assert-True (@($r.GuestList).Count -eq 0) 'a cycle with no plan runs no guest'
        }
    }

    Context 'the config echo' {
        BeforeAll {
            $script:Cfg = Join-Path $TestDrive 'test.config.yml'
            Set-Content -LiteralPath $script:Cfg -Encoding utf8 -Value @(
                'guestSequence:', '- guest.ubuntu.server.24', 'logLevel: Information')
        }

        It 'states that the fallback key was not read when a plan decided the cycle' {
            $out = @(InModuleScope Test.InnerRunner -Parameters @{ p = $script:Cfg } {
                    param($p)
                    Write-CycleConfigLog -ConfigPath $p -GuestList @('guest.windows.11', 'guest.ubuntu.server.26') `
                        -SequenceList @([ordered]@{ name = 'workload.one'; guests = @('guest.windows.11', 'guest.ubuntu.server.26') }) `
                        -GuestSetSource 'plan' 3>$null
                }) -join "`n"
            Assert-True ($out -match 'guest set for this cycle: guest\.windows\.11, guest\.ubuntu\.server\.26') `
                'the block must name the guests the cycle runs'
            Assert-True ($out -match 'the guestSequence key above was not read') `
                'a reader must be told the echoed key did not decide this cycle'
            Assert-True ($out -match 'workload\.one -> guest\.windows\.11, guest\.ubuntu\.server\.26') `
                'each top-level sequence must be shown with the guest(s) it drives'
        }

        It 'states that the fallback key decided the cycle when no plan resolved' {
            $out = @(InModuleScope Test.InnerRunner -Parameters @{ p = $script:Cfg } {
                    param($p)
                    Write-CycleConfigLog -ConfigPath $p -GuestList @('guest.ubuntu.server.24') `
                        -SequenceList @() -GuestSetSource 'guestSequence' 3>$null
                }) -join "`n"
            Assert-True ($out -match 'guest set for this cycle: guest\.ubuntu\.server\.24') `
                'the block must name the guests the cycle runs'
            Assert-True ($out -match 'the guestSequence key above is what this cycle runs') `
                'the fallback path must say so, or the two paths read alike'
        }

        It 'never logs credentials even when YAML parsing fails' {
            foreach ($text in @("repositories:`n  gitHubToken: PRIVATE_FIXTURE_TOKEN`nsecrets:`n  secret: PRIVATE_FIXTURE_SECRET", "secrets: [PRIVATE_FIXTURE_SECRET")) {
                Set-Content -LiteralPath $script:Cfg -Value $text
                $out = @(InModuleScope Test.InnerRunner -Parameters @{ p = $script:Cfg } {
                    param($p) Write-CycleConfigLog -ConfigPath $p 3>&1
                }) -join "`n"
                Assert-False ($out -match 'PRIVATE_FIXTURE') 'neither config nor parser diagnostics may disclose secrets'
            }
        }

        It 'adds nothing when the caller has no cycle to describe' {
            $out = @(InModuleScope Test.InnerRunner -Parameters @{ p = $script:Cfg } {
                    param($p) Write-CycleConfigLog -ConfigPath $p 3>$null
                }) -join "`n"
            Assert-True (-not ($out -match 'guest set for this cycle')) `
                'the guest-set block belongs to a cycle, not to every config echo'
        }
    }

    It 'emits the guest set after the transcript exists, not at plan resolution' {
        # Plan resolution runs before Start-LogFile opens the cycle transcript,
        # so a line written there reaches the console and nothing else. Moving
        # the report back up would silently empty it out of every saved cycle.
        $src = Get-Content -LiteralPath (Join-Path $here 'Test.InnerRunner.psm1') -Raw
        $callIdx = $src.IndexOf('Write-CycleConfigLog -ConfigPath $ConfigPath -GuestList $GuestList')
        $resolveIdx = $src.IndexOf('$guestSeqLists = Get-CycleGuestAndSequenceList')
        Assert-True ($callIdx -gt 0) 'the config echo must receive the resolved guest set'
        Assert-True ($resolveIdx -gt 0 -and $callIdx -gt $resolveIdx) `
            'the guest-set report must run after the plan is resolved and the transcript is open'
    }
}

Describe 'Runner config and exit safety' {
    It 'keeps the last usable configuration when an edit temporarily empties the file' {
        $path = New-TempConfigFile -Content "cycle:`n  recentDisplayCount: 17`n  guestQuarantine:`n    enabled: false`n"
        try {
            $state = New-RunnerConfigState -CycleDelaySecondsFallback 0
            Sync-RunnerStepConfig -State $state -ConfigPath $path
            Assert-False $state.GuestQuarantineEnabled
            Set-Content -LiteralPath $path -Value ' ' -NoNewline
            Assert-Equal 'failed' (Sync-RunnerCycleConfig -State $state -ConfigPath $path)
            Assert-Equal 17 $state.Config.cycle.recentDisplayCount
            Assert-False $state.GuestQuarantineEnabled
        } finally { Remove-Item -LiteralPath $path -Force }
    }
    It 'does not expose malformed configuration content in reload warnings' {
        $path = New-TempConfigFile -Content "secrets: [PRIVATE_FIXTURE_SECRET"
        try {
            $state = New-RunnerConfigState -CycleDelaySecondsFallback 0
            $logged = (Sync-RunnerCycleConfig -State $state -ConfigPath $path 3>&1 | Out-String)
            Assert-False ($logged.Contains('PRIVATE_FIXTURE_SECRET'))
            Assert-True ($logged.Contains('failed'))
        } finally { Remove-Item -LiteralPath $path -Force }
    }
    It 'retains a useful history limit for missing, empty and invalid configurations' {
        InModuleScope Test.InnerRunner {
            foreach ($config in @($null, @{}, @{cycle=@{}}, @{cycle=@{recentDisplayCount=0}}, @{cycle=@{recentDisplayCount=-1}}, @{cycle=@{recentDisplayCount='bad'}})) {
                Assert-Equal 30 (Get-RunnerHistoryLimit -Config $config)
            }
            Assert-Equal 17 (Get-RunnerHistoryLimit -Config @{cycle=@{recentDisplayCount=17}})
        }
    }
    It 'refreshes the watchdog heartbeat on each inter-cycle delay tick' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $here 'Test.InnerRunner.psm1'), [ref]$null, [ref]$null)
        $wait = $ast.Find({param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Wait-WithProgress' -and $n.Extent.Text.Contains('-TotalSeconds $effectiveDelay')}, $true)
        Assert-NotNull $wait
        $callback = @($wait.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.ScriptBlockExpressionAst] })[0]
        $body = [scriptblock]::Create($callback.ScriptBlock.Extent.Text.Trim().Substring(1).TrimEnd('}'))
        # The extracted callback runs here, outside the module, so the writer it
        # calls must be importable here too.
        Import-Module (Join-Path $here 'Test.RunnerHeartbeat.psm1') -Global -DisableNameChecking
        $StepHeartbeatFile = Join-Path $TestDrive 'heartbeat'
        $cycleRestartFlagFile = Join-Path $TestDrive 'restart'
        $null = $cycleRestartFlagFile # Read by the extracted production callback.
        $ShutdownState = @{Requested=$false}
        [IO.File]::WriteAllText($StepHeartbeatFile, [datetime]::UtcNow.AddHours(-2).ToString('o'))
        Assert-False (& $body)
        Assert-True (([datetime](Get-Content -Raw $StepHeartbeatFile)).ToUniversalTime() -gt [datetime]::UtcNow.AddSeconds(-10))
        $ShutdownState.Requested=$true
        Assert-Equal 'shutdown' (& $body)
    }
    It 'marks a previously passing cycle failed before handling an unexpected exception' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $here 'Test.InnerRunner.psm1'), [ref]$null, [ref]$null)
        $branch = $ast.Find({param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '-not $script:CycleRestartHandled'}, $true)
        Assert-NotNull $branch
        $first = $branch.Clauses[0].Item2.Statements[0]
        $OverallPassed = $true
        . ([scriptblock]::Create($first.Extent.Text))
        Assert-False $OverallPassed
    }
}

Describe 'Post-sync storage refusal preserves the completed cycle' {
    BeforeAll {
        Initialize-YurunaEntryPointModuleSet -For Inner -ModulesDir $here
        Import-Module (Join-Path $here 'Test.ConfigValidator.psm1') -Global -DisableNameChecking
        Import-Module (Join-Path $here 'Test.OuterRunner.psm1') -Global -DisableNameChecking
        $script:PriorRuntimeDir = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $script:PriorCycleGeneration = Save-YurunaTestEnvironment -Name 'YURUNA_CYCLE_GENERATION'
    }
    AfterAll {
        Restore-YurunaTestEnvironment -Saved $script:PriorRuntimeDir
        Restore-YurunaTestEnvironment -Saved $script:PriorCycleGeneration
    }
    BeforeEach {
        Mock -ModuleName Test.InnerRunner Initialize-CycleGatingState {
            @{ CycleCount=42; ConsecutiveCrashes=0; FailuresBeforeAlert=3; SuccessesBeforeRearm=2; ConsecutiveFailures=1; ConsecutiveSuccesses=0; AlertArmed=$true; GatingFile='fixture-gating.json' }
        }
        Mock -ModuleName Test.InnerRunner Test-YurunaRunnerCycleGate { $true }
        Mock -ModuleName Test.InnerRunner Get-HostConditionVerdict { [pscustomobject]@{ Passed = $true; Condition = ''; Detail = ''; FailureClass = ''; Message = '' } }
        Mock -ModuleName Test.InnerRunner Initialize-HostDisplay {}
        Mock -ModuleName Test.InnerRunner Initialize-HostMetricsExporter {}
        Mock -ModuleName Test.InnerRunner Invoke-RunnerTempHousekeeping {}
        Mock -ModuleName Test.InnerRunner Initialize-CycleAuthVault {}
        Mock -ModuleName Test.InnerRunner Get-CurrentGitCommit { 'framework-sha' }
        Mock -ModuleName Test.InnerRunner Read-YurunaPoolManifest { $null }
        Mock -ModuleName Test.InnerRunner Get-ProjectGitCommitReference { @{sha='project-sha';repoUrl='fixture://project'} }
        Mock -ModuleName Test.InnerRunner Write-UncommittedChangesWarning {}
        Mock -ModuleName Test.InnerRunner Update-CycleModuleImport {}
        Mock -ModuleName Test.InnerRunner Test-RunnerHypervisorControlGate { @{Ok=$false;Message='test boundary reached'} }
        Mock -ModuleName Test.InnerRunner Write-CycleInfraFailure {}
        Mock -ModuleName Test.InnerRunner Invoke-RunnerBootstrapFailureGate {}
        Mock -ModuleName Test.InnerRunner Start-CycleLogFile {}
        $env:YURUNA_RUNTIME_DIR = Join-Path $TestDrive 'runtime'
        $env:YURUNA_CYCLE_GENERATION = 'runner:post-sync'
        $null = New-Item -ItemType Directory -Path $env:YURUNA_RUNTIME_DIR -Force
    }

    It 'handles <Case> after synchronization without replacing completed cycle evidence' -ForEach @(
        @{Case='newly invalid policy';NoClone=$false;Skip=$false;Unavailable=$false;EvidenceFails=$false;Refused=$true},
        @{Case='parent-refreshed invalid policy';NoClone=$true;Skip=$false;Unavailable=$false;EvidenceFails=$false;Refused=$true},
        @{Case='artifact write failure';NoClone=$false;Skip=$false;Unavailable=$false;EvidenceFails=$true;Refused=$true},
        @{Case='explicit gate bypass';NoClone=$false;Skip=$true;Unavailable=$false;EvidenceFails=$false;Refused=$false},
        @{Case='unavailable storage measurement';NoClone=$false;Skip=$false;Unavailable=$true;EvidenceFails=$false;Refused=$false}
    ) {
        Mock -ModuleName Test.InnerRunner Invoke-CycleCheckoutStep {
            param($RepoRoot)
            $null = New-Item -ItemType Directory -Path (Join-Path $RepoRoot 'data/work/project/test') -Force
            Set-Content -LiteralPath (Join-Path $RepoRoot 'data/work/project/test/host-storage.requirements.json') -Value '{broken'
            @{Ok=$true;Skipped=$false;ErrorMessage='';Revision='project-sha'}
        }
        $repo = Join-Path $TestDrive 'repo'
        $null = New-Item -ItemType Directory -Path (Join-Path $repo 'data/work/project/test') -Force
        $policyPath = Join-Path $repo 'data/work/project/test/host-storage.requirements.json'
        Set-Content -LiteralPath $policyPath -Value '{"schemaVersion":1,"hostPlatform":"host.macos.utm"}'
        (Invoke-ProjectStorageGate -RepoRoot $repo -HostPlatform 'host.windows.hyper-v').passed | Should -BeTrue
        if ($NoClone) {
            $null = New-Item -ItemType Directory -Path (Join-Path $repo 'data/work/project/.git') -Force
            Set-Content -LiteralPath $policyPath -Value '{broken'
        }
        if ($Unavailable) {
            Mock -ModuleName Test.ConfigPreflight Test-ProjectHostStorage {
                @{allowed=$true;status='unknown';reason='measurement unavailable';path='data/work/project/test/host-storage.requirements.json';hostStorage=@{status='unknown'}}
            }
        }
        if ($EvidenceFails) { Mock -ModuleName Test.InnerRunner Write-PreCycleConfigReport { throw 'fixture evidence storage unavailable' } }
        $lastFailurePath = Join-Path $env:YURUNA_RUNTIME_DIR 'last_failure.json'
        [IO.File]::WriteAllText($lastFailurePath, '{"preserve":"last failure"}')
        $statusPath = Join-Path $env:YURUNA_RUNTIME_DIR 'status.json'
        $status = '{"overallStatus":"pass","cycle":41,"cycleGeneration":"runner:previous","history":[{"cycle":40,"status":"pass"}]}'
        [IO.File]::WriteAllText($statusPath, $status)
        $state = @{
            RepoRoot=$repo;TestRoot=(Join-Path $repo 'framework/runner');SequencesDir='sequences';ScreenshotsDir='screenshots'
            StatusFile=$statusPath;ConfigPath='fixture.yml';TemplatePath='template.yml';HostPlatform='host.windows.hyper-v';ModulesDir=$here
            NoGitPull=$true;NoProjectClone=$NoClone;SkipPreCycleConfigCheck=$Skip;NoHostService=$true;CycleDelaySeconds=0
            CachingProxyUrl='';StartScript='fixture.ps1';StepHeartbeatFile=(Join-Path $env:YURUNA_RUNTIME_DIR 'heartbeat')
            ShutdownState=@{Requested=$false};RunnerCfgState=@{StopOnFailure=$true;GetImageRefreshSeconds=0;CycleDelaySeconds=0}
            Config=@{repositories=@{projectUrl='fixture://project'}}
        }
        Invoke-RunnerInnerCycle -State $state 6>$null 3>$null
        $state.ConfigGateFailed | Should -Be $Refused
        $state.OverallPassed | Should -BeFalse
        $state.ConsecutiveFailures | Should -Be 1
        $state.ConsecutiveCrashes | Should -Be 0
        [IO.File]::ReadAllText($statusPath) | Should -BeExactly $status
        [IO.File]::ReadAllText($lastFailurePath) | Should -BeExactly '{"preserve":"last failure"}'
        $expectedControlCalls = if ($Refused) { 0 } else { 1 }
        Should -Invoke -ModuleName Test.InnerRunner Test-RunnerHypervisorControlGate -Times $expectedControlCalls
        Should -Invoke -ModuleName Test.InnerRunner Write-CycleInfraFailure -Times $expectedControlCalls
        Should -Invoke -ModuleName Test.InnerRunner Start-CycleLogFile -Times 0
        if ($Refused) {
            $cycleState = $state
            $OverallPassed = $state.OverallPassed
            $ExitOk = 0; $ExitFailure = 1
            $null = @($cycleState, $OverallPassed, $ExitOk, $ExitFailure) # Inputs read by the production exit expression below.
            $innerAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $here 'Invoke-InnerRunner.ps1'), [ref]$null, [ref]$null)
            $exitAssignment = $innerAst.Find({param($node) $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$finalCode'}, $true)
            . ([scriptblock]::Create($exitAssignment.Extent.Text))
            $finalCode | Should -Be 78
            $fault = Get-RunnerAttemptFault -RuntimeDir $env:YURUNA_RUNTIME_DIR -AttemptGeneration $env:YURUNA_CYCLE_GENERATION -ExitCode $finalCode
            $fault.FailureClass | Should -Be 'config_gate_failed'
            $fault.IsCrash | Should -BeFalse
            if (-not $EvidenceFails) {
                $fault.Evidence.structuredResult.storageAdmission.status | Should -Be 'invalid'
            }
        }
    }
}

# status.json is served without authentication. The cycle published the
# configured framework URL as typed in its top-level repoUrl, so a token
# written into the URL reached every reader of the status page.
Describe 'Cycle status provenance carries no repository credentials' {
    It 'passes every repository URL it publishes through ConvertTo-GitSourceSafeUrl' {
        $path = Join-Path $PSScriptRoot 'Test.InnerRunner.psm1'
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
        $calls = @($ast.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Initialize-StatusDocument' }, $true))
        Assert-True ($calls.Count -ge 1) 'fixture sanity: the cycle initializes its status document'
        foreach ($call in $calls) {
            $elements = $call.CommandElements
            for ($i = 0; $i -lt $elements.Count - 1; $i++) {
                if ($elements[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and $elements[$i].ParameterName -eq 'RepoUrl') {
                    Assert-Match -Pattern 'ConvertTo-GitSourceSafeUrl' -Actual $elements[$i + 1].Extent.Text `
                        -Because "line $($call.Extent.StartLineNumber): -RepoUrl is published in status.json"
                }
            }
        }
    }
}

# The dispatcher ran after Complete-CycleRun closed the transcript, and only on
# a cycle that also alerted, so its decision reached neither the cycle folder
# nor the event stream the pool reads.
# The recovery handlers for these two classes quote fields from the record; no
# producer wrote them, so every recommendation fell back to generic wording.
Describe 'A failure record carries the fields its class handler quotes' {
    BeforeAll {
        function global:New-InfraFailureRecord {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global builder signature Write-CycleInfraFailure binds by name.')]
            param($Stage, $FailureClass, $Severity, $GuestKey, $VMName, $HostPlatform, $ErrorMessage)
            @{ File  = [ordered]@{ stage = $Stage; failureClass = $FailureClass; errorMessage = $ErrorMessage }
               Event = [ordered]@{ stage = $Stage } }
        }
        function global:Send-CycleEventSafely {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global event-sink signature bound by name.')]
            param($EventRecord)
        }
        function global:Set-LastFailureSummary {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
                Justification = 'Stub mirrors the -Global summary-sink signature bound by name.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '',
                Justification = '-Confirm is a plain pass-through switch in the signature being mirrored.')]
            param($FailureClass, $Severity, $SequenceName, $GuestKey, $StepName, $ErrorMessage, $VMName, $ClassificationSource, $Reason, [switch]$Confirm)
        }
        Import-Module (Join-Path $PSScriptRoot 'Test.StateFile.psm1') -Global -DisableNameChecking
        $script:SavedLogDir = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR'
    }
    AfterAll {
        Remove-Item function:global:New-InfraFailureRecord, function:global:Send-CycleEventSafely, function:global:Set-LastFailureSummary -ErrorAction SilentlyContinue
        Restore-YurunaTestEnvironment -Saved $script:SavedLogDir
    }
    BeforeEach {
        $env:YURUNA_LOG_DIR = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $env:YURUNA_LOG_DIR
    }
    AfterEach {
        & (Get-Module Test.InnerRunner) {
            $script:CycleHostNetworkDegraded = $null
            $script:CycleHostNetworkVerdict = $null
            $script:CycleHostNetworkRecordField = $null
        }
    }

    It 'records the two addresses of a dhcp_identity_unbounded move' {
        & (Get-Module Test.InnerRunner) {
            Write-CycleInfraFailure -Stage 'GuestAddressBound' -FailureClass 'dhcp_identity_unbounded' -GuestKey '(guest addressing)' `
                -ErrorMessage 'moved' -HostPlatform 'host.test' -ClassDetail @{ previousAddress = '192.0.2.10'; currentAddress = '192.0.2.11' }
        }
        $doc = Get-Content -Raw -LiteralPath (Join-Path $env:YURUNA_LOG_DIR 'last_failure.json') | ConvertFrom-Json -AsHashtable
        $doc.previousAddress | Should -BeExactly '192.0.2.10'
        $doc.currentAddress | Should -BeExactly '192.0.2.11'
    }

    It 'records the managed snapshot name when the runner refuses the snapshot' {
        function global:Set-StepStatus { param($GuestKey, $StepName, $Status, $ErrorMessage) $null = $GuestKey, $StepName, $Status, $ErrorMessage }
        function global:Set-GuestStatus { param($GuestKey, $Status) $null = $GuestKey, $Status }
        try {
            $state = @{ SnapshotRefused = $true; OverallPassed = $true; Control = '' }
            & (Get-Module Test.InnerRunner) {
                param($IterState)
                Complete-GuestStepFailure -IterState $IterState -GuestKey 'guest.ubuntu.server.26' -VMName 'test-guest.ubuntu.server.26-01' `
                    -StepName 'New-YurunaVM' -ErrorMessage 'refused' -HostPlatform 'host.test' -FailureClass 'plan_invalid' `
                    -ClassDetail @{ snapshotId = 'website-0123456789ab' }
            } $state
            $doc = Get-Content -Raw -LiteralPath (Join-Path $env:YURUNA_LOG_DIR 'last_failure.json') | ConvertFrom-Json -AsHashtable
            $doc.failureClass | Should -BeExactly 'plan_invalid'
            $doc.snapshotId | Should -BeExactly 'website-0123456789ab' -Because 'the plan_invalid handler gives snapshot advice only for a record with the name'
            $state.Control | Should -BeExactly 'continue'
        } finally {
            Remove-Item function:global:Set-StepStatus, function:global:Set-GuestStatus -ErrorAction SilentlyContinue
        }
    }

    It 'records the switch and verdict when it files a host_network_degraded failure' {
        & (Get-Module Test.InnerRunner) {
            $script:CycleHostNetworkDegraded = $true
            $script:CycleHostNetworkRecordField = [ordered]@{ hostNetworkSwitch = 'LabBridge'; hostNetworkVerdict = 'no-uplink' }
            Write-CycleInfraFailure -Stage 'StartVM' -FailureClass 'network_timeout' -GuestKey 'guest.one' -ErrorMessage 'no address' -HostPlatform 'host.test'
        }
        $doc = Get-Content -Raw -LiteralPath (Join-Path $env:YURUNA_LOG_DIR 'last_failure.json') | ConvertFrom-Json -AsHashtable
        $doc.failureClass | Should -BeExactly 'host_network_degraded'
        $doc.hostNetworkSwitch | Should -BeExactly 'LabBridge'
        $doc.hostNetworkVerdict | Should -BeExactly 'no-uplink'
    }

    It 'records them when it re-files an engine record against the host' {
        $failFile = Join-Path $env:YURUNA_LOG_DIR 'last_failure.json'
        [IO.File]::WriteAllText($failFile, (@{ failureClass = 'network_timeout'; guestKey = 'guest.one'; stepName = 'fetch' } | ConvertTo-Json))
        $null = & (Get-Module Test.InnerRunner) {
            $script:CycleHostNetworkDegraded = $true
            $script:CycleHostNetworkVerdict = 'LabBridge=no-uplink'
            $script:CycleHostNetworkRecordField = [ordered]@{ hostNetworkSwitch = 'LabBridge'; hostNetworkVerdict = 'no-uplink' }
            Write-CycleHostNetworkReclassification -GuestKey 'guest.one'
        }
        $doc = Get-Content -Raw -LiteralPath $failFile | ConvertFrom-Json -AsHashtable
        $doc.failureClass | Should -BeExactly 'host_network_degraded'
        $doc.stepName | Should -BeExactly 'fetch' -Because 'the engine fields are kept'
        $doc.hostNetworkSwitch | Should -BeExactly 'LabBridge'
        $doc.hostNetworkVerdict | Should -BeExactly 'no-uplink'
    }
}

Describe 'Every failed cycle records its remediation decision inside the cycle' {
    It 'dispatches before Complete-CycleRun, outside the alert latch' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'Test.InnerRunner.psm1'), [ref]$null, [ref]$null)
        $commands = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        $complete = @($commands | Where-Object { $_.GetCommandName() -eq 'Complete-CycleRun' })
        Assert-Equal -Expected 1 -Actual $complete.Count -Because 'fixture sanity: one cycle finalization'
        $early = @($commands | Where-Object { $_.GetCommandName() -eq 'Invoke-Remediation' -and $_.Extent.StartOffset -lt $complete[0].Extent.StartOffset })
        Assert-Equal -Expected 2 -Actual $early.Count -Because 'a runner cycle and an orchestration cycle each decide before the transcript closes'
        foreach ($call in $early) {
            $node = $call.Parent
            while ($node) {
                if ($node -is [System.Management.Automation.Language.IfStatementAst]) {
                    foreach ($clause in $node.Clauses) {
                        Assert-False ($clause.Item1.Extent.Text -match 'AlertArmed') 'the decision is not gated on the alert latch'
                    }
                }
                $node = $node.Parent
            }
        }
    }

    # An orchestration cycle seals its own transcript inside
    # Invoke-OrchestrationSequence, so a decision made after it returns reached
    # neither the cycle folder nor its stream.
    It 'hands an orchestration cycle''s decision to the orchestrator and ships its payload' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'Test.InnerRunner.psm1'), [ref]$null, [ref]$null)
        $orchestrate = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-OrchestrationSequence' }, $true))
        Assert-Equal -Expected 1 -Actual $orchestrate.Count -Because 'fixture sanity: one orchestration dispatch'
        $sealIndex = -1
        for ($i = 0; $i -lt $orchestrate[0].CommandElements.Count; $i++) {
            $element = $orchestrate[0].CommandElements[$i]
            if ($element -is [System.Management.Automation.Language.CommandParameterAst] -and $element.ParameterName -eq 'BeforeSeal') { $sealIndex = $i }
        }
        Assert-True ($sealIndex -gt 0) 'the dispatch passes -BeforeSeal'
        $blockName = $orchestrate[0].CommandElements[$sealIndex + 1].Extent.Text.TrimStart('$')
        $assignment = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq "`$$blockName" }, $true))
        Assert-Equal -Expected 1 -Actual $assignment.Count -Because "one assignment of `$$blockName"
        $block = $assignment[0].Right.Extent.Text
        Assert-Match 'Invoke-Remediation -FailureRecord' $block 'the block makes the decision'
        Assert-Match "-cne 'fail'" $block 'the block decides only on a failed orchestration'
        $function = $orchestrate[0].Parent
        while ($function -and $function -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $function = $function.Parent }
        Assert-Match '\$cycleFailureEventData = \$orchestrationDecision\.EventData' $function.Extent.Text 'the alert ships the payload decided before the seal'
    }
}


# A cycle whose planned guests were all quarantined exited 0, ended the failure
# streak and re-armed the alert, so a host that tested nothing read as healthy;
# and a pass that Complete-CycleRun turned into a failure still exited 0.
Describe 'A cycle that failed nothing but skipped a planned guest is degraded' {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot 'Test.RecoveryContract.psm1') -Global -DisableNameChecking
        $script:InnerAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'Test.InnerRunner.psm1'), [ref]$null, [ref]$null)
        $script:CycleAst = @($script:InnerAst.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-RunnerInnerCycle' }, $true))[0]
    }
    It 'counts <Case>' -TestCases @(
        @{ Case = 'a pass'; Status = 'pass'; Skipped = 0; Verdict = 'passed'; Crashes = 0; Failures = 0; Successes = 2; Armed = $true; Rearmed = $true }
        @{ Case = 'a pass that skipped a guest'; Status = 'pass'; Skipped = 1; Verdict = 'degraded'; Crashes = 0; Failures = 2; Successes = 1; Armed = $false; Rearmed = $false }
        @{ Case = 'a failure'; Status = 'fail'; Skipped = 0; Verdict = 'failed'; Crashes = 3; Failures = 2; Successes = 1; Armed = $false; Rearmed = $false }
        @{ Case = 'a failure that also skipped a guest'; Status = 'fail'; Skipped = 2; Verdict = 'failed'; Crashes = 3; Failures = 2; Successes = 1; Armed = $false; Rearmed = $false }
    ) {
        param($Status, $Skipped, $Verdict, $Crashes, $Failures, $Successes, $Armed, $Rearmed)
        $r = & (Get-Module Test.InnerRunner) {
            param($s, $k)
            Resolve-CycleVerdict -FinalStatus $s -SkippedGuestCount $k -ConsecutiveCrashes 3 -ConsecutiveFailures 2 `
                -ConsecutiveSuccesses 1 -AlertArmed $false -SuccessesBeforeRearm 2
        } $Status $Skipped
        $r.Verdict | Should -Be $Verdict
        $r.ConsecutiveCrashes | Should -Be $Crashes
        $r.ConsecutiveFailures | Should -Be $Failures
        $r.ConsecutiveSuccesses | Should -Be $Successes
        $r.AlertArmed | Should -Be $Armed
        $r.Rearmed | Should -Be $Rearmed
    }
    It 'records every quarantine skip and reads the verdict from the status the cycle was finalized with' {
        $skipBranch = @($script:CycleAst.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '$qGate.Skip' }, $true))
        Assert-Equal -Expected 1 -Actual $skipBranch.Count -Because 'fixture sanity: one quarantine skip branch'
        Assert-Match -Pattern '\$skippedGuests\.Add\(' -Actual $skipBranch[0].Clauses[0].Item2.Extent.Text -Because 'a skipped guest is counted'
        $commands = @($script:CycleAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        $complete = @($commands | Where-Object { $_.GetCommandName() -eq 'Complete-CycleRun' })
        $resolve = @($commands | Where-Object { $_.GetCommandName() -eq 'Resolve-CycleVerdict' })
        Assert-Equal -Expected 1 -Actual $resolve.Count -Because 'one verdict per cycle'
        Assert-True ($resolve[0].Extent.StartOffset -gt $complete[0].Extent.StartOffset) 'the verdict is read after the cycle is finalized'
        Assert-Match -Pattern '-FinalStatus \$FinalStatus\b' -Actual $resolve[0].Extent.Text -Because 'the finalized status decides, not the flag passed in'
        Assert-Match -Pattern '-SkippedGuestCount \$skippedGuests\.Count\b' -Actual $resolve[0].Extent.Text -Because 'the skips decide degraded'
        $assigned = @($script:CycleAst.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$OverallPassed' -and
            $n.Extent.StartOffset -gt $resolve[0].Extent.StartOffset -and $n.Right.Extent.Text -match '\$verdict\.Verdict' }, $true))
        Assert-Equal -Expected 1 -Actual $assigned.Count -Because 'the exit path reads the verdict'
    }
    It 'exits <Code> for passed=<Passed> degraded=<Degraded>' -TestCases @(
        @{ Passed = $true; Degraded = $true; Code = 75 }
        @{ Passed = $true; Degraded = $false; Code = 0 }
        @{ Passed = $false; Degraded = $false; Code = 1 }
    ) {
        param($Passed, $Degraded, $Code)
        $cycleState = @{ ConfigGateFailed = $false; Degraded = $Degraded }
        $OverallPassed = $Passed
        $ExitOk = 0; $ExitFailure = 1
        $null = @($cycleState, $OverallPassed, $ExitOk, $ExitFailure) # Inputs read by the production exit expression below.
        $scriptAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'Invoke-InnerRunner.ps1'), [ref]$null, [ref]$null)
        $exitAssignment = $scriptAst.Find({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$finalCode' }, $true)
        . ([scriptblock]::Create($exitAssignment.Extent.Text))
        $finalCode | Should -Be $Code
    }
}

# A host that lost its guest network re-ran the stranded-VM sweep in process at
# every refused cycle, with no bound, so a hypervisor that stopped answering
# held the refusal until the preamble watchdog killed the cycle.
Describe 'The sweep on the host-network refusal path' {
    BeforeAll {
        # The gate lives in Invoke-CycleHostNetworkGate; the entry script only calls it.
        $script:InnerScriptAst = Get-YurunaTestFunctionAst -Path (Join-Path $PSScriptRoot 'Test.InnerRunner.psm1') -FunctionName 'Invoke-CycleHostNetworkGate'
    }
    It 'runs once per loss, in a bounded process of its own' {
        $commands = @($script:InnerScriptAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        $inProcess = @($commands | Where-Object { $_.InvocationOperator -eq 'Ampersand' -and $_.Extent.Text -match 'Remove-TestVM\.ps1' })
        Assert-Equal -Expected 0 -Actual $inProcess.Count -Because 'the sweep never runs in the inner process'
        $bounded = @($commands | Where-Object { $_.GetCommandName() -eq 'Invoke-BoundedNativeCommand' -and $_.Extent.Text -match 'Remove-TestVM\.ps1' })
        Assert-Equal -Expected 1 -Actual $bounded.Count -Because 'one bounded sweep'
        Assert-Match -Pattern '-TimeoutSeconds \d+' -Actual $bounded[0].Extent.Text
        $guard = $bounded[0].Parent
        while ($guard -and -not ($guard -is [System.Management.Automation.Language.IfStatementAst] -and $guard.Clauses[0].Item1.Extent.Text -eq '$hostNetworkSweptUtc')) { $guard = $guard.Parent }
        Assert-True ($null -ne $guard) 'the sweep sits behind the memory of an earlier sweep in this loss'
        $records = @($script:InnerScriptAst.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Write-YurunaStateFileJson' -and $n.Extent.Text -match 'HostNetworkStateFile' }, $true))
        Assert-True ($records.Count -ge 2) 'the streak record is written each lost cycle and after the sweep'
        foreach ($record in $records) { Assert-Match -Pattern 'sweptUtc\s*=' -Actual $record.Extent.Text -Because 'every write keeps the memory' }
    }
}

Describe 'The inter-cycle wait paces only a cycle that another will follow' {
    It 'waits the configured seconds when no one-shot run owns the runtime' {
        InModuleScope Test.InnerRunner {
            Mock Get-YurunaOneShotLeaseState { [pscustomobject]@{ State = 'Missing' } }
            Assert-Equal 300 (Get-InterCycleDelaySeconds -CycleDelaySeconds 300 -RuntimeDir $TestDrive)
        }
    }
    It 'skips the wait while a one-shot run holds the lease, without touching the configured value' {
        InModuleScope Test.InnerRunner {
            foreach ($state in 'Held', 'Self') {
                Mock Get-YurunaOneShotLeaseState { [pscustomobject]@{ State = $state } }.GetNewClosure()
                Assert-Equal 0 (Get-InterCycleDelaySeconds -CycleDelaySeconds 300 -RuntimeDir $TestDrive) -Because "a $state lease means no cycle follows"
            }
        }
    }
    It 'keeps the wait when the lease holder cannot be identified or the lease cannot be read' {
        InModuleScope Test.InnerRunner {
            Mock Get-YurunaOneShotLeaseState { [pscustomobject]@{ State = 'Unknown' } }
            Assert-Equal 300 (Get-InterCycleDelaySeconds -CycleDelaySeconds 300 -RuntimeDir $TestDrive)
            Mock Get-YurunaOneShotLeaseState { throw 'unreadable' }
            Assert-Equal 300 (Get-InterCycleDelaySeconds -CycleDelaySeconds 300 -RuntimeDir $TestDrive)
        }
    }
    It 'leaves a zero delay at zero and the cycle uses the helper' {
        InModuleScope Test.InnerRunner {
            Assert-Equal 0 (Get-InterCycleDelaySeconds -CycleDelaySeconds 0 -RuntimeDir $TestDrive)
        }
        $text = Get-Content -Raw (Join-Path $here 'Test.InnerRunner.psm1')
        Assert-Match -Pattern '\$effectiveDelay = Get-InterCycleDelaySeconds' -Actual $text -Because 'the cycle''s wait takes its length from the helper'
    }
}

# A step whose handler runs a host command this host does not have stops the
# cycle at its plan, on the path every capability gap takes: the operator
# banner, a plan_invalid record, and an empty guest list, so no VM is built.
Describe 'The capability gate refuses a plan whose steps need a missing host command' {
    BeforeAll {
        Import-Module (Join-Path $here 'Test.Capability.psm1') -Force -DisableNameChecking -Global
        Import-Module (Join-Path $here 'Test.SequenceHandler.psm1') -Force -DisableNameChecking -Global -WarningAction SilentlyContinue
        $script:HostCommandPlanRoot = New-YurunaTestTempDir -Prefix 'yrn-gate-plan'
        $script:HostCommandPlan = Join-Path $script:HostCommandPlanRoot 'workload.fixture.ssh.yml'
        [IO.File]::WriteAllText($script:HostCommandPlan, @'
guestPrerequisites:
  ubuntu.server.24: []
component:
  - action: waitForSeconds
    seconds: 1
  - action: sshExec
    command: "true"
'@)
        # The refusal branch of the cycle's capability gate, run on its own.
        $gate = (Get-YurunaTestFunctionAst -Path (Join-Path $here 'Test.InnerRunner.psm1') -FunctionName 'Invoke-RunnerInnerCycle').Find({ param($n)
                $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '-not $cap.supported' }, $true)
        $body = $gate.Clauses[0].Item2.Extent.Text
        $script:CapabilityRefusal = $body.Substring(1, $body.Length - 2)
    }
    AfterAll { Remove-YurunaTestTempDir $script:HostCommandPlanRoot }

    It 'files plan_invalid naming each missing command and its step, and leaves no guest to build' {
        $savedPath = Save-YurunaTestEnvironment -Name 'PATH'
        try {
            # A PATH that holds neither ssh nor ssh-keygen.
            $env:PATH = $script:HostCommandPlanRoot
            $cap = Test-CyclePlanCapability -SequencePath @($script:HostCommandPlan) -HostPlatform 'host.ubuntu.kvm'
        } finally { Restore-YurunaTestEnvironment -Saved $savedPath }
        $cap.supported | Should -BeFalse
        @($cap.missingHostCommand | ForEach-Object { $_.command }) | Should -Be @('ssh', 'ssh-keygen')

        Mock -ModuleName Test.InnerRunner Write-CycleInfraFailure {}
        $result = InModuleScope Test.InnerRunner -Parameters @{ Cap = $cap; Refusal = $script:CapabilityRefusal } {
            param($Cap, $Refusal)
            $HostPlatform = 'host.ubuntu.kvm'
            $GuestList = @('guest.ubuntu.server.24')
            $SequenceList = @('workload.fixture.ssh')
            $OverallPassed = $true
            $null = @($Cap, $HostPlatform) # Inputs read by the refusal branch run below, as $cap and $HostPlatform.
            $banner = @(. ([scriptblock]::Create($Refusal)))
            @{
                GuestList = $GuestList; SequenceList = $SequenceList; OverallPassed = $OverallPassed; Banner = $banner
                StepLine = Format-YurunaOperatorMessage -Key 'runner.capability_gate_host_command_step' -Arguments @{ sequence = 'workload.fixture.ssh'; step = 2; action = 'sshExec' }
            }
        }
        $result.GuestList.Count | Should -Be 0 -Because 'the guest loop must build nothing'
        $result.SequenceList.Count | Should -Be 0
        $result.OverallPassed | Should -BeFalse
        $result.Banner | Should -Contain '    - ssh'
        $result.Banner | Should -Contain '    - ssh-keygen'
        @($result.Banner | Where-Object { $_ -eq $result.StepLine }).Count | Should -Be 2 -Because 'each missing command names the step that runs it'
        Should -Invoke -ModuleName Test.InnerRunner Write-CycleInfraFailure -Times 1 -Exactly -ParameterFilter {
            $Stage -eq 'Test-CyclePlanCapability' -and $FailureClass -eq 'plan_invalid' -and
            $ErrorMessage.Contains('Missing host commands: ssh (workload.fixture.ssh step 2 sshExec); ssh-keygen (workload.fixture.ssh step 2 sshExec)')
        }
    }
}

# tapOn locates words with Tesseract alone, so a host without it cannot run the
# step whatever other OCR providers it has; the gate says so before any VM work.
Describe 'The capability gate refuses a plan whose steps need a missing OCR engine' {
    BeforeAll {
        Import-Module (Join-Path $here 'Test.Capability.psm1') -Force -DisableNameChecking -Global
        Import-Module (Join-Path $here 'Test.SequenceHandler.psm1') -Force -DisableNameChecking -Global -WarningAction SilentlyContinue
        $script:OcrEnginePlanRoot = New-YurunaTestTempDir -Prefix 'yrn-gate-engine'
        $script:OcrEnginePlan = Join-Path $script:OcrEnginePlanRoot 'workload.fixture.tapon.yml'
        [IO.File]::WriteAllText($script:OcrEnginePlan, @'
guestPrerequisites:
  ubuntu.server.24: []
workload:
  - action: tapOn
    label: Next
'@)
        # The refusal branch of the cycle's capability gate, run on its own.
        $gate = (Get-YurunaTestFunctionAst -Path (Join-Path $here 'Test.InnerRunner.psm1') -FunctionName 'Invoke-RunnerInnerCycle').Find({ param($n)
                $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '-not $cap.supported' }, $true)
        $body = $gate.Clauses[0].Item2.Extent.Text
        $script:OcrEngineRefusal = $body.Substring(1, $body.Length - 2)
    }
    AfterAll { Remove-YurunaTestTempDir $script:OcrEnginePlanRoot }

    It 'names a missing OCR engine and its step in the banner and the record' {
        Mock Test-OcrProviderAvailable -ModuleName Test.Capability { $false }
        $cap = Test-CyclePlanCapability -SequencePath @($script:OcrEnginePlan) -HostPlatform 'host.ubuntu.kvm'
        $cap.supported | Should -BeFalse
        @($cap.missingOcrEngine | ForEach-Object { $_.engine }) | Should -Be @('tesseract')

        Mock -ModuleName Test.InnerRunner Write-CycleInfraFailure {}
        $result = InModuleScope Test.InnerRunner -Parameters @{ Cap = $cap; Refusal = $script:OcrEngineRefusal } {
            param($Cap, $Refusal)
            $HostPlatform = 'host.ubuntu.kvm'
            $GuestList = @('guest.ubuntu.server.24')
            $SequenceList = @('workload.fixture.tapon')
            $OverallPassed = $true
            $null = @($Cap, $HostPlatform, $GuestList, $SequenceList, $OverallPassed) # Inputs read by the refusal branch run below.
            $banner = @(. ([scriptblock]::Create($Refusal)))
            @{
                Banner = $banner
                StepLine = Format-YurunaOperatorMessage -Key 'runner.capability_gate_ocr_engine_step' -Arguments @{ sequence = 'workload.fixture.tapon'; step = 1; action = 'tapOn' }
            }
        }
        $result.Banner | Should -Contain '    - tesseract'
        $result.Banner | Should -Contain $result.StepLine
        Should -Invoke -ModuleName Test.InnerRunner Write-CycleInfraFailure -Times 1 -Exactly -ParameterFilter {
            $Stage -eq 'Test-CyclePlanCapability' -and $FailureClass -eq 'plan_invalid' -and
            $ErrorMessage.EndsWith('; Missing OCR engines: tesseract (workload.fixture.tapon step 1 tapOn)')
        }
    }
}

# A cycle the runner opens and an orchestration cycle it dispatches take the
# same cycle-start capture. The orchestrator returns its exit code on the
# success stream, so the capture reports on the information stream instead.
Describe 'The cycle-start host diagnostic of a cycle the runner opens' {
    BeforeAll {
        Import-Module (Join-Path $here 'Test.Performance.psm1') -Global -DisableNameChecking
    }
    AfterAll { Remove-Variable -Name __hostDiagnosticPerf -Scope Global -ErrorAction SilentlyContinue }

    It 'writes the dump at the cycle-folder root, reports it off the success stream, then opens the perf log over it' {
        $repo = Join-Path $TestDrive 'host-diagnostic-repo'
        $cycle = Join-Path $TestDrive '000001.host-diagnostic-cycle'
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $repo 'framework/automation'), $cycle
        Set-Content -LiteralPath (Join-Path $repo 'framework/automation/Get-SystemDiagnostic.ps1') -Encoding utf8 -Value @(
            'param([string]$OutFile)'
            'Set-Content -LiteralPath $OutFile -Value ''fixture host state'''
            'Set-Content -LiteralPath "$OutFile.json" -Value ''{"schema":"yuruna.diagnostic.problems/v1","count":0,"byClass":{},"problems":[]}'''
        )
        $global:__hostDiagnosticPerf = $null
        Mock -ModuleName Test.InnerRunner Start-PerfCycle {
            $global:__hostDiagnosticPerf = @{ Path = $HostDiagnosticPath; Existed = (Test-Path -LiteralPath $HostDiagnosticPath) }
        }
        $saved = Save-YurunaTestGlobal -Name '__YurunaCycleFolder'
        try {
            Set-YurunaTestGlobal -Value @{ __YurunaCycleFolder = $cycle }
            $result = InModuleScope Test.InnerRunner -Parameters @{ Repo = $repo } {
                param($Repo)
                $output = @(Start-CycleHostDiagnostic -RepoRoot $Repo -CycleStartTimeUtc '2026-01-01T00:00:00Z' -HostPlatform 'host.ubuntu.kvm' `
                        -Hostname 'fixture' -GitCommit 'framework-sha' -ProjectGitCommit '' -InformationVariable reported 6>$null)
                @{
                    Output   = $output
                    Reported = @($reported | ForEach-Object { [string]$_.MessageData })
                    Expected = @(
                        (Format-YurunaOperatorMessage -Key 'runner.operator_129990a926a40e2a' -Arguments @{ cycleBaseName = '000001.host-diagnostic-cycle' })
                        (Format-YurunaOperatorMessage -Key 'runner.operator_2f2b89b8229b6a83')
                    )
                }
            }
        } finally {
            Restore-YurunaTestGlobal -Saved $saved
        }
        $dump = Join-Path $cycle 'host.diagnostic.txt'
        (Test-Path -LiteralPath $dump) | Should -BeTrue -Because 'the dump sits at the cycle-folder root'
        $result.Output.Count | Should -Be 0 -Because 'no caller''s success-stream value may carry the capture''s lines'
        $result.Reported | Should -Be $result.Expected
        Should -Invoke -ModuleName Test.InnerRunner Start-PerfCycle -Times 1 -Exactly
        $global:__hostDiagnosticPerf.Path | Should -Be $dump -Because 'the perf log hashes the dump'
        $global:__hostDiagnosticPerf.Existed | Should -BeTrue -Because 'the dump is written before the perf log opens'
    }

    It 'counts a diagnostic that ran out of time in the cycle report''s problem tally' {
        $repo = Join-Path $TestDrive 'host-diagnostic-stalled-repo'
        $cycle = Join-Path $TestDrive '000002.host-diagnostic-stalled-cycle'
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $repo 'framework/automation'), $cycle
        Set-Content -LiteralPath (Join-Path $repo 'framework/automation/Get-SystemDiagnostic.ps1') -Encoding utf8 -Value @(
            'param([string]$OutFile)'
            'Set-Content -LiteralPath $OutFile -Value ''fixture host state before the stall'''
            'Start-Sleep -Seconds 60'
        )
        # The real bounded runner, with a one-second bound in place of the
        # 120 seconds the cycle start gives it.
        $script:RealBoundedDiagnostic = & (Get-Module Test.InnerRunner) { ${function:Invoke-BoundedHostSystemDiagnostic} }
        Mock -ModuleName Test.InnerRunner Invoke-BoundedHostSystemDiagnostic {
            & $script:RealBoundedDiagnostic -ScriptPath $ScriptPath -OutFile $OutFile -TimeoutSeconds 1
        }
        $saved = Save-YurunaTestGlobal -Name '__YurunaCycleFolder'
        try {
            Set-YurunaTestGlobal -Value @{ __YurunaCycleFolder = $cycle }
            $result = InModuleScope Test.InnerRunner -Parameters @{ Repo = $repo } {
                param($Repo)
                $output = @(Save-CycleHostDiagnostic -RepoRoot $Repo -InformationVariable reported 6>$null)
                @{
                    Output   = $output
                    Reported = @($reported | ForEach-Object { [string]$_.MessageData })
                    Tally    = Format-YurunaOperatorMessage -Key 'runner.operator_5d4003f8fdb37099' -Arguments @{ diagCount = '1'; diagTally = 'DIAG.host-timeout=1' }
                    Timeout  = Format-YurunaOperatorMessage -Key 'runner.host_diagnostic_timeout'
                }
            }
        } finally {
            Restore-YurunaTestGlobal -Saved $saved
        }
        $dump = Join-Path $cycle 'host.diagnostic.txt'
        $result.Output | Should -Be @($dump) -Because 'the path stays the only success-stream value'
        $result.Reported | Should -Contain $result.Tally
        @(Get-Content -LiteralPath $dump)[-1] | Should -Be $result.Timeout
        $sidecar = Get-Content -Raw -LiteralPath "$dump.json" | ConvertFrom-Json -AsHashtable
        $sidecar.schema | Should -Be 'yuruna.diagnostic.problems/v1'
        $sidecar.count | Should -Be 1
        $sidecar.byClass['DIAG.host-timeout'] | Should -Be 1
        $sidecar.problems[0].class | Should -Be 'DIAG.host-timeout'
        $sidecar.problems[0].message | Should -Be $result.Timeout
    }
}

# The cycle-start sweep deletes what a killed or restarted cycle left behind,
# and with it the only trace of what became of those VMs while no runner
# watched them. Each one is recorded first, as its hypervisor reported it
# before the cycle-start admission stopped anything.
Describe 'The cycle-start sweep records each leftover VM before deleting it' {
    BeforeAll {
        Import-Module (Join-Path $here 'Test.EventSchema.psm1') -Force -DisableNameChecking -Global
        # The admission, and the platform-state read the record shares with it.
        Import-Module (Join-Path $here 'Test.HostContract.psm1') -Force -DisableNameChecking -Global
        $script:LeftoverStubName = @('Get-VMName', 'Resolve-HyperVVM', 'Get-VMStateRecord', 'Get-KvmDomainState', 'Get-VMState', 'Stop-YurunaVMForce', 'Send-CycleEventSafely')
        # Stands in for Remove-TestVM.ps1: notes whether the record was
        # already on disk, then, as the script does, reads the inventory
        # itself, gives up when that read fails and deletes every VM it lists.
        $script:LeftoverTestRoot = Join-Path $TestDrive 'framework/runner'
        $null = New-Item -ItemType Directory -Force -Path $script:LeftoverTestRoot, (Join-Path $TestDrive 'operate')
        Set-Content -LiteralPath (Join-Path $TestDrive 'operate/Remove-TestVM.ps1') -Encoding utf8 -Value @(
            'param([string[]]$Prefix, [switch]$Quiet)'
            '$null = $Quiet'
            '$recorded = [bool]$global:__YurunaCycleFolder -and (Test-Path -LiteralPath (Join-Path $global:__YurunaCycleFolder ''leftover-vms.json''))'
            '$global:__leftoverSweeps.Add([pscustomobject]@{ Prefix = $Prefix; RecordedFirst = $recorded })'
            'try { $targets = @(Get-VMName -Prefix $Prefix) } catch { return }'
            'foreach ($vmName in $targets) { $null = $global:__leftoverVms.Remove($vmName) }'
        )
        # Each driver's raw-state read over one table of VM states, mapped to
        # the folded state the way that driver maps it.
        $script:LeftoverReader = @{
            'Resolve-HyperVVM'   = {
                param($VMName)
                $raw = [string]$global:__leftoverRaw[$VMName]
                [pscustomobject]@{ Presence = 'present'; Cause = 'ok'; VM = [pscustomobject]@{
                        Name = $VMName; State = $raw; Uptime = $(if ($raw -eq 'Running') { [timespan]::FromHours(49) } else { [timespan]::Zero })
                        CreationTime = [datetime]::new(2026, 1, 2, 3, 4, 5, [DateTimeKind]::Utc) } }
            }
            'Get-VMStateRecord'  = {
                param($VMName)
                $raw = [string]$global:__leftoverRaw[$VMName]
                [pscustomobject]@{ VMName = $VMName; State = $(if ($raw -eq 'started') { 'running' } else { 'stopped' }); RawState = $raw; Registration = 'Registered'; Reason = 'observed' }
            }
            'Get-KvmDomainState' = {
                param($VMName)
                $raw = [string]$global:__leftoverRaw[$VMName]
                [pscustomobject]@{ State = $(if ($raw -eq 'running') { 'running' } else { 'stopped' }); Raw = $raw; Reason = 'observed' }
            }
        }
        function Set-LeftoverDriverStub {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test stub: defines a global stand-in for a driver command, which the AfterEach removes.')]
            param([string]$Name, [scriptblock]$Body)
            Set-Item -Path "Function:\global:$Name" -Value $Body
        }
        function Invoke-LeftoverSweep {
            InModuleScope Test.InnerRunner -Parameters @{ TestRoot = $script:LeftoverTestRoot } {
                param($TestRoot)
                $null = Remove-CycleStartOrphanVM -TestRoot $TestRoot -Prefix @('test-')
            }
        }
        function Read-LeftoverRecord {
            Get-Content -Raw -LiteralPath (Join-Path $script:CycleDir 'leftover-vms.json') | ConvertFrom-Json -AsHashtable -DateKind String
        }
    }
    BeforeEach {
        $script:SavedCycleGlobal = Save-YurunaTestGlobal -Name '__YurunaCycleFolder'
        $script:SavedRuntimeDir = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $script:CycleDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:CycleDir
        Set-YurunaTestGlobal -Value @{ __YurunaCycleFolder = $script:CycleDir }
        # The admission record is read from the runtime directory, so every
        # case starts without one.
        $env:YURUNA_RUNTIME_DIR = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $env:YURUNA_RUNTIME_DIR
        $global:__leftoverVms = [System.Collections.Generic.List[string]]::new()
        $global:__leftoverSweeps = [System.Collections.Generic.List[object]]::new()
        $global:__leftoverEvents = [System.Collections.Generic.List[hashtable]]::new()
        Set-LeftoverDriverStub 'Get-VMName' { param([string[]]$Prefix) $null = $Prefix; $global:__leftoverVms.ToArray() }
        Set-LeftoverDriverStub 'Send-CycleEventSafely' { param([hashtable]$EventRecord) $global:__leftoverEvents.Add($EventRecord) }
    }
    AfterEach {
        foreach ($name in $script:LeftoverStubName) { Remove-Item -LiteralPath "Function:\$name" -ErrorAction SilentlyContinue }
        Remove-Variable -Name __leftoverVms, __leftoverSweeps, __leftoverEvents, __leftoverRaw, __leftoverStopWord, __leftoverListings, __leftoverFailingReads -Scope Global -ErrorAction SilentlyContinue
        Restore-YurunaTestEnvironment -Saved $script:SavedRuntimeDir
        Restore-YurunaTestGlobal -Saved $script:SavedCycleGlobal
    }

    It 'records a <Driver> VM in its hypervisor''s own words, then the sweep deletes it' -ForEach @(
        @{ Driver = 'Hyper-V'; Stub = 'Resolve-HyperVVM'; State = 'Running'; Uptime = 176400; Created = '2026-01-02T03:04:05Z'
            Body = { param($VMName) [pscustomobject]@{ Presence = 'present'; Cause = 'ok'; VM = [pscustomobject]@{
                        Name = $VMName; State = 'Running'; Uptime = [timespan]::FromHours(49)
                        CreationTime = [datetime]::new(2026, 1, 2, 3, 4, 5, [DateTimeKind]::Utc) } } } }
        @{ Driver = 'UTM'; Stub = 'Get-VMStateRecord'; State = 'suspended'; Uptime = $null; Created = $null
            Body = { param($VMName) [pscustomobject]@{ VMName = $VMName; State = 'stopped'; RawState = 'suspended'; Registration = 'Registered'; Reason = 'observed' } } }
        @{ Driver = 'KVM'; Stub = 'Get-KvmDomainState'; State = 'shut off'; Uptime = $null; Created = $null
            Body = { param($VMName) $null = $VMName; [pscustomobject]@{ State = 'stopped'; Raw = 'shut off'; Reason = 'observed' } } }
        @{ Driver = 'state-only'; Stub = 'Get-VMState'; State = 'stopped'; Uptime = $null; Created = $null
            Body = { param($VMName) $null = $VMName; 'stopped' } }
    ) {
        $global:__leftoverVms.Add('test-leftover-1')
        Set-LeftoverDriverStub $Stub $Body
        Invoke-LeftoverSweep

        $path = Join-Path $script:CycleDir 'leftover-vms.json'
        (Test-Path -LiteralPath $path) | Should -BeTrue -Because 'the record lands in the new cycle folder'
        $doc = Read-LeftoverRecord
        $doc.schema | Should -BeExactly 'yuruna.leftover-vms/v1'
        @($doc.prefixes) | Should -Be @('test-')
        $doc.vms.Count | Should -Be 1
        $doc.vms[0].name | Should -BeExactly 'test-leftover-1'
        $doc.vms[0].state | Should -BeExactly $State
        $doc.vms[0].uptimeSeconds | Should -Be $Uptime
        $doc.vms[0].createdUtc | Should -Be $Created
        $doc.vms[0].Contains('reason') | Should -BeFalse -Because 'a state that was read needs no reason'
        $doc.vms[0].stoppedByAdmission | Should -BeFalse -Because 'no admission of this process stopped it'
        $doc.vms[0].Contains('stateAtSweep') | Should -BeFalse

        $global:__leftoverEvents.Count | Should -Be 1
        $found = $global:__leftoverEvents[0]
        $found.event | Should -BeExactly 'leftover_vms_found'
        $found.leftoverVmCount | Should -Be 1
        $found.leftoverVms[0].state | Should -BeExactly $State
        @(Get-CycleEventSchemaViolation -Record $found).Count | Should -Be 0 -Because 'the event matches its declared field types'

        $global:__leftoverSweeps.Count | Should -Be 1 -Because 'recording never replaces the sweep'
        $global:__leftoverSweeps[0].RecordedFirst | Should -BeTrue -Because 'the record is written before anything is deleted'
        $global:__leftoverVms.Count | Should -Be 0 -Because 'the sweep still deletes the leftover VM'
    }

    It 'records unknown with the reason when a state read fails, and the sweep still deletes' {
        $global:__leftoverVms.Add('test-unreadable')
        $global:__leftoverVms.Add('test-readable')
        Set-LeftoverDriverStub 'Resolve-HyperVVM' {
            param($VMName)
            if ($VMName -eq 'test-unreadable') { throw 'fixture: the management service refused the read' }
            [pscustomobject]@{ Presence = 'present'; Cause = 'ok'; VM = [pscustomobject]@{ Name = $VMName; State = 'Saved'; Uptime = [timespan]::Zero; CreationTime = [datetime]::MinValue } }
        }
        Invoke-LeftoverSweep

        $doc = Read-LeftoverRecord
        $doc.vms.Count | Should -Be 2
        $doc.vms[0].state | Should -BeExactly 'unknown'
        $doc.vms[0].reason | Should -Match 'refused the read'
        $doc.vms[1].state | Should -BeExactly 'Saved'
        $doc.vms[1].uptimeSeconds | Should -Be 0
        $doc.vms[1].createdUtc | Should -BeNullOrEmpty -Because 'Hyper-V reports no creation time as its minimum value'
        $global:__leftoverEvents.Count | Should -Be 1
        $global:__leftoverEvents[0].leftoverVmCount | Should -Be 2
        $global:__leftoverSweeps.Count | Should -Be 1
        $global:__leftoverVms.Count | Should -Be 0
    }

    It 'records unknown with the read''s own reason when the hypervisor does not answer' {
        $global:__leftoverVms.Add('test-silent')
        Set-LeftoverDriverStub 'Get-KvmDomainState' { param($VMName) $null = $VMName; [pscustomobject]@{ State = 'unknown'; Raw = ''; Reason = 'timeout' } }
        Invoke-LeftoverSweep
        $doc = Read-LeftoverRecord
        $doc.vms[0].state | Should -BeExactly 'unknown'
        $doc.vms[0].reason | Should -BeExactly 'timeout'
        $global:__leftoverSweeps.Count | Should -Be 1
    }

    It 'records nothing when nothing is left over, and sweeps' {
        Invoke-LeftoverSweep
        (Test-Path -LiteralPath (Join-Path $script:CycleDir 'leftover-vms.json')) | Should -BeFalse
        $global:__leftoverEvents.Count | Should -Be 0
        $global:__leftoverSweeps.Count | Should -Be 1
    }

    # The record and the sweep each read the inventory, and only a failure of
    # the sweep's own read stops it, so a record that could not be taken has
    # to say so.
    It 'says its own inventory read failed when the sweep''s read then <Outcome>' -ForEach @(
        @{ Outcome = 'answers and deletes'; FailingReads = 1; Deleted = $true }
        @{ Outcome = 'fails too and deletes nothing'; FailingReads = 99; Deleted = $false }
    ) {
        $global:__leftoverVms.Add('test-leftover-1')
        $global:__leftoverListings = 0
        $global:__leftoverFailingReads = $FailingReads
        Set-LeftoverDriverStub 'Get-VMName' {
            param([string[]]$Prefix)
            $null = $Prefix
            $global:__leftoverListings++
            if ($global:__leftoverListings -le $global:__leftoverFailingReads) { throw 'fixture: the listing timed out' }
            $global:__leftoverVms.ToArray()
        }
        Invoke-LeftoverSweep

        $global:__leftoverListings | Should -Be 2 -Because 'the record and the sweep each read the inventory'
        (Test-Path -LiteralPath (Join-Path $script:CycleDir 'leftover-vms.json')) | Should -BeFalse
        $global:__leftoverEvents.Count | Should -Be 1
        $found = $global:__leftoverEvents[0]
        $found.leftoverVmCount | Should -Be 0
        @($found.leftoverVms).Count | Should -Be 0
        $found.reason | Should -Match '^inventory-unreadable: .*timed out'
        @(Get-CycleEventSchemaViolation -Record $found).Count | Should -Be 0
        $global:__leftoverSweeps.Count | Should -Be 1
        ($global:__leftoverVms.Count -eq 0) | Should -Be $Deleted
    }

    # An orchestration cycle opens its folder only later, in the same process;
    # the stream the event would otherwise fall back to is one nothing collects.
    It 'queues the record of a cycle with no folder yet for the stream of the cycle that opens next' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $logDir = Join-Path $root 'status/log'
        $null = New-Item -ItemType Directory -Path $logDir -Force
        $savedLogDir = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR'
        $savedLogGlobals = Save-YurunaTestGlobal -Name '__YurunaLogFile', '__YurunaCycleIdentity', '__YurunaCycleStartTimeUtc'
        $env:YURUNA_LOG_DIR = $logDir
        Set-YurunaTestGlobal -Value @{ __YurunaCycleFolder = $null }
        # The real queue and stream writers, not the stand-in event sink.
        Remove-Item -LiteralPath Function:\Send-CycleEventSafely -ErrorAction SilentlyContinue
        Import-Module (Join-Path $here 'Test.Log.psm1') -Force -Global -DisableNameChecking
        try {
            $global:__leftoverVms.Add('test-leftover-1')
            Set-LeftoverDriverStub 'Get-KvmDomainState' { param($VMName) $null = $VMName; [pscustomobject]@{ State = 'stopped'; Raw = 'shut off'; Reason = 'observed' } }
            Invoke-LeftoverSweep
            $global:__leftoverVms.Count | Should -Be 0 -Because 'the sweep still deletes the leftover VM'
            (Test-Path -LiteralPath (Join-Path $logDir 'cycle.events.ndjson')) | Should -BeFalse -Because 'nothing collects the log-root stream'
            $queue = Get-Content -Raw -LiteralPath (Join-Path $env:YURUNA_RUNTIME_DIR 'cycle-events.pending.json') | ConvertFrom-Json -AsHashtable -DateKind String
            @($queue.events).Count | Should -Be 1
            $queue.events[0].event | Should -BeExactly 'leftover_vms_found'
            $queue.events[0].leftoverVmCount | Should -Be 1

            $null = Start-LogFile -TestRoot $root -CycleStartTimeUtc '2026-01-02T03:05:00Z' -Hostname 'fixture-host' -CycleNumber 7 -Confirm:$false
            $opened = @(Get-ChildItem -LiteralPath $logDir -Directory -Filter '*.incomplete')
            $opened.Count | Should -Be 1
            (Test-Path -LiteralPath (Join-Path $opened[0].FullName 'leftover-vms.json')) | Should -BeFalse
            $stream = @(Get-Content -LiteralPath (Join-Path $opened[0].FullName 'cycle.events.ndjson') | ForEach-Object { $_ | ConvertFrom-Json -AsHashtable -DateKind String })
            @($stream | ForEach-Object { $_.event }) | Should -Be @('leftover_vms_found', 'cycle_start')
            $stream[0].cycleFolder | Should -BeExactly $stream[1].cycleFolder
            $stream[0].cycleStartTimeUtc | Should -BeExactly '2026-01-02T03:05:00Z'
            $stream[0].leftoverVms[0].state | Should -BeExactly 'shut off'
            @(Get-CycleEventSchemaViolation -Record $stream[0]).Count | Should -Be 0
        } finally {
            Remove-Module Test.Log -Force -ErrorAction SilentlyContinue
            Restore-YurunaTestGlobal -Saved $savedLogGlobals
            Restore-YurunaTestEnvironment -Saved $savedLogDir
        }
    }

    # Cycle-start admission force-stops every running guest before the sweep,
    # so by then a guest the hypervisor restored and ran reads as one that
    # never started. These run the two in the runner's order.
    Context 'after the cycle-start admission ran' {
        BeforeEach {
            $global:__leftoverRaw = @{}
            $global:__leftoverStopWord = ''
            Set-LeftoverDriverStub 'Get-VMState' { param($VMName) if ([string]$global:__leftoverRaw[$VMName] -in @('Running', 'started', 'running')) { 'running' } else { 'stopped' } }
            Set-LeftoverDriverStub 'Stop-YurunaVMForce' {
                [CmdletBinding(SupportsShouldProcess)]
                param([string]$VMName)
                if ($PSCmdlet.ShouldProcess($VMName, 'stop')) { $global:__leftoverRaw[$VMName] = $global:__leftoverStopWord }
            }
        }

        It 'records a <Driver> VM left <Before> as it was before admission ran' -ForEach @(
            @{ Driver = 'Hyper-V'; Reader = 'Resolve-HyperVVM'; Before = 'Running'; StopWord = 'Off'; Stopped = $true; Uptime = 176400; Created = '2026-01-02T03:04:05Z' }
            @{ Driver = 'Hyper-V'; Reader = 'Resolve-HyperVVM'; Before = 'Saved'; StopWord = 'Off'; Stopped = $false; Uptime = 0; Created = '2026-01-02T03:04:05Z' }
            @{ Driver = 'UTM'; Reader = 'Get-VMStateRecord'; Before = 'started'; StopWord = 'stopped'; Stopped = $true; Uptime = $null; Created = $null }
            @{ Driver = 'UTM'; Reader = 'Get-VMStateRecord'; Before = 'suspended'; StopWord = 'stopped'; Stopped = $false; Uptime = $null; Created = $null }
            @{ Driver = 'KVM'; Reader = 'Get-KvmDomainState'; Before = 'running'; StopWord = 'shut off'; Stopped = $true; Uptime = $null; Created = $null }
            @{ Driver = 'KVM'; Reader = 'Get-KvmDomainState'; Before = 'paused'; StopWord = 'shut off'; Stopped = $false; Uptime = $null; Created = $null }
        ) {
            $global:__leftoverVms.Add('test-aborted-1')
            $global:__leftoverRaw['test-aborted-1'] = $Before
            $global:__leftoverStopWord = $StopWord
            Set-LeftoverDriverStub $Reader $script:LeftoverReader[$Reader]
            $admission = Invoke-HostVMAdmission -HostPlatform 'host.fixture' -ProbeDelaySeconds 0 -RuntimeDir $env:YURUNA_RUNTIME_DIR 6>$null
            $admission.State | Should -Be 'clear'
            Invoke-LeftoverSweep

            $vm = (Read-LeftoverRecord).vms[0]
            $vm.state | Should -BeExactly $Before -Because 'the record keeps the state the cycle found, not the one admission left'
            $vm.uptimeSeconds | Should -Be $Uptime
            $vm.createdUtc | Should -Be $Created
            $vm.stoppedByAdmission | Should -Be $Stopped
            if ($Stopped) { $vm.stateAtSweep | Should -BeExactly $StopWord } else { $vm.Contains('stateAtSweep') | Should -BeFalse }
            $found = $global:__leftoverEvents[0]
            $found.leftoverVms[0].state | Should -BeExactly $Before
            $found.leftoverVms[0].stoppedByAdmission | Should -Be $Stopped
            @(Get-CycleEventSchemaViolation -Record $found).Count | Should -Be 0
            $global:__leftoverVms.Count | Should -Be 0 -Because 'the sweep still deletes the leftover VM'
        }

        It 'reads no admission record written before this process started' {
            $global:__leftoverVms.Add('test-aborted-1')
            $global:__leftoverRaw['test-aborted-1'] = 'Off'
            Set-LeftoverDriverStub 'Resolve-HyperVVM' $script:LeftoverReader['Resolve-HyperVVM']
            # An earlier runner process's record names the VM, but tells of an
            # earlier admission.
            [ordered]@{ schemaVersion = 1; state = 'clear'; reason = 'ok'; occupants = @()
                stoppedVms = @([ordered]@{ name = 'test-aborted-1'; state = 'Running'; uptimeSeconds = 60; createdUtc = $null })
                probes = 1; detail = ''; hostPlatform = 'host.fixture'; observedUtc = '2000-01-01T00:00:00.0000000Z' } |
                ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $env:YURUNA_RUNTIME_DIR 'vm-admission.json') -Encoding utf8
            Invoke-LeftoverSweep
            $vm = (Read-LeftoverRecord).vms[0]
            $vm.state | Should -BeExactly 'Off'
            $vm.stoppedByAdmission | Should -BeFalse
            $global:__leftoverVms.Count | Should -Be 0
        }
    }
}

# New-YurunaVM renders each guest seed in a child process, so the pool's pair of
# repositories reaches host.env only through the environment the cycle passes on.
Describe 'A pooled cycle hands its repositories to the guest seeds it renders' {
    BeforeAll {
        $text = Get-Content -Raw -LiteralPath (Join-Path $here 'Test.InnerRunner.psm1')
        $region = [regex]::Match($text, '(?ms)^[ \t]*# --- REGION: Pooled repos override\r?\n(.*?)^[ \t]*# --- REGION: Assigned-project access probe')
        if (-not $region.Success) { throw 'The pooled repos override region was not found.' }
        $script:PoolOverrideRegion = $region.Groups[1].Value
        function Invoke-PoolOverrideRegion {
            param([AllowNull()]$Manifest)
            InModuleScope Test.InnerRunner -Parameters @{ Region = $script:PoolOverrideRegion; Manifest = $Manifest } {
                param($Region, $Manifest)
                $null = $Manifest # Answered by the Read-YurunaPoolManifest stand-in below.
                function Read-YurunaPoolManifest { $Manifest }
                $Config = [ordered]@{ repositories = [ordered]@{ frameworkUrl = 'https://github.com/host/framework'; projectUrl = 'https://github.com/host/project' } }
                try {
                    . ([scriptblock]::Create($Region)) 6>$null
                    $Config
                } finally {
                    $script:PoolAssignedProjectUrl = $null
                    $script:PoolAssignedBy = $null
                }
            }
        }
    }
    BeforeEach { $script:SavedPoolEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_POOL_FRAMEWORK_URL', 'YURUNA_POOL_PROJECT_URL' }
    AfterEach { Restore-YurunaTestEnvironment -Saved $script:SavedPoolEnvironment }

    It 'publishes the pool''s framework and project URLs for the cycle' {
        $config = Invoke-PoolOverrideRegion -Manifest @{ poolID = 'fixture-pool'
            repositories = @{ frameworkUrl = 'https://github.com/pool/framework'; projectUrl = 'https://github.com/pool/project' } }
        $config.repositories.projectUrl | Should -BeExactly 'https://github.com/pool/project'
        $env:YURUNA_POOL_FRAMEWORK_URL | Should -BeExactly 'https://github.com/pool/framework'
        $env:YURUNA_POOL_PROJECT_URL | Should -BeExactly 'https://github.com/pool/project'
    }

    It 'leaves no pair behind for a cycle that is not pooled' {
        $env:YURUNA_POOL_FRAMEWORK_URL = 'https://github.com/stale/framework'
        $env:YURUNA_POOL_PROJECT_URL = 'https://github.com/stale/project'
        $config = Invoke-PoolOverrideRegion -Manifest $null
        $config.repositories.projectUrl | Should -BeExactly 'https://github.com/host/project'
        (Test-Path -LiteralPath 'Env:YURUNA_POOL_FRAMEWORK_URL') | Should -BeFalse
        (Test-Path -LiteralPath 'Env:YURUNA_POOL_PROJECT_URL') | Should -BeFalse
    }
}

Describe 'The framework is pulled at every cycle unless -NoGitPull says otherwise' {
    It 'pulls by default' {
        $plan = InModuleScope Test.InnerRunner { Get-InnerFrameworkPullPlan -NoGitPull $false -SourceHandoff $null }
        $plan.Pull | Should -BeTrue
        $plan.Warning | Should -BeExactly ''
    }
    It 'reports no skipped pull when the outer runner pulled and handed the selection over' {
        $plan = InModuleScope Test.InnerRunner { Get-InnerFrameworkPullPlan -NoGitPull $false -SourceHandoff @{ framework = @{ sha = 'a' * 40 } } }
        $plan.Pull | Should -BeFalse -Because 'a second moving-tip pull would run code the preflight did not describe'
        $plan.Warning | Should -BeExactly '' -Because 'the outer runner pulled at the start of this cycle'
    }
    It 'warns only when -NoGitPull left the cycle with no pull' {
        foreach ($handoff in @($null, @{ framework = @{ sha = 'a' * 40 } })) {
            $plan = InModuleScope Test.InnerRunner -Parameters @{ Handoff = $handoff } { param($Handoff) Get-InnerFrameworkPullPlan -NoGitPull $true -SourceHandoff $Handoff }
            $plan.Pull | Should -BeFalse
            $plan.Warning | Should -BeExactly 'Git pull was skipped (-NoGitPull).'
        }
    }
    It 'pulls and warns in the cycle only as the plan says' {
        $fileAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $here 'Test.InnerRunner.psm1'), [ref]$null, [ref]$null)
        $cycle = @($fileAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-RunnerInnerCycle' }, $true))[0]
        $cycle.Body.Extent.Text | Should -Not -Match 'Git pull was skipped' -Because 'the skipped-pull warning comes only from Get-InnerFrameworkPullPlan'
        $pull = @($cycle.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-GitPull' }, $true))
        $pull.Count | Should -Be 1
        $guard = $pull[0].Parent
        while ($guard -and $guard -isnot [System.Management.Automation.Language.IfStatementAst]) { $guard = $guard.Parent }
        while ($guard -and $guard.Clauses[0].Item1.Extent.Text -notmatch 'frameworkPull') {
            $guard = $guard.Parent
            while ($guard -and $guard -isnot [System.Management.Automation.Language.IfStatementAst]) { $guard = $guard.Parent }
        }
        $guard.Clauses[0].Item1.Extent.Text | Should -BeExactly '$frameworkPull.Pull'
    }
    It 'runs the runner with the pull on unless the operator passes -NoGitPull' {
        $runnerAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $here '../../../operate/Start-TestRunner.ps1'), [ref]$null, [ref]$null)
        $parameter = @($runnerAst.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'NoGitPull' })
        $parameter.Count | Should -Be 1
        $parameter[0].StaticType | Should -Be ([switch])
        $parameter[0].DefaultValue | Should -BeNullOrEmpty -Because 'the switch is off unless the operator passes it'
    }
}

AfterAll { Remove-YurunaTestTempDir $script:ConfigFileDir }
