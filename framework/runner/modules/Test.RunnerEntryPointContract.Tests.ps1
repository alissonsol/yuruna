<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42fff0b4-1eb3-4eba-8efc-bcdaf457e9b4
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test runner entry-point defaults module-set log-level host-network pester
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
    Pester coverage for what the runner's entry points share: one table of
    timing defaults, a module-set loader that refuses a missing module, the
    operator's -ConfigPath and -LogLevel reaching the processes the runner
    starts, and the cycle-start host-network gate, service-VM restore, External
    vSwitch repair and caching proxy gate as functions.
.DESCRIPTION
    The outer runner and the cycle worker each kept their own copy of
    the timing defaults and the two disagreed; the copy an operator was told
    to edit was not the one the cycle worker, which arms the watchdog,
    used. The module-set loader skipped a missing module with a warning. A
    child entry point resolved the in-tree config path instead of the one
    its parent was given, and the outer processes never applied -LogLevel to
    themselves. The cycle-start gates were inline preamble code no test could
    reach.
    Run: Invoke-Pester -Path framework/runner/modules/Test.RunnerEntryPointContract.Tests.ps1
#>

BeforeAll {
    $here = Split-Path -Parent $PSCommandPath
    $script:TestRoot = Split-Path -Parent $here
    Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
    $script:RepoRoot = Get-YurunaTestRepoRoot -SuiteDirectory $here
    Import-Module (Join-Path $here 'Test.Prelude.psm1') -Force -Global -DisableNameChecking
}

Describe 'Start-RunnerConsole launches the canonical runner' {
    It 'forwards arguments and the exit code while preserving the runner process identity' {
        $launcher = Join-Path $TestDrive 'Start-RunnerConsole.ps1'
        $runner = Join-Path $TestDrive 'Start-TestRunner.ps1'
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'operate/Start-RunnerConsole.ps1') -Destination $launcher -ErrorAction Stop
        Set-Content -LiteralPath $runner -Value @'
[CmdletBinding()]
param([string]$ConfigPath, [switch]$NoGitPull)
$commandLine = [Environment]::GetCommandLineArgs()
[ordered]@{
    Script = $commandLine[[Array]::IndexOf($commandLine, '-File') + 1]
    Interpreter = [Environment]::ProcessPath
    ConfigPath = $ConfigPath
    NoGitPull = [bool]$NoGitPull
} | ConvertTo-Json -Compress
exit 17
'@
        $config = Join-Path $TestDrive 'operator config.yml'
        $output = & ([Environment]::ProcessPath) -NoProfile -NonInteractive -File $launcher -ConfigPath $config -NoGitPull
        Assert-Equal -Expected 17 -Actual $LASTEXITCODE
        $result = $output | ConvertFrom-Json
        Assert-Equal -Expected $runner -Actual $result.Script
        Assert-Equal -Expected ([Environment]::ProcessPath) -Actual $result.Interpreter
        Assert-Equal -Expected $config -Actual $result.ConfigPath
        Assert-True $result.NoGitPull 'the runner receives the switch'
    }
}

Describe 'the runner timing defaults come from one table' {
    BeforeAll {
        Import-Module (Join-Path $here 'Test.OuterRunner.psm1') -Force -Global -DisableNameChecking
        $script:TunableKeys = @('FailurePauseMaxSeconds', 'OuterNetworkGateRetrySeconds', 'OuterNetworkGateRetryMaxSeconds',
            'OuterNetworkGateRecoveryPollSeconds', 'FailureCommitPollSeconds', 'OuterPullErrorSleepSeconds',
            'InnerSpawnErrorSleepSeconds', 'StepTimeoutSecondsDefault', 'PreambleTimeoutSecondsDefault',
            'MaxCycleSecondsDefault', 'WatchdogPollSeconds')
    }

    It 'names every key the loop requires, with the documented values' {
        $table = Get-RunnerTunableDefault
        Assert-Equal -Expected (($script:TunableKeys | Sort-Object) -join ',') -Actual ((@($table.Keys) | Sort-Object) -join ',')
        Assert-Equal -Expected 3600 -Actual $table.FailurePauseMaxSeconds
        Assert-Equal -Expected 2700 -Actual $table.StepTimeoutSecondsDefault
        Assert-Equal -Expected 600 -Actual $table.PreambleTimeoutSecondsDefault
        Assert-Equal -Expected 21600 -Actual $table.MaxCycleSecondsDefault
        Assert-Equal -Expected 30 -Actual $table.FailureCommitPollSeconds
    }

    It '<Script> builds its state from the table and assigns none of the values itself' -TestCases @(
        @{ Script = 'operate/Start-TestRunner.ps1' }
        @{ Script = 'framework/runner/modules/Invoke-CycleWorker.ps1' }
    ) {
        param([string]$Script)
        $ast = Get-YurunaTestFileAst -Path (Join-Path $script:RepoRoot $Script)
        Assert-True ((Get-YurunaTestCommandCallCount -Ast $ast -CommandName 'Get-RunnerTunableDefault') -ge 1) "$Script reads the table"
        $literal = @($ast.FindAll({ param($n)
            ($n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -cmatch '(StepTimeoutSecondsDefault|FailureCommitPollSeconds|WatchdogPollSeconds|PreambleTimeoutSecondsDefault|MaxCycleSecondsDefault|FailurePauseMaxSeconds)\b') -or
            ($n -is [System.Management.Automation.Language.HashtableAst] -and @($n.KeyValuePairs | Where-Object { $_.Item1.Extent.Text -cin $script:TunableKeys }).Count -gt 0)
        }, $true))
        Assert-Equal -Expected 0 -Actual $literal.Count -Because "a second copy of a default drifts: $(@($literal | ForEach-Object { $_.Extent.Text.Split("`n")[0] }) -join ' | ')"
    }

    It 'has the outer runner fall back to the table, never to a literal of its own' {
        $text = (Get-YurunaTestFileAst -Path (Join-Path $here 'Test.OuterRunner.psm1')).Extent.Text
        $fallbacks = [regex]::Matches($text, "ContainsKey\('(StepTimeoutSecondsDefault|PreambleTimeoutSecondsDefault|MaxCycleSecondsDefault)'\)\)\s*\{[^}]*\}\s*else\s*\{\s*([^}]*)\}")
        Assert-True ($fallbacks.Count -ge 4) 'every fallback was found'
        foreach ($m in $fallbacks) { Assert-Match -Pattern 'Get-RunnerTunableDefault' -Actual $m.Groups[2].Value -Because "fallback for $($m.Groups[1].Value)" }
    }
}

Describe 'the module-set loader refuses a missing module' {
    It 'names the missing module and imports nothing of the set' {
        $modules = Join-Path $TestDrive 'modules'
        $null = New-Item -ItemType Directory -Path $modules
        $probe = Join-Path $TestDrive 'imported.txt'
        $set = @('Test.HostContract.psm1', 'Test.YurunaDirectory.psm1', 'Test.Config.psm1', 'Test.StateFile.psm1', 'Test.OuterLog.psm1',
            'Test.SingleFlightLock.psm1', 'Test.CriticalRecord.psm1', 'Test.SingleInstance.psm1', 'Test.InnerSpawn.psm1',
            'Test.Recovery.psm1', 'Test.ServiceCensus.psm1', 'Test.ServiceGuest.psm1', 'Test.HostOperationJournal.psm1', 'Test.HostRepair.psm1')
        foreach ($name in $set) {
            if ($name -eq 'Test.ServiceGuest.psm1') { continue }
            Set-Content -LiteralPath (Join-Path $modules $name) -Value "Add-Content -LiteralPath '$probe' -Value '$name'"
        }
        # A child process, so a stub can never replace a real module in this session.
        $child = Join-Path $TestDrive 'load.ps1'
        Set-Content -LiteralPath $child -Value @"
`$PSStyle.OutputRendering = 'PlainText'
Import-Module '$(Join-Path $here 'Test.Prelude.psm1')' -Force
try { Initialize-YurunaEntryPointModuleSet -For Repair -ModulesDir '$modules'; 'no-throw' } catch { "threw: `$(`$_.Exception.Message)" }
"@
        $out = @(& ([Environment]::ProcessPath) -NoProfile -NonInteractive -File $child 2>&1) -join "`n"
        Assert-Match -Pattern '^threw: .*Test\.ServiceGuest\.psm1' -Actual $out -Because 'the refusal names the missing file'
        Assert-False (Test-Path -LiteralPath $probe) 'no module of the set was imported before the refusal'
    }
}

Describe 'the operator''s -ConfigPath and -LogLevel reach the processes the runner starts' {
    It 'resolves an inherited config path when none is passed, and a passed one wins' {
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_CONFIG_PATH', 'YURUNA_ROOT'
        try {
            $inherited = Join-Path $TestDrive 'operator-test.config.yml'
            $explicit = Join-Path $TestDrive 'explicit.config.yml'
            $env:YURUNA_CONFIG_PATH = $inherited
            Assert-Equal -Expected $inherited -Actual (Initialize-YurunaEntryPoint -ScriptRoot $script:TestRoot).ConfigPath
            Assert-Equal -Expected $explicit -Actual (Initialize-YurunaEntryPoint -ScriptRoot $script:TestRoot -ConfigPath $explicit).ConfigPath
            Remove-Item -LiteralPath Env:YURUNA_CONFIG_PATH
            $checkout = Split-Path -Parent (Split-Path -Parent $script:TestRoot)
            Assert-Equal -Expected (Join-Path $checkout 'config/current/test.config.yml') -Actual (Initialize-YurunaEntryPoint -ScriptRoot $script:TestRoot).ConfigPath
            Assert-Equal -Expected $checkout -Actual (& ([Environment]::ProcessPath) -NoProfile -Command '$env:YURUNA_ROOT')
        } finally { Restore-YurunaTestEnvironment -Saved $saved }
    }

    It 'publishes only a different configuration file from each production entry point' {
        $files = @('operate/Start-TestRunner.ps1', 'operate/Invoke-ProjectCycle.ps1', 'operate/Debug-TestSequence.ps1',
            'framework/runner/modules/Invoke-CycleWorker.ps1', 'framework/runner/modules/Invoke-InnerRunner.ps1',
            'framework/runner/modules/Test.WorkloadRuntime.psm1', 'framework/runner/modules/Test.HostUpdateStep.psm1')
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_CONFIG_PATH'
        $root = New-YurunaTestTempDir -Prefix 'runner-config-environment'
        try {
            $repo = Join-Path $root 'checkout'
            $configDir = Join-Path $repo 'config/current'
            $null = New-Item -ItemType Directory -Path $configDir -Force
            $aliasDir = Join-Path $root 'linked-config'
            $linkType = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
            $null = New-Item -ItemType $linkType -Path $aliasDir -Target $configDir
            $checkoutDefault = Join-Path $configDir 'test.config.yml'
            $external = Join-Path $root 'operator.config.yml'
            $cases = @(
                @{ Path = $checkoutDefault; Expected = $null }
                @{ Path = (Join-Path $repo 'operate/test.config.yml'); Expected = $null }
                @{ Path = (Join-Path $aliasDir 'test.config.yml'); Expected = $null }
                @{ Path = $external; Expected = $external }
            )
            $scriptHeader = @'
param([string]$RepoRoot, [string]$ConfigPath)
$paths = @{ RepoRoot = $RepoRoot; ConfigPath = $ConfigPath }
$Context = @{ RepoRoot = $RepoRoot }
$config = $ConfigPath
'@
            foreach ($file in $files) {
                $ast = Get-YurunaTestFileAst -Path (Join-Path $script:RepoRoot $file)
                $assignments = @($ast.FindAll({ param($node)
                    $node -is [Management.Automation.Language.AssignmentStatementAst] -and
                    $node.Left.Extent.Text -ceq '$env:YURUNA_CONFIG_PATH'
                }, $true))
                Assert-Equal -Expected 1 -Actual $assignments.Count -Because "$file publishes the selected configuration"
                $publish = [scriptblock]::Create($scriptHeader + "`n" + $assignments[0].Extent.Text)
                foreach ($case in $cases) {
                    $env:YURUNA_CONFIG_PATH = $external
                    & $publish -RepoRoot $repo -ConfigPath $case.Path
                    Assert-Equal -Expected $case.Expected -Actual ([Environment]::GetEnvironmentVariable('YURUNA_CONFIG_PATH')) `
                        -Because "$file publishes $($case.Path)"
                }
            }
        } finally {
            Restore-YurunaTestEnvironment -Saved $saved
            Remove-YurunaTestTempDir $root
        }
    }

    It '<Script> applies the level to itself before it captures the environment its children inherit' -TestCases @(
        @{ Script = 'operate/Start-TestRunner.ps1'; Snapshot = 'ForwardEnvSnapshot' }
        @{ Script = 'framework/runner/modules/Invoke-CycleWorker.ps1'; Snapshot = 'forwardEnvSnapshot' }
    ) {
        param([string]$Script, [string]$Snapshot)
        $ast = Get-YurunaTestFileAst -Path (Join-Path $script:RepoRoot $Script)
        $resolve = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Resolve-LogLevel' }, $true))
        Assert-Equal -Expected 1 -Actual $resolve.Count -Because "$Script resolves the level once"
        Assert-Match -Pattern '-CmdLineLevel' -Actual $resolve[0].Extent.Text
        Assert-Match -Pattern '-ConfigLevel' -Actual $resolve[0].Extent.Text
        $snapshotAt = $ast.Extent.Text.IndexOf("`$$Snapshot = @{}", [StringComparison]::OrdinalIgnoreCase)
        if ($snapshotAt -lt 0) { $snapshotAt = $ast.Extent.Text.IndexOf("`$script:$Snapshot = @{}", [StringComparison]::OrdinalIgnoreCase) }
        Assert-True ($snapshotAt -gt 0) 'the environment snapshot exists'
        Assert-True ($resolve[0].Extent.StartOffset -lt $snapshotAt) 'YURUNA_LOG_LEVEL is published before the snapshot'
    }

    It '<Worker> applies the level it inherited' -TestCases @(
        @{ Worker = 'modules/Invoke-CycleRequestWorker.ps1' }
        @{ Worker = 'modules/Invoke-HostDiagnosticWorker.ps1' }
        @{ Worker = 'modules/Invoke-PoolReplicationWorker.ps1' }
        @{ Worker = 'modules/Send-CycleEventBatch.ps1' }
        @{ Worker = 'modules/Start-HostAddressBeacon.ps1' }
        @{ Worker = 'modules/Invoke-RecoveryProbe.ps1' }
        @{ Worker = 'Invoke-GuestDiagnosticWorker.ps1' }
    ) {
        param([string]$Worker)
        $ast = Get-YurunaTestFileAst -Path (Join-Path $script:TestRoot $Worker)
        Assert-True ((Get-YurunaTestCommandCallCount -Ast $ast -CommandName 'Use-LogLevelFromEnv') -ge 1) "$Worker calls Use-LogLevelFromEnv"
    }

    It 'publishes the level a resolve picked for the children of the process' {
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_LOG_LEVEL'
        $savedVerbose = $global:VerbosePreference
        try {
            Import-Module (Join-Path $here 'Test.LogLevel.psm1') -Force -Global
            $null = Resolve-LogLevel -CmdLineLevel '' -ConfigLevel 'Verbose'
            Assert-Equal -Expected 'Verbose' -Actual $env:YURUNA_LOG_LEVEL
            $null = Resolve-LogLevel -CmdLineLevel 'Warning' -ConfigLevel 'Verbose'
            Assert-Equal -Expected 'Warning' -Actual $env:YURUNA_LOG_LEVEL -Because '-LogLevel wins over the config'
        } finally {
            Restore-YurunaTestEnvironment -Saved $saved
            $global:VerbosePreference = $savedVerbose
        }
    }
}

Describe 'the cycle-start host-network gate' {
    BeforeAll {
        Initialize-YurunaEntryPointModuleSet -For Inner -ModulesDir $here
        $script:Runtime = Join-Path $TestDrive 'runtime'
    }
    BeforeEach {
        if (Test-Path -LiteralPath $script:Runtime) { Remove-Item -LiteralPath $script:Runtime -Recurse -Force }
        $null = New-Item -ItemType Directory -Path $script:Runtime
        $script:Health = [pscustomobject]@{ Healthy = $true; Degraded = $false; Path = 'external'; Reason = 'fine'; Verdicts = @() }
        Mock -ModuleName Test.InnerRunner Get-HostGuestNetworkHealth { $script:Health }
        Mock -ModuleName Test.InnerRunner Write-HostRegistrationRecord { }
        Mock -ModuleName Test.InnerRunner Test-YurunaRunnerSpawnAllowed { $true }
        Mock -ModuleName Test.InnerRunner Get-PwshApplicationPath { 'pwsh' }
        Mock -ModuleName Test.InnerRunner Invoke-BoundedNativeCommand { @{ TimedOut = $false; ExitCode = 0; StdOut = 'swept'; StdErr = '' } }
        Mock -ModuleName Test.InnerRunner Get-BoundedNativeOutputLine { 'swept one VM' }
        function script:Invoke-Gate { Invoke-CycleHostNetworkGate -HostPlatform 'host.windows.hyper-v' -RuntimeDir $script:Runtime -TestRoot $script:TestRoot -RepoRoot (Split-Path -Parent (Split-Path -Parent $script:TestRoot)) 3>$null 6>$null }
    }

    It 'passes a healthy host and forgets an earlier loss' {
        Set-Content -LiteralPath (Join-Path $script:Runtime 'runner.hostNetwork.json') -Value '{"consecutiveTotalLoss": 2}'
        $gate = Invoke-Gate
        Assert-True $gate.Ok 'a healthy host runs'
        Assert-False (Test-Path -LiteralPath $gate.StateFile) 'the loss streak is cleared'
    }

    It 'refuses only on the third lost cycle, and sweeps once per loss' {
        $script:Health = [pscustomobject]@{ Healthy = $false; Degraded = $false; Path = 'none'; Reason = 'no uplink'; Verdicts = @() }
        $first = Invoke-Gate
        $second = Invoke-Gate
        Assert-True ($first.Ok -and $second.Ok) 'a transient loss does not darken the host'
        Assert-Equal -Expected 2 -Actual $second.Streak
        $third = Invoke-Gate
        Assert-False $third.Ok 'the third consecutive loss refuses the cycle'
        Assert-Equal -Expected 'swept one VM' -Actual ($third.SweepOutput -join '|') -Because 'the caller prints the sweep output'
        $record = Get-Content -Raw -LiteralPath $third.StateFile | ConvertFrom-Json
        Assert-True ([string]$record.sweptUtc) 'the sweep is remembered for this loss'
        $fourth = Invoke-Gate
        Assert-False $fourth.Ok 'still refused'
        Should -Invoke -ModuleName Test.InnerRunner Invoke-BoundedNativeCommand -Times 1 -Exactly
    }

    It 'keeps a degraded host''s banner and counts the same condition across cycles' {
        $script:Health = [pscustomobject]@{ Healthy = $true; Degraded = $true; Path = 'default-switch'; Reason = 'bridge lost'
            Verdicts = @([pscustomobject]@{ Switch = 'External A'; Verdict = 'uplink-down' }) }
        $first = Invoke-Gate
        $second = Invoke-Gate
        Assert-True ($first.Ok -and $second.Ok) 'a degraded host still runs'
        $record = Get-Content -Raw -LiteralPath $second.RecordFile | ConvertFrom-Json
        Assert-Equal -Expected 2 -Actual ([int]$record.consecutiveCycles)
        Assert-Match -Pattern 'External A' -Actual (Get-Content -Raw -LiteralPath $second.BannerFile)
        Should -Invoke -ModuleName Test.InnerRunner Write-HostRegistrationRecord -Times 1 -Exactly -Because 'only the appearance is a transition'
    }

    It 'clears the banner when a probe that ran finds the host whole, and not on no opinion' {
        $script:Health = [pscustomobject]@{ Healthy = $true; Degraded = $true; Path = 'default-switch'; Reason = 'bridge lost'
            Verdicts = @([pscustomobject]@{ Switch = 'External A'; Verdict = 'uplink-down' }) }
        $degraded = Invoke-Gate
        $script:Health = [pscustomobject]@{ Healthy = $true; Degraded = $false; Path = 'unknown'; Reason = 'no probe'; Verdicts = @() }
        $null = Invoke-Gate
        Assert-True (Test-Path -LiteralPath $degraded.RecordFile) 'no opinion keeps the finding'
        $script:Health = [pscustomobject]@{ Healthy = $true; Degraded = $false; Path = 'external'; Reason = 'fine'; Verdicts = @() }
        $null = Invoke-Gate
        Assert-False (Test-Path -LiteralPath $degraded.RecordFile) 'a whole host clears the record'
        Assert-False (Test-Path -LiteralPath $degraded.BannerFile) 'and the banner'
    }
}

Describe 'the cycle-start service-VM restore' {
    BeforeAll {
        Initialize-YurunaEntryPointModuleSet -For Inner -ModulesDir $here
        Import-Module (Join-Path $here 'Test.HostRepairTrigger.psm1') -Global -DisableNameChecking
        $script:Runtime = Join-Path $TestDrive 'restore-runtime'
        $null = New-Item -ItemType Directory -Force -Path $script:Runtime
    }
    BeforeEach {
        $script:SavedGeneration = Save-YurunaTestEnvironment -Name 'YURUNA_CYCLE_GENERATION'
        $script:Keys = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName Test.InnerRunner Format-YurunaOperatorMessage { $script:Keys.Add($Key); $Key }
        Mock -ModuleName Test.InnerRunner Write-YurunaServiceVMRestoreReport { }
        Mock -ModuleName Test.InnerRunner Write-HostRepairAutoEvidence { }
    }
    AfterEach { Restore-YurunaTestEnvironment -Saved $script:SavedGeneration }

    It 'reports what the restore returned and leaves the evidence tagged with this cycle''s generation' {
        $env:YURUNA_CYCLE_GENERATION = '7'
        Mock -ModuleName Test.InnerRunner Restore-YurunaServiceVM { @([pscustomobject]@{ Key = 'stash'; Outcome = 'started' }) }
        $restore = Invoke-CycleServiceVMRestore -HostPlatform 'host.ubuntu.kvm' -RuntimeDir $script:Runtime 3>$null
        Assert-True $restore.Attempted 'the restore ran'
        Assert-Equal -Expected 'stash' -Actual $restore.Results[0].Key
        Should -Invoke -ModuleName Test.InnerRunner Write-YurunaServiceVMRestoreReport -Times 1 -Exactly -ParameterFilter { $Result[0].Key -eq 'stash' }
        Should -Invoke -ModuleName Test.InnerRunner Write-HostRepairAutoEvidence -Times 1 -Exactly -ParameterFilter {
            $Generation -eq '7' -and $Phase -eq 'service-vm-restore' -and $RuntimeDir -eq $script:Runtime -and $ServiceRestoreResult[0].Key -eq 'stash' }
        Assert-True $restore.EvidenceWritten 'the evidence was written'
    }

    It 'never stops the cycle when the restore throws, and still leaves empty evidence' {
        $env:YURUNA_CYCLE_GENERATION = '8'
        Mock -ModuleName Test.InnerRunner Restore-YurunaServiceVM { throw 'hypervisor busy' }
        $restore = Invoke-CycleServiceVMRestore -HostPlatform 'host.ubuntu.kvm' -RuntimeDir $script:Runtime 3>$null
        Assert-Equal -Expected 0 -Actual @($restore.Results).Count
        Assert-True ($script:Keys -contains 'runner.operator_96a9c1c4155d58e1') 'the failure is warned'
        Should -Invoke -ModuleName Test.InnerRunner Write-HostRepairAutoEvidence -Times 1 -Exactly -ParameterFilter { @($ServiceRestoreResult).Count -eq 0 }
    }

    It 'writes no evidence without a generation from the outer runner' {
        $env:YURUNA_CYCLE_GENERATION = ''
        Mock -ModuleName Test.InnerRunner Restore-YurunaServiceVM { @() }
        $restore = Invoke-CycleServiceVMRestore -HostPlatform 'host.ubuntu.kvm' -RuntimeDir $script:Runtime 3>$null
        Assert-False $restore.EvidenceWritten 'no generation, no evidence'
        Should -Invoke -ModuleName Test.InnerRunner Write-HostRepairAutoEvidence -Times 0 -Exactly
    }

    It 'keeps the evidence failure from reaching the cycle' {
        $env:YURUNA_CYCLE_GENERATION = '9'
        Mock -ModuleName Test.InnerRunner Restore-YurunaServiceVM { @() }
        Mock -ModuleName Test.InnerRunner Write-HostRepairAutoEvidence { throw 'sidecar unwritable' }
        $restore = Invoke-CycleServiceVMRestore -HostPlatform 'host.ubuntu.kvm' -RuntimeDir $script:Runtime 3>$null
        Assert-False $restore.EvidenceWritten 'the write failed'
        Assert-True ($script:Keys -contains 'runner.host_repair_trigger_call_failed') 'the failure is warned'
    }
}

Describe 'the cycle-start Hyper-V external switch repair' {
    BeforeAll {
        Initialize-YurunaEntryPointModuleSet -For Inner -ModulesDir $here
        # Only the Hyper-V driver defines the repair; a stand-in lets it be mocked here.
        function global:Repair-YurunaExternalSwitch {
            [CmdletBinding(SupportsShouldProcess)]
            [OutputType([bool])]
            param()
            if ($PSCmdlet.ShouldProcess('Hyper-V external switch', 'Repair')) { return $false }
            return $false
        }
    }
    AfterAll { Remove-Item -LiteralPath Function:\Repair-YurunaExternalSwitch -ErrorAction SilentlyContinue }
    BeforeEach {
        $script:Net = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:Net
        $script:Files = @{
            StateFile = Join-Path $script:Net 'runner.hostNetwork.json'
            BannerFile = Join-Path $script:Net 'host-network.txt'
            RecordFile = Join-Path $script:Net 'host-network.json'
        }
        foreach ($path in $script:Files.Values) { Set-Content -LiteralPath $path -Value '{}' }
        Mock -ModuleName Test.InnerRunner Format-YurunaOperatorMessage { $Key }
        Mock -ModuleName Test.InnerRunner Write-HostRegistrationRecord { }
        $script:Health = [pscustomobject]@{ Healthy = $true; Degraded = $false; Path = 'external' }
        Mock -ModuleName Test.InnerRunner Get-HostGuestNetworkHealth { $script:Health }
        function script:Invoke-Repair { $f = $script:Files; Invoke-CycleExternalSwitchRepair -HostPlatform 'host.windows.hyper-v' -RepoRoot $TestDrive @f 3>$null 6>$null }
    }

    It 'clears the degraded pair and the loss streak once a repaired switch probes whole' {
        Mock -ModuleName Test.InnerRunner Repair-YurunaExternalSwitch { $true }
        $repair = Invoke-Repair
        Assert-True ($repair.Repaired -and $repair.Cleared) 'repaired and cleared'
        foreach ($path in $script:Files.Values) { Assert-False (Test-Path -LiteralPath $path) "$path is cleared" }
        Should -Invoke -ModuleName Test.InnerRunner Write-HostRegistrationRecord -Times 1 -Exactly
    }

    It 'only ever clears: a repaired switch that still probes degraded keeps the gate''s record' {
        Mock -ModuleName Test.InnerRunner Repair-YurunaExternalSwitch { $true }
        $script:Health = [pscustomobject]@{ Healthy = $true; Degraded = $true; Path = 'default-switch' }
        $repair = Invoke-Repair
        Assert-False $repair.Cleared 'nothing cleared'
        foreach ($path in $script:Files.Values) { Assert-True (Test-Path -LiteralPath $path) "$path is kept" }
    }

    It 'does not probe again when the repair did nothing or threw' {
        Mock -ModuleName Test.InnerRunner Repair-YurunaExternalSwitch { $false }
        $declined = Invoke-Repair
        Mock -ModuleName Test.InnerRunner Repair-YurunaExternalSwitch { throw 'rebind failed' }
        $threw = Invoke-Repair
        Assert-True ($declined.Attempted -and $threw.Attempted) 'both attempted'
        Assert-False ($declined.Repaired -or $threw.Repaired) 'neither repaired'
        Should -Invoke -ModuleName Test.InnerRunner Get-HostGuestNetworkHealth -Times 0 -Exactly
        foreach ($path in $script:Files.Values) { Assert-True (Test-Path -LiteralPath $path) "$path is kept" }
    }

    It 'pays no second probe on a host that had no degraded record' {
        Mock -ModuleName Test.InnerRunner Repair-YurunaExternalSwitch { $true }
        Remove-Item -LiteralPath $script:Files.RecordFile
        $null = Invoke-Repair
        Should -Invoke -ModuleName Test.InnerRunner Get-HostGuestNetworkHealth -Times 0 -Exactly
    }
}

Describe 'the cycle-start caching-proxy gate' {
    BeforeAll {
        Initialize-YurunaEntryPointModuleSet -For Inner -ModulesDir $here
        Import-Module (Join-Path $here 'Test.CachingProxy.psm1') -Global -DisableNameChecking
        $script:Runtime = Join-Path $TestDrive 'proxy-runtime'
        $null = New-Item -ItemType Directory -Force -Path $script:Runtime
    }
    BeforeEach {
        $script:SavedProxyIP = Save-YurunaTestEnvironment -Name 'YURUNA_CACHING_PROXY_SERVICE_IP'
        $env:YURUNA_CACHING_PROXY_SERVICE_IP = ''
        Mock -ModuleName Test.InnerRunner Format-YurunaOperatorMessage { $Key }
        Mock -ModuleName Test.InnerRunner Enter-CachingProxyLock { @{ Acquired = $true; PidPath = 'held' } }
        Mock -ModuleName Test.InnerRunner Exit-CachingProxyLock { $true }
        Mock -ModuleName Test.InnerRunner Resolve-CachingProxyUrl { 'http://192.0.2.50:3128' }
        Mock -ModuleName Test.InnerRunner Get-CacheVMIP { '192.0.2.50' }
        Mock -ModuleName Test.InnerRunner Test-CacheVMOnExternalNetwork { $false }
        Mock -ModuleName Test.InnerRunner Test-HostOwnIPAddress { $false }
        Mock -ModuleName Test.InnerRunner Get-HostOwnIPVerdict { 'nonlocal' }
        Mock -ModuleName Test.InnerRunner Get-BestHostIP { '192.0.2.10' }
        Mock -ModuleName Test.InnerRunner Add-PortForwarding { $true }
        Mock -ModuleName Test.InnerRunner Remove-PortForwarding { $true }
        function script:Invoke-ProxyGate { param($Config = @{}) Invoke-CycleCachingProxyGate -Config $Config -RuntimeDir $script:Runtime 3>$null 6>$null }
    }
    AfterEach { Restore-YurunaTestEnvironment -Saved $script:SavedProxyIP }

    It 'forwards the exposed ports to a NAT''d local cache under the caching-proxy-service owner' {
        $gate = Invoke-ProxyGate
        Assert-Equal -Expected 'http://192.0.2.50:3128' -Actual $gate.CachingProxyUrl
        Should -Invoke -ModuleName Test.InnerRunner Add-PortForwarding -Times 1 -Exactly -ParameterFilter {
            $Owner -eq 'caching-proxy-service' -and $VMIP -eq '192.0.2.50' -and $PortRemap[8022] -eq 22 -and @($Port) -contains 3000 }
        Should -Invoke -ModuleName Test.InnerRunner Remove-PortForwarding -Times 0 -Exactly
        Assert-True ($gate.Output -contains 'runner.operator_39426f6aa7b04537') 'the proxy is reported detected'
        Should -Invoke -ModuleName Test.InnerRunner Exit-CachingProxyLock -Times 1 -Exactly
    }

    It 'detects a bridged Syzygy cache by its recorded guest name' {
        Mock -ModuleName Test.CachingProxy Get-YurunaServiceIntent { [pscustomobject]@{ VMName = 'yuruna-caching-proxy-42' } }
        Mock -ModuleName Test.InnerRunner Test-CacheVMOnExternalNetwork { $VMName -eq 'yuruna-caching-proxy-42' }
        $null = Invoke-ProxyGate
        Should -Invoke -ModuleName Test.InnerRunner Remove-PortForwarding -Times 1 -Exactly -ParameterFilter { $Owner -eq 'caching-proxy-service' }
        Should -Invoke -ModuleName Test.InnerRunner Add-PortForwarding -Times 0 -Exactly
    }

    It 'removes the forwarders for a positively external endpoint and forwards nothing' {
        $env:YURUNA_CACHING_PROXY_SERVICE_IP = '192.0.2.50'
        Mock -ModuleName Test.InnerRunner Resolve-CachingProxyEndpoint { [pscustomobject]@{ Lines = @('probe line'); EffectiveIP = '192.0.2.50' } }
        $gate = Invoke-ProxyGate
        Should -Invoke -ModuleName Test.InnerRunner Remove-PortForwarding -Times 1 -Exactly -ParameterFilter { $Owner -eq 'caching-proxy-service' }
        Should -Invoke -ModuleName Test.InnerRunner Add-PortForwarding -Times 0 -Exactly
        Assert-Equal -Expected 'probe line' -Actual $gate.Output[0] -Because 'the resolver''s lines come first'
    }

    It 'treats an "external" endpoint this host may own as local and keeps its forwarders' {
        $env:YURUNA_CACHING_PROXY_SERVICE_IP = '192.0.2.50'
        Mock -ModuleName Test.InnerRunner Resolve-CachingProxyEndpoint { [pscustomobject]@{ Lines = @(); EffectiveIP = '192.0.2.50' } }
        Mock -ModuleName Test.InnerRunner Get-HostOwnIPVerdict { 'unknown' }
        $gate = Invoke-ProxyGate
        Assert-True ($gate.Output -contains 'runner.operator_76d8c741d7d223ad') 'the self-ownership is reported'
        Should -Invoke -ModuleName Test.InnerRunner Add-PortForwarding -Times 1 -Exactly
        Should -Invoke -ModuleName Test.InnerRunner Remove-PortForwarding -Times 0 -Exactly
    }

    It 'publishes the effective endpoint a reachable config address resolves to' {
        Mock -ModuleName Test.InnerRunner Resolve-CachingProxyEndpoint { [pscustomobject]@{ Lines = @(); EffectiveIP = '192.0.2.77' } }
        $null = Invoke-ProxyGate -Config @{ vmStart = @{ cachingProxyIPAddress = ' 192.0.2.77 ' } }
        Should -Invoke -ModuleName Test.InnerRunner Resolve-CachingProxyEndpoint -Times 1 -Exactly -ParameterFilter { $ConfigIP -eq '192.0.2.77' -and $EnvIP -eq '' }
        Assert-Equal -Expected '192.0.2.77' -Actual $env:YURUNA_CACHING_PROXY_SERVICE_IP
    }

    It 'keeps the serving port map when the target resolves to this host''s own address' {
        Mock -ModuleName Test.InnerRunner Test-HostOwnIPAddress { $true }
        $gate = Invoke-ProxyGate
        Should -Invoke -ModuleName Test.InnerRunner Add-PortForwarding -Times 0 -Exactly
        Should -Invoke -ModuleName Test.InnerRunner Remove-PortForwarding -Times 0 -Exactly
        Assert-True ($gate.Output -contains 'runner.operator_39426f6aa7b04537') 'still reported detected'
    }

    It 'leaves the port maps alone while a bring-up holds the port-map lock' {
        Mock -ModuleName Test.InnerRunner Enter-CachingProxyLock { @{ Acquired = $false; PidPath = $null } }
        $gate = Invoke-ProxyGate
        Assert-Equal -Expected @('runner.operator_f5d13a74fd026605') -Actual @($gate.Output)
        Should -Invoke -ModuleName Test.InnerRunner Add-PortForwarding -Times 0 -Exactly
        Should -Invoke -ModuleName Test.InnerRunner Remove-PortForwarding -Times 0 -Exactly
        Should -Invoke -ModuleName Test.InnerRunner Exit-CachingProxyLock -Times 0 -Exactly
    }

    It 'keeps this host''s forwarders on a missed probe when the operator''s endpoint may be this host' {
        $env:YURUNA_CACHING_PROXY_SERVICE_IP = '192.0.2.10'
        Mock -ModuleName Test.InnerRunner Resolve-CachingProxyEndpoint { [pscustomobject]@{ Lines = @(); EffectiveIP = '192.0.2.10' } }
        Mock -ModuleName Test.InnerRunner Resolve-CachingProxyUrl { $null }
        Mock -ModuleName Test.InnerRunner Get-HostOwnIPVerdict { 'local' }
        $gate = Invoke-ProxyGate
        Assert-True ($gate.Output -contains 'runner.operator_32de3de6b68e1ac1') 'the kept forwarders are reported'
        Should -Invoke -ModuleName Test.InnerRunner Remove-PortForwarding -Times 0 -Exactly
    }

    It 'removes the forwarders on a missed probe with no endpoint that could be this host' {
        Mock -ModuleName Test.InnerRunner Resolve-CachingProxyUrl { $null }
        $gate = Invoke-ProxyGate
        Assert-True ($gate.Output -contains 'runner.operator_fe40f9dec8593d1a') 'the missing proxy is reported'
        Should -Invoke -ModuleName Test.InnerRunner Remove-PortForwarding -Times 1 -Exactly
        Assert-Equal -Expected '' -Actual ([string]$gate.CachingProxyUrl)
    }

    It 'releases the port-map lock when the port map throws' {
        Mock -ModuleName Test.InnerRunner Add-PortForwarding { throw 'netsh failed' }
        { Invoke-ProxyGate } | Should -Throw -ExpectedMessage '*netsh failed*'
        Should -Invoke -ModuleName Test.InnerRunner Exit-CachingProxyLock -Times 1 -Exactly
    }
}

Describe 'the inner runner calls the cycle-start gates instead of carrying them inline' {
    It 'leaves no port map, restore or switch repair call in the entry script' {
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $here 'Invoke-InnerRunner.ps1'), [ref]$null, [ref]$null)
        $names = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        foreach ($inline in 'Add-PortForwarding', 'Remove-PortForwarding', 'Restore-YurunaServiceVM', 'Repair-YurunaExternalSwitch', 'Enter-CachingProxyLock') {
            Assert-False ($names -contains $inline) "$inline belongs to a cycle-start gate function"
        }
        foreach ($gate in 'Invoke-CycleServiceVMRestore', 'Invoke-CycleExternalSwitchRepair', 'Invoke-CycleCachingProxyGate') {
            Assert-True ($names -contains $gate) "the entry script calls $gate"
        }
    }
}
