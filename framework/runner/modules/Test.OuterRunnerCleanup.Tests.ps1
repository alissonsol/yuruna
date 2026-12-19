<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42a641ab-18b0-4d5b-a99c-e837d2b17ef8
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test runner outer watchdog notifier pester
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
    Guards on the outer runner's two cleanup paths: the watchdog job is stopped from
    a finally (so it never leaks), and a wedged pool-notifier thread job is leaked
    and reaped best-effort rather than blocked on.
.DESCRIPTION
    Structural (AST, so a comment cannot satisfy a guard): Stop-Watchdog is invoked
    exactly once and that invocation sits inside a finally block, so any throw
    between arming the watchdog and the inner spawn still stops it; Stop-Job is not
    invoked at all (a Stop-Job/Remove-Job -Force on a CIFS-wedged job can itself
    block, the stall the 120s cap exists to prevent); and the reap is delegated to
    Clear-TerminalNotifierJob.

    Behavioral: Clear-TerminalNotifierJob removes only terminal (Completed/Failed/
    Stopped) jobs from $State.LeakedNotifierJobs and keeps a still-Running one
    (removing a terminal job never blocks; a -Force removal of a running/wedged job
    would), and is a no-op when nothing was ever leaked. Exercised with real thread
    jobs so .State and Remove-Job behave as in production.

    The throw-free Should assertions run under Pester 6.x.
#>

BeforeAll {
$here    = Split-Path -Parent $PSCommandPath
$modPath = Join-Path $here 'Test.OuterRunner.psm1'
Import-Module (Join-Path $here 'Test.Assert.psm1') -Force -Global -DisableNameChecking
Import-Module $modPath -Force

# --- REGION: https://yuruna.link/42d69dfa-0015
function Get-ModuleAst {
    return Get-YurunaTestFileAst -Path $modPath
}

# Count of command invocations of $Name (CommandAst only -- a definition or an
# Export-ModuleMember bareword is not a CommandAst with this name).
function Get-CommandInvokeCount {
    param($Ast, [string]$Name)
    return (Get-YurunaTestCommandCallCount -Ast $Ast -CommandName $Name)
}

# True when some try/finally has $Name invoked inside its finally block.
function Test-CommandInFinally {
    param($Ast, [string]$Name)
    $wanted = $Name
    @($Ast.FindAll({ param($n)
        $n -is [System.Management.Automation.Language.TryStatementAst]
    }, $true) | Where-Object {
        $_.Finally -and @($_.Finally.FindAll({ param($x)
            $x -is [System.Management.Automation.Language.CommandAst] -and $x.GetCommandName() -eq $wanted
        }, $true)).Count -ge 1
    }).Count -ge 1
}

# True when an if-statement whose condition references $VarName contains a
# `continue` in its body -- pins the post-finally `if ($innerSpawnFailed){ continue }`.
# The cycle body is its own function now (it runs in a cycle worker), so the
# "skip the rest of this cycle" exit is a return rather than a loop continue.
# Accept either, so the invariant is asserted rather than the shape that expressed it.
function Test-ContinueGuardedByVar {
    param($Ast, [string]$VarName)
    $wanted = $VarName
    @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] }, $true) | Where-Object {
        ($_.Clauses[0].Item1.Extent.Text -match $wanted) -and
        @($_.Clauses[0].Item2.FindAll({ param($x)
            $x -is [System.Management.Automation.Language.ContinueStatementAst] -or
            $x -is [System.Management.Automation.Language.ReturnStatementAst]
        }, $true)).Count -ge 1
    }).Count -ge 1
}

# Count of assignments with an exact LHS and RHS text (AST nodes; comment-proof).
function Get-ExactAssignmentCount {
    param($Ast, [string]$Lhs, [string]$Rhs)
    $wl = $Lhs; $wr = $Rhs
    @($Ast.FindAll({ param($n)
        $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $n.Left.Extent.Text -eq $wl -and $n.Right.Extent.Text -eq $wr
    }, $true)).Count
}

# True when the LeakedNotifierJobs lazy-init (assign a new List[object]) exists and
# precedes the .Add($njob) append, so the first leak cannot NRE on a null list.
function Test-LazyInitPrecedesAdd {
    param($Ast)
    $init = @($Ast.FindAll({ param($n)
        $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $n.Left.Extent.Text -eq '$State.LeakedNotifierJobs' -and
        $n.Right.Extent.Text -match 'List\[object\]'
    }, $true))
    $add = @($Ast.FindAll({ param($n)
        $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
        $n.Member.Extent.Text -eq 'Add' -and $n.Expression.Extent.Text -eq '$State.LeakedNotifierJobs'
    }, $true))
    ($init.Count -ge 1) -and ($add.Count -ge 1) -and ($init[0].Extent.StartOffset -lt $add[0].Extent.StartOffset)
}

}

Describe 'Outer runner stops the watchdog from a finally' {
    It 'invokes Stop-Watchdog exactly once' {
        (Get-CommandInvokeCount -Ast (Get-ModuleAst) -Name 'Stop-Watchdog') | Should -Be 1
    }
    It 'places that Stop-Watchdog inside a finally block so a throw between arm and spawn still stops it' {
        (Test-CommandInFinally -Ast (Get-ModuleAst) -Name 'Stop-Watchdog') | Should -Be $true
    }
    It 'initializes the inner-spawn-failure flag to $false exactly once before the guarded spawn' {
        # Guards the retry gate: initializing it to $true would make every cycle
        # continue immediately -- an infinite no-op loop that stops nothing.
        (Get-ExactAssignmentCount -Ast (Get-ModuleAst) -Lhs '$innerSpawnFailed' -Rhs '$false') | Should -Be 1
    }
    It 'gates the retry continue on the inner-spawn-failure flag so a failed spawn skips the rest of the cycle' {
        (Test-ContinueGuardedByVar -Ast (Get-ModuleAst) -VarName 'innerSpawnFailed') | Should -Be $true
    }
}

Describe 'Outer runner leaks a wedged notifier job instead of blocking on Stop-Job' {
    It 'does not invoke Stop-Job (which can itself block on a wedged CIFS syscall)' {
        (Get-CommandInvokeCount -Ast (Get-ModuleAst) -Name 'Stop-Job') | Should -Be 0
    }
    It 'delegates the reap to Clear-TerminalNotifierJob' {
        (Get-CommandInvokeCount -Ast (Get-ModuleAst) -Name 'Clear-TerminalNotifierJob') | Should -BeGreaterOrEqual 1
    }
    It 'lazily initializes the leak list before appending, so the first leak cannot NRE on a null list' {
        (Test-LazyInitPrecedesAdd -Ast (Get-ModuleAst)) | Should -Be $true
    }
}

Describe 'Clear-TerminalNotifierJob reaps only terminal jobs' {
    AfterEach {
        Get-Job -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'reaptest-*' } |
            Remove-Job -Force -ErrorAction SilentlyContinue
    }
    It 'removes Completed/Failed jobs from the list and keeps a still-Running one' {
        $c   = Start-ThreadJob -Name 'reaptest-c'   -ScriptBlock { 1 }
        $f   = Start-ThreadJob -Name 'reaptest-f'   -ScriptBlock { throw 'boom' }
        $run = Start-ThreadJob -Name 'reaptest-run' -ScriptBlock { Start-Sleep -Seconds 30 }
        $null = Wait-Job -Job $c, $f -Timeout 10
        # The kept job must be genuinely Running, not NotStarted: NotStarted is in
        # neither the terminal nor the kept set, so a reap-includes-Running mutant
        # would slip past a NotStarted job. Spin until it leaves NotStarted.
        $spinDeadline = [DateTime]::UtcNow.AddSeconds(10)
        while ($run.State -eq 'NotStarted' -and [DateTime]::UtcNow -lt $spinDeadline) { Start-Sleep -Milliseconds 50 }
        $run.State | Should -Be 'Running'
        $cID = $c.Id; $fID = $f.Id
        $list = [System.Collections.Generic.List[object]]::new()
        $list.Add($c); $list.Add($f); $list.Add($run)
        $State = @{ LeakedNotifierJobs = $list }

        Clear-TerminalNotifierJob -State $State

        # The list is pruned to only the running job...
        $State.LeakedNotifierJobs.Count  | Should -Be 1
        $State.LeakedNotifierJobs[0].Id  | Should -Be $run.Id
        # ...and Remove-Job actually ran (the reap's whole point): the terminal jobs
        # are gone from the job table, the running one is untouched (never -Force'd).
        @(Get-Job -ID $cID, $fID -ErrorAction SilentlyContinue).Count | Should -Be 0
        (Get-Job -ID $run.Id -ErrorAction SilentlyContinue)          | Should -Not -BeNullOrEmpty
    }
    It 'is a no-op when nothing was ever leaked' {
        $State = @{}
        { Clear-TerminalNotifierJob -State $State } | Should -Not -Throw
        $State.ContainsKey('LeakedNotifierJobs') | Should -Be $false
    }
}

Describe 'VM removal after a watchdog stop' {
    BeforeAll {
        Import-Module (Join-Path $here 'Test.HostDetection.psm1') -Global -DisableNameChecking
        Import-Module (Join-Path $here 'Test.InnerSpawn.psm1') -Global -DisableNameChecking
        Import-Module (Join-Path $here 'Test.RunnerWatchdog.psm1') -Global -DisableNameChecking
        Import-Module (Join-Path $here 'Test.StateFile.psm1') -Global -DisableNameChecking
        Import-Module (Join-Path $here '../../automation/Yuruna.Common.psm1') -Global -DisableNameChecking
        & (Get-Module Test.OuterRunner) {
            function script:Initialize-YurunaHost { param($RepoRoot) $RepoRoot }
            function script:Get-VMName { $script:inventory }
            function script:Get-VMState { param($VMName) if ($VMName -in $script:inventory) { 'running' } else { 'absent' } }
            function script:Stop-YurunaVMForce {
                [CmdletBinding(SupportsShouldProcess)]
                param($VMName, $StopTimeoutSeconds)
                if ($PSCmdlet.ShouldProcess($VMName)) {
                    $script:stopped += $VMName
                    return $StopTimeoutSeconds -gt 0
                }
            }
            function script:Remove-YurunaVM {
                [CmdletBinding(SupportsShouldProcess)]
                [OutputType([bool])]
                param($VMName)
                if ($PSCmdlet.ShouldProcess($VMName)) {
                    if (-not $script:retain) { $script:inventory = @($script:inventory -cne $VMName) }
                    return $true
                }
            }
        }
    }
    BeforeEach {
        $script:saved = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR', 'YURUNA_LOG_DIR'
        $runtime = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid()))).FullName
        $env:YURUNA_RUNTIME_DIR = $runtime
        $env:YURUNA_LOG_DIR = $runtime
        $generation = ('a' * 32) + ':1'
        $state = @{ RepoRoot = $runtime; ConfigPath = (Join-Path $runtime 'test.config.yml'); CycleGeneration = $generation }
        Set-Content $state.ConfigPath "cycle:`n  stopOnFailure: false`nvmStart:`n  testVMNamePrefix: test-"
        $name = 'test-guest.ubuntu.server.26-01'
        $guest = @{ guestKey = 'guest.ubuntu.server.26'; status = 'running'; vmName = $name
            steps = @(@{ name = 'New-YurunaVM'; status = 'pass'; skipped = $false }) }
        $script:status = @{ cycleGeneration = $generation; overallStatus = 'running'; hostID = '42abcdef' + ('0' * 24)
            guests = @(@{ guestKey = 'guest.windows.11'; status = 'pass' }, $guest) }
        $kill = @{ attemptGeneration = $generation; recordPath = 'runner.watchdog-kill.json'
            failureClass = 'wait_timeout'; innerPid = 1234; guestKey = $guest.guestKey; vmName = $name }
        $script:params = @{ State = $state; Evidence = $kill; ProcessID = 1234 }
        & (Get-Module Test.OuterRunner) {
            param($Name)
            $script:inventory = @($Name, "$Name-copy", 'yuruna-pool-control-service', 'snapshot')
            $script:stopped = @()
            $script:retain = $false
        } $name
        Mock -ModuleName Test.OuterRunner Get-YurunaRunnerGateState { @{ SpawnAllowed = $true } }
    }
    AfterEach {
        Restore-YurunaTestEnvironment -Saved $script:saved
    }
    It 'removes only the temporary VM when the watchdog stops the inner runner' {
        Mock -ModuleName Test.OuterRunner Start-Watchdog { @{ State = 'Running' } }
        Mock -ModuleName Test.OuterRunner Stop-Watchdog {}
        Mock -ModuleName Test.OuterRunner Get-InstalledGitSourceSelection { @{ success = $true } }
        Mock -ModuleName Test.OuterRunner Write-GitSourceHandoff { $true }
        Mock -ModuleName Test.OuterRunner Start-YurunaDetachedProcess { @{ Launched = $true; FinalPid = 0 } }
        $status | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $runtime 'status.json')
        $inner = @'
@{ attemptGeneration = $env:YURUNA_CYCLE_GENERATION; timestamp = [datetime]::UtcNow.ToString('o')
   failureClass = 'wait_timeout'; innerPid = $PID } | ConvertTo-Json |
    Set-Content (Join-Path $env:YURUNA_RUNTIME_DIR 'runner.watchdog-kill.json')
exit 143
'@
        $state += @{
            NoGitPull = $true; InnerScript = 'fixture'; PwshExe = [Environment]::ProcessPath
            ArgList = @('-NoProfile', '-NonInteractive', '-Command', $inner)
            ForwardEnvSnapshot = @{}; ShutdownState = @{ Requested = $false }
            FailurePauseMaxSeconds = 10; FailureCommitPollSeconds = 1; OuterPullErrorSleepSeconds = 1
            InnerSpawnErrorSleepSeconds = 1; StepTimeoutSecondsDefault = 60; WatchdogPollSeconds = 30
        }
        $result = Invoke-RunnerOuterCycle -State $state | Select-Object -Last 1
        $result.ExitCode | Should -Be 143
        (& (Get-Module Test.OuterRunner) { $script:stopped }) | Should -BeExactly $name
        (& (Get-Module Test.OuterRunner) { $script:inventory }) | Should -Be @("$name-copy", 'yuruna-pool-control-service', 'snapshot')
        Get-Content (Join-Path $runtime 'outer.log') -Raw | Should -Match 'vmCleanup=removed'
    }
    It 'keeps the VM when removal is not safe (<_>)' -ForEach @(
        'old status', 'old stop', 'different process', 'different guest', 'snapshot', 'warm start',
        'two guests', 'preservation', 'stopOnFailure', 'missing configuration', 'gate closed', 'live inner runner',
        'duplicate name', 'different host', 'different VM', 'wrong record', 'no VM name', 'cycle limit in worker',
        'invalid step', 'invalid guest', 'invalid cycle', 'invalid skip flag', 'unknown VM state', 'invalid stopOnFailure'
    ) {
        switch ($_) {
            'old status' { $status.cycleGeneration = 'old:1' }
            'old stop' { $kill.attemptGeneration = 'old:1' }
            'different process' { $kill.innerPid++ }
            'cycle limit in worker' { $kill.failureClass = 'cycle_killed' }
            'different guest' { $kill.guestKey = 'guest.windows.11' }
            'snapshot' { $guest.vmName = $kill.vmName = 'snapshot' }
            'warm start' { $guest.steps[0].status = 'skipped'; $guest.steps[0].skipped = $true }
            'two guests' { $status.guests += $guest }
            'preservation' { Set-Content (Join-Path $runtime 'diagnostic-preserve.json') '{}' }
            'stopOnFailure' { Set-Content $state.ConfigPath "cycle:`n  stopOnFailure: true" }
            'invalid stopOnFailure' { Set-Content $state.ConfigPath "cycle:`n  stopOnFailure: 'false'" }
            'missing configuration' { $state.ConfigPath = Join-Path $runtime 'absent.yml' }
            'gate closed' { Mock -ModuleName Test.OuterRunner Get-YurunaRunnerGateState { @{ SpawnAllowed = $false } } }
            'live inner runner' {
                $params.Resident = $true
                Mock -ModuleName Test.OuterRunner Get-YurunaRunnerRecordState { @{ State = 'AliveOwned' } }
            }
            'duplicate name' { & (Get-Module Test.OuterRunner) { $script:inventory[1] = $script:inventory[0] } }
            'different host' { $guest.vmName = $kill.vmName = 'test-guest.ubuntu.server.26-42000000-01' }
            'different VM' { $kill.vmName = 'test-guest.windows.11-01' }
            'wrong record' { $kill.recordPath = 'runner.configGate.json' }
            'no VM name' { $guest.vmName = $kill.vmName = @() }
            'invalid step' { $guest.steps[0].status = @('pass') }
            'invalid guest' { $guest.status = @('running') }
            'invalid cycle' { $status.cycleGeneration = @() }
            'invalid skip flag' { $guest.steps[0].skipped = 0 }
            'unknown VM state' { Mock -ModuleName Test.OuterRunner Get-VMState { 'unknown' } }
        }
        $status | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $runtime 'status.json')
        & (Get-Module Test.OuterRunner) { param($Call) Invoke-OuterWatchdogVMCleanup @Call } $params
        (& (Get-Module Test.OuterRunner) { $script:stopped.Count }) | Should -Be 0
        (& (Get-Module Test.OuterRunner) { $script:inventory.Count }) | Should -Be 4
        Get-Content (Join-Path $runtime 'outer.log') -Raw | Should -Match 'vmCleanup=skipped'
    }
    It 'removes the VM with the host identifier after the worker and the inner runner stop (<_>)' -ForEach @('wait_timeout', 'cycle_killed') {
        $kill.failureClass = $_
        $guest.vmName = $kill.vmName = 'lab-guest.ubuntu.server.26-42abcdef-01'
        $status | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $runtime 'status.json')
        Set-Content $state.ConfigPath "vmStart:`n  testVMNamePrefix: lab-"
        $params.Resident = $true
        $kill.startedAtUtc = [DateTime]::UtcNow.AddMinutes(-1)
        Mock -ModuleName Test.OuterRunner Get-YurunaRunnerRecordState {
            @{ State = 'DeadOrRecycled'; RecordedStartTimeUnixMs = [datetimeoffset]::UtcNow.AddSeconds(-30).ToUnixTimeMilliseconds() }
        }
        & (Get-Module Test.OuterRunner) {
            param($Call)
            $script:inventory += $Call.Evidence.vmName
            Invoke-OuterWatchdogVMCleanup @Call
        } $params
        (& (Get-Module Test.OuterRunner) { $script:stopped }) | Should -BeExactly $guest.vmName
        (& (Get-Module Test.OuterRunner) { $script:inventory }) | Should -Contain $name
        Get-Content (Join-Path $runtime 'outer.log') -Raw | Should -Match 'vmCleanup=removed'
    }
    It 'reports a VM that stays in the inventory after removal' {
        $status | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $runtime 'status.json')
        & (Get-Module Test.OuterRunner) { param($Call) $script:retain = $true; Invoke-OuterWatchdogVMCleanup @Call } $params
        (& (Get-Module Test.OuterRunner) { $script:stopped }) | Should -BeExactly $name
        Get-Content (Join-Path $runtime 'outer.log') -Raw | Should -Match 'vmCleanup=failed'
    }
}
