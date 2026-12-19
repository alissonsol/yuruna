<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42d985d1-8774-4cde-a9d4-deb5b4740d25
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test status telemetry pester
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
    Pester coverage for the status.json lastFailure surface: Set-LastFailureSummary
    writes the classified cause on the live doc, Initialize/Reset seed it null, and
    Complete-Run snapshots it (+ per-guest failureClass/errorMessage) into history.
.DESCRIPTION
    Drives the real doc lifecycle through a temp status.json (Write-StatusJson is
    the only side effect). Throw-based assertions (Pester 3.4 / 5+).
#>

BeforeAll {
$here = Split-Path -Parent $PSCommandPath
Import-Module (Join-Path $here 'Test.Status.psm1') -Force -DisableNameChecking -Global -ErrorAction SilentlyContinue

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

function New-TempStatusDir {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test helper: creates a throwaway temp dir for the status.json fixture.')]
    param()
    # Under the test drive, which Pester removes whether or not the test
    # passes; the removals at the end of each It run only after a pass.
    $d = Join-Path $TestDrive ("yrn-status-test-" + [System.IO.Path]::GetRandomFileName())
    New-Item -ItemType Directory -Force -Path $d | Out-Null
    return $d
}

# --- REGION: Structural guard: cycle-event emits must be Get-Command guarded
# See https://yuruna.link/42e220c4-0014

$statusModulePath = Join-Path $here 'Test.Status.psm1'

function Get-StatusModuleAst {
    [CmdletBinding()]
    [OutputType([System.Management.Automation.Language.ScriptBlockAst])]
    param([Parameter(Mandatory)][string]$Path)
    $errs = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$errs)
    if ($errs) { throw "Parse errors in ${Path}: $($errs[0].Message)" }
    return $ast
}

function Get-CommandCallCount {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)]$Ast, [Parameter(Mandatory)][string]$CommandName)
    return (Get-YurunaTestCommandCallCount -Ast $Ast -CommandName $CommandName)
}

# True iff EVERY call to $CommandName has an ancestor if-statement whose
# condition calls `Get-Command <CommandName>`.
function Test-AllCallsGuardedByGetCommand {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)]$Ast, [Parameter(Mandatory)][string]$CommandName)
    Write-Verbose "Checking every '$CommandName' call is Get-Command guarded"
    $emits = $Ast.FindAll({
        param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq $CommandName
    }, $true)
    if (@($emits).Count -eq 0) { return $false }
    foreach ($emit in $emits) {
        $guarded = $false
        $anc = $emit.Parent
        while ($anc) {
            if ($anc -is [System.Management.Automation.Language.IfStatementAst]) {
                foreach ($clause in $anc.Clauses) {
                    $gc = $clause.Item1.FindAll({
                        param($n)
                        $n -is [System.Management.Automation.Language.CommandAst] -and
                        $n.GetCommandName() -eq 'Get-Command' -and
                        (@($n.CommandElements | Where-Object { $_.Extent.Text -eq $CommandName }).Count -gt 0)
                    }, $true)
                    if (@($gc).Count -gt 0) { $guarded = $true; break }
                }
            }
            if ($guarded) { break }
            $anc = $anc.Parent
        }
        if (-not $guarded) { return $false }
    }
    return $true
}

$script:rootAst = Get-StatusModuleAst -Path $statusModulePath

}

Describe 'status.json lastFailure surface' {
    BeforeAll { $script:BlockEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR' }
    AfterAll { Restore-YurunaTestEnvironment -Saved $script:BlockEnvironment }
    It 'normalizes mixed UTC dates and offset timestamps for history durations' {
        $module = Get-Module Test.Status
        $seconds = & $module {
            Get-StepDurationSeconds -StartedAt ([datetime]::new(2026, 9, 27, 12, 0, 0, [DateTimeKind]::Utc)) -FinishedAt '2026-09-27T14:30:00+02:00'
        }
        $seconds | Should -Be 1800
    }

    It 'retains a completed history row when the configured count is absent' {
        $dir = New-TempStatusDir
        $saved = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        try {
            $env:YURUNA_RUNTIME_DIR = $dir
            $path = Join-Path $dir 'status.json'
            Initialize-StatusDocument -StatusFilePath $path -HostPlatform 'h' -Hostname 'host' -GitCommit 'abc' -GuestList @('guest.x') -StepNames @('Sequence')
            Complete-Run -OverallStatus 'pass' -MaxHistoryRuns 0 -ErrorAction Stop
            $doc = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            @($doc.history).Count | Should -Be 1
        } finally {
            Restore-YurunaTestEnvironment -Saved $saved
            Remove-Item -LiteralPath $dir -Recurse -Force
        }
    }

    It 'Initialize seeds lastFailure null; Set-LastFailureSummary records the cause' {
        $dir = New-TempStatusDir
        $env:YURUNA_RUNTIME_DIR = $dir
        $sf = Join-Path $dir 'status.json'
        Initialize-StatusDocument -StatusFilePath $sf -HostPlatform 'h' -Hostname 'host' -GitCommit 'abc' -GuestList @('guest.x') -StepNames @('Sequence')
        $j = Get-Content -Raw $sf | ConvertFrom-Json
        Assert-Null $j.lastFailure 'fresh doc has null lastFailure'

        Set-LastFailureSummary -FailureClass 'ocr_timeout' -Severity 'hard' -StepNumber 3 -SequenceName 'wl.test' `
            -ReproCommand 'pwsh operate/Debug-TestSequence.ps1 -SequenceName "wl.test"' -RelPath 'last_failure.json' `
            -GuestKey 'guest.x' -StepName 'Invoke-GuestWorkloadSequence' -ErrorMessage 'OCR timeout' -VMName 'vm1' -Confirm:$false
        $j2 = Get-Content -Raw $sf | ConvertFrom-Json
        Assert-Equal -Expected 'ocr_timeout' -Actual $j2.lastFailure.failureClass -Because 'cause recorded'
        Assert-Equal -Expected 3 -Actual $j2.lastFailure.stepNumber -Because 'step recorded'
        Assert-True ([string]$j2.lastFailure.reproCommand -match 'Debug-TestSequence') 'repro recorded'
        Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
    }

    It 'qualifies a pass with quarantine skips and keeps the next cycle independent' {
        $env:YURUNA_RUNTIME_DIR = New-TempStatusDir
        $path = Join-Path $env:YURUNA_RUNTIME_DIR 'status.json'
        $init = @{ StatusFilePath = $path; HostPlatform = 'h'; Hostname = 'host'; GitCommit = 'abc'; GuestList = @('guest.x','guest.y'); StepNames = @('Sequence') }
        Initialize-StatusDocument @init
        Set-GuestStatus -GuestKey 'guest.x' -Status 'skipped' -Confirm:$false
        Set-GuestQuarantine -GuestKey 'guest.x' -Quarantined $true -UntilCommit 'abc' -Confirm:$false
        Set-GuestStatus -GuestKey 'guest.y' -Status 'pass' -Confirm:$false
        Complete-Run -OverallStatus 'pass'
        $doc = Get-Content -Raw $path | ConvertFrom-Json
        foreach ($row in @($doc, $doc.history[0])) {
            $row.overallStatus | Should -Be 'pass'
            $row.degraded | Should -BeTrue
            $row.quarantinedGuestCount | Should -Be 1
        }
        $doc.history[0].guestSummary.'guest.x'.quarantined | Should -BeTrue
        Initialize-StatusDocument @init
        Set-GuestStatus -GuestKey 'guest.x' -Status 'fail' -Confirm:$false
        Set-GuestQuarantine -GuestKey 'guest.x' -Quarantined $true -UntilCommit 'abc' -Confirm:$false
        Complete-Run -OverallStatus 'fail'
        $doc = Get-Content -Raw $path | ConvertFrom-Json
        $doc.degraded | Should -BeFalse
        $doc.quarantinedGuestCount | Should -Be 0
        $doc.history[1].quarantinedGuestCount | Should -Be 1
    }

    It 'Complete-Run snapshots the cause into the history row and per-guest summary' {
        $dir = New-TempStatusDir
        $env:YURUNA_RUNTIME_DIR = $dir
        $sf = Join-Path $dir 'status.json'
        Initialize-StatusDocument -StatusFilePath $sf -HostPlatform 'h' -Hostname 'host' -GitCommit 'abc' -GuestList @('guest.x') -StepNames @('Sequence')
        Set-StepStatus  -GuestKey 'guest.x' -StepName 'Sequence' -Status 'fail' -ErrorMessage 'boom' -Confirm:$false
        Set-GuestStatus -GuestKey 'guest.x' -Status 'fail' -Confirm:$false
        Set-LastFailureSummary -FailureClass 'provisioning_failure' -Severity 'hard' -GuestKey 'guest.x' -StepName 'New-YurunaVM' -ErrorMessage 'boom' -VMName 'vm1' -Confirm:$false
        Complete-Run -OverallStatus 'fail' -MaxHistoryRuns 5
        $j = Get-Content -Raw $sf | ConvertFrom-Json
        Assert-Equal -Expected 'provisioning_failure' -Actual $j.history[0].lastFailure.failureClass -Because 'history row snapshots the cause'
        Assert-Equal -Expected 'boom' -Actual $j.history[0].guestSummary.'guest.x'.errorMessage -Because 'per-guest errorMessage persisted'
        Assert-Equal -Expected 'provisioning_failure' -Actual $j.history[0].guestSummary.'guest.x'.failureClass -Because 'per-guest failureClass persisted'
        Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
    }

    It 'keeps each failed guest and operation when the cycle has more than one failure' {
        $env:YURUNA_RUNTIME_DIR = $TestDrive
        $sf = Join-Path $TestDrive 'status.json'
        Initialize-StatusDocument -StatusFilePath $sf -HostPlatform 'h' -Hostname 'host' -GitCommit 'abc' -GuestList @('guest.x','guest.y') -StepNames @('Sequence')
        Set-GuestStatus -GuestKey 'guest.x' -Status 'fail' -Confirm:$false
        Set-LastFailureSummary -GuestKey 'guest.x' -FailureClass 'image_media_required' -StepName 'GetImage' -ErrorMessage 'no ISO' -Confirm:$false
        Set-GuestStatus -GuestKey 'guest.y' -Status 'fail' -Confirm:$false
        Set-LastFailureSummary -GuestKey 'guest.y' -FailureClass 'network_timeout' -StepName 'Sequence' -ErrorMessage 'timeout' -Confirm:$false
        $current = Get-Content -Raw $sf | ConvertFrom-Json
        $current.lastFailure.guestKey | Should -Be 'guest.y'
        Complete-Run -OverallStatus 'fail' -MaxHistoryRuns 5
        $history = (Get-Content -Raw $sf | ConvertFrom-Json).history[0].guestSummary
        foreach ($guest in $current.guests[0], $history.'guest.x') {
            $guest.failureClass | Should -Be 'image_media_required'
            $guest.stepName | Should -Be 'GetImage'
            $guest.errorMessage | Should -Be 'no ISO'
        }
        foreach ($guest in $current.guests[1], $history.'guest.y') {
            $guest.failureClass | Should -Be 'network_timeout'
            $guest.stepName | Should -Be 'Sequence'
            $guest.errorMessage | Should -Be 'timeout'
        }
    }

    # A retry_exhausted summary said only that the retries ran out; the inner
    # class, how the class was derived and the reason now travel with it.
    It 'records the cause a wrapper class hides in the summary and its history row' {
        $dir = New-TempStatusDir
        $env:YURUNA_RUNTIME_DIR = $dir
        $sf = Join-Path $dir 'status.json'
        Initialize-StatusDocument -StatusFilePath $sf -HostPlatform 'h' -Hostname 'host' -GitCommit 'abc' -GuestList @('guest.x') -StepNames @('Sequence')
        Set-GuestStatus -GuestKey 'guest.x' -Status 'fail' -Confirm:$false
        Set-LastFailureSummary -FailureClass 'retry_exhausted' -Severity 'hard' -GuestKey 'guest.x' -StepName 'Sequence' -ErrorMessage 'gave up' `
            -InnerFailureClass 'wait_timeout' -ClassificationSource 'verb-registry' -Reason 'step' -Confirm:$false
        $j = Get-Content -Raw $sf | ConvertFrom-Json
        Assert-Equal -Expected 'retry_exhausted' -Actual $j.lastFailure.failureClass
        Assert-Equal -Expected 'wait_timeout' -Actual $j.lastFailure.routingClass -Because 'consumers route on the inner cause'
        Assert-Equal -Expected 'wait_timeout' -Actual $j.lastFailure.innerFailureClass
        Assert-Equal -Expected 'verb-registry' -Actual $j.lastFailure.classificationSource
        Assert-Equal -Expected 'step' -Actual $j.lastFailure.reason
        Complete-Run -OverallStatus 'fail' -MaxHistoryRuns 5
        $j = Get-Content -Raw $sf | ConvertFrom-Json
        Assert-Equal -Expected 'wait_timeout' -Actual $j.history[0].lastFailure.routingClass -Because 'the history row keeps the cause'
        Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
    }

    It 'a passing cycle records a null history lastFailure' {
        $dir = New-TempStatusDir
        $env:YURUNA_RUNTIME_DIR = $dir
        $sf = Join-Path $dir 'status.json'
        Initialize-StatusDocument -StatusFilePath $sf -HostPlatform 'h' -Hostname 'host' -GitCommit 'abc' -GuestList @('guest.x') -StepNames @('Sequence')
        Set-GuestStatus -GuestKey 'guest.x' -Status 'pass' -Confirm:$false
        Complete-Run -OverallStatus 'pass' -MaxHistoryRuns 5
        $j = Get-Content -Raw $sf | ConvertFrom-Json
        Assert-Null $j.history[0].lastFailure 'a pass row has null lastFailure'
        Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
    }
}

Describe 'Test.Status guards its Send-CycleEventSafely emits' {

    It 'emits both cycle-event records (status_doc_corrupt and status_doc_write_failed)' {
        Assert-Equal -Expected 2 -Actual (Get-CommandCallCount -Ast $script:rootAst -CommandName 'Send-CycleEventSafely') -Because `
            'the read-path corrupt-doc event and the write-path write-failed event are both present'
    }
    It 'gates every Send-CycleEventSafely emit behind a Get-Command existence check' {
        Assert-True (Test-AllCallsGuardedByGetCommand -Ast $script:rootAst -CommandName 'Send-CycleEventSafely') `
            'the module does not import the logger; an absent Send-CycleEventSafely must fall back to Write-Warning, not throw'
    }
}

Describe 'Test.Status nested-cycle support' {
    BeforeAll { $script:NestedEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR', 'YURUNA_CYCLE_CONTEXT' }
    AfterAll { Restore-YurunaTestEnvironment -Saved $script:NestedEnvironment }

    It 'Reset + Initialize seed an empty nested map' {
        $dir = New-TempStatusDir
        $env:YURUNA_RUNTIME_DIR = $dir
        $sf = Join-Path $dir 'status.json'
        Reset-StatusDocumentForCycleStart -StatusFilePath $sf -Confirm:$false
        $j = Get-Content -Raw $sf | ConvertFrom-Json
        Assert-True ($null -ne $j.nested) 'reset doc carries a nested map'
        Initialize-StatusDocument -StatusFilePath $sf -HostPlatform 'h' -Hostname 'host' -GitCommit 'abc' -GuestList @('guest.x') -StepNames @('Sequence')
        $j2 = Get-Content -Raw $sf | ConvertFrom-Json
        Assert-True ($null -ne $j2.nested) 'initialized doc carries a nested map'
        Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
    }

    It 'a nested node survives an owner flush (write-partitioning)' {
        $dir = New-TempStatusDir
        $env:YURUNA_RUNTIME_DIR = $dir
        $sf = Join-Path $dir 'status.json'
        $seqs = @([ordered]@{ name = 'set-resource'; guests = @('set-resource') })
        Initialize-StatusDocument -StatusFilePath $sf -HostPlatform 'h' -Hostname 'host' -GitCommit 'abc' -GuestList @('set-resource') -Sequences $seqs -StepNames @('Run')
        # Owner declares it may spawn children (flips the preserve gate).
        Publish-CycleContext -CycleStartTimeUtc 'c1' -StatusPath $sf -RootCycleFolder $dir -CycleNumber 7 -ParentID 'set-resource'
        # A "child" attaches a node + marks it pass (a separate process would do this).
        Register-NestedRunNode -StatusPath $sf -NodeID 'set-resource/build' -ParentID 'set-resource' -Name 'build' -Kind 'guest' -LogRel 'nested/set-resource_build/set-resource_build.html' -CycleStartTimeUtc 'c1'
        Set-NestedRunStatus -StatusPath $sf -NodeID 'set-resource/build' -Status 'pass'
        # Owner flushes again -- must NOT erase the child's node.
        Set-GuestStatus -GuestKey 'set-resource' -Status 'pass' -Confirm:$false
        $j = Get-Content -Raw $sf | ConvertFrom-Json
        Assert-True ($null -ne $j.nested.'set-resource/build') 'nested node preserved across owner flush'
        Assert-Equal -Expected 'pass' -Actual $j.nested.'set-resource/build'.status -Because 'nested node status kept'
        Assert-Equal -Expected 'set-resource' -Actual $j.nested.'set-resource/build'.parentId -Because 'parentId links to the sequence card'
        Assert-Equal -Expected 'pass' -Actual ($j.guests | Where-Object { $_.guestKey -eq 'set-resource' }).status -Because 'owner update also applied'
        Remove-Item Env:\YURUNA_CYCLE_CONTEXT -ErrorAction SilentlyContinue
        Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
    }

    It 'Set-NestedRunStep updates a step inside a node' {
        $dir = New-TempStatusDir
        $env:YURUNA_RUNTIME_DIR = $dir
        $sf = Join-Path $dir 'status.json'
        Initialize-StatusDocument -StatusFilePath $sf -HostPlatform 'h' -Hostname 'host' -GitCommit 'abc' -GuestList @('x') -StepNames @('Run')
        Register-NestedRunNode -StatusPath $sf -NodeID 'p/child' -ParentID 'p' -Name 'child' -Steps @('Sequence') -CycleStartTimeUtc 'c1'
        Set-NestedRunStep -StatusPath $sf -NodeID 'p/child' -StepName 'Sequence' -Status 'fail' -ErrorMessage 'boom'
        $j = Get-Content -Raw $sf | ConvertFrom-Json
        $step = $j.nested.'p/child'.steps | Where-Object { $_.name -eq 'Sequence' }
        Assert-Equal -Expected 'fail' -Actual $step.status -Because 'nested step status updated'
        Assert-Equal -Expected 'boom' -Actual $step.errorMessage -Because 'nested step error recorded'
        Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
    }

    It 'cycle-context handle round-trips and clears' {
        Remove-Item Env:\YURUNA_CYCLE_CONTEXT -ErrorAction SilentlyContinue
        Assert-Null (Get-CycleContext) 'no handle => standalone owner'
        Publish-CycleContext -CycleStartTimeUtc 'c9' -StatusPath 'x' -RootCycleFolder 'r' -CycleNumber 3 -ParentID 'set-resource'
        $ctx = Get-CycleContext
        Assert-Equal -Expected 'c9' -Actual $ctx.cycleStartTimeUtc -Because 'cycleStartTimeUtc round-trips'
        Assert-Equal -Expected 'set-resource' -Actual $ctx.parentId -Because 'parentId round-trips'
        Clear-CycleContext
        Assert-Null (Get-CycleContext) 'cleared handle => owner again'
    }

    It 'Enter/Exit-StatusLock acquires and releases the lock file' {
        $dir = New-TempStatusDir
        $sf = Join-Path $dir 'status.json'
        Set-Content -LiteralPath $sf -Value '{}' -Encoding utf8NoBOM
        $lock = Enter-StatusLock -Path $sf -TimeoutMs 1000
        Assert-True $lock.Held 'lock acquired on a free path'
        Assert-True (Test-Path "$sf.lock") 'lock file exists while held'
        Exit-StatusLock -Lock $lock
        Assert-True (-not (Test-Path "$sf.lock")) 'lock file removed on release'
        Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
    }
}

Describe 'status.json writers share one lock' {
    # The runner's whole-document write and the field updates of the host
    # service and the start-cycle worker hold the same status-file lock, so one
    # process's read-modify-write is never interleaved with another's replace.
    AfterAll { Restore-YurunaTestEnvironment -Saved $script:BlockEnvironment }
    BeforeAll {
        $script:BlockEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        function Start-LockHolder {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test fixture: a thread job that holds the scratch status lock for a while.')]
            param([string]$StatusPath, [int]$HoldMilliseconds, [hashtable]$WriteWhileHeld)
            $module = Join-Path $here 'Test.Status.psm1'
            $null = $HoldMilliseconds, $WriteWhileHeld # Read by the thread job through $using:.
            $job = Start-ThreadJob -ScriptBlock {
                Import-Module $using:module -DisableNameChecking
                $lock = Enter-StatusLock -Path $using:StatusPath -TimeoutMs 2000
                try {
                    $extra = $using:WriteWhileHeld
                    if ($extra) {
                        $doc = [IO.File]::ReadAllText($using:StatusPath) | ConvertFrom-Json -AsHashtable
                        foreach ($key in $extra.Keys) { $doc[$key] = $extra[$key] }
                        [IO.File]::WriteAllText($using:StatusPath, ($doc | ConvertTo-Json -Depth 20))
                    }
                    Start-Sleep -Milliseconds $using:HoldMilliseconds
                } finally { Exit-StatusLock -Lock $lock }
            }
            $deadline = [DateTime]::UtcNow.AddSeconds(10)
            while (-not (Test-Path -LiteralPath "$StatusPath.lock") -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 20 }
            return $job
        }
    }

    It 'holds the lock for the owner''s write even with no nested run' {
        Import-Module (Join-Path $here 'Test.Status.psm1') -Force -Global -DisableNameChecking
        $dir = New-TempStatusDir
        $env:YURUNA_RUNTIME_DIR = $dir
        $sf = Join-Path $dir 'status.json'
        Initialize-StatusDocument -StatusFilePath $sf -HostPlatform 'h' -Hostname 'host' -GitCommit 'abc' -GuestList @('guest.x') -StepNames @('Sequence')
        $job = Start-LockHolder -StatusPath $sf -HoldMilliseconds 1500
        try {
            $watch = [Diagnostics.Stopwatch]::StartNew()
            Set-GuestStatus -GuestKey 'guest.x' -Status 'pass' -Confirm:$false
            $watch.Stop()
        } finally { $null = Wait-Job -Job $job -Timeout 10; Remove-Job -Job $job -Force }
        Assert-True ($watch.ElapsedMilliseconds -ge 900) "the write waited for the held lock ($($watch.ElapsedMilliseconds) ms)"
        Assert-Equal 'pass' ((Get-Content -Raw $sf | ConvertFrom-Json).guests | Where-Object { $_.guestKey -eq 'guest.x' }).status
        Assert-False (Test-Path -LiteralPath "$sf.lock") 'the lock is released'
    }

    It 'updates named fields in place, after the other writer, without losing its change' {
        $dir = New-TempStatusDir
        $sf = Join-Path $dir 'status.json'
        [IO.File]::WriteAllText($sf, (@{ overallStatus = 'running'; cyclePaused = $false } | ConvertTo-Json))
        $job = Start-LockHolder -StatusPath $sf -HoldMilliseconds 800 -WriteWhileHeld @{ byOtherWriter = 'kept' }
        try {
            $written = Update-StatusDocumentField -StatusPath $sf -Field @{ cyclePaused = $true; cyclePausedSinceUtc = 'since-fixture' } -Confirm:$false
        } finally { $null = Wait-Job -Job $job -Timeout 10; Remove-Job -Job $job -Force }
        Assert-True $written
        $doc = Get-Content -Raw $sf | ConvertFrom-Json
        Assert-True $doc.cyclePaused
        Assert-Equal 'since-fixture' $doc.cyclePausedSinceUtc
        Assert-Equal 'kept' $doc.byOtherWriter 'the field the other writer set while holding the lock survives'
        Assert-Equal 'running' $doc.overallStatus
        Assert-False (Update-StatusDocumentField -StatusPath (Join-Path $dir 'absent.json') -Field @{ cyclePaused = $true } -Confirm:$false) 'nothing to update'
        Assert-False (Test-Path -LiteralPath (Join-Path $dir 'absent.json')) 'an absent document is not created'
    }
}

# --- REGION: No-document tolerance
# The in-memory document is module state, so it does not survive the -Force
# re-import the runner does every cycle, and a cycle whose top-level is an
# orchestration sequence carries an empty guest list -- it never reaches
# Initialize-StatusDocument, which is what rebuilds the document on a per-guest
# cycle. Every helper the runner can reach in that window must no-op rather than
# throw: a throw there aborts a whole cycle from a path that had nothing to
# record in the first place, and on a freshly installed host that is the very
# first cycle.
Describe 'Test.Status with no status document loaded' {
    BeforeAll { $script:BlockEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR' }
    AfterAll { Restore-YurunaTestEnvironment -Saved $script:BlockEnvironment }
    It 'Set-LastImageRefreshTime and Write-StatusJson no-op instead of throwing' {
        $dir = New-TempStatusDir
        $mp  = Join-Path $here 'Test.Status.psm1'
        # A virgin module instance IS the assertion, and $script:Doc is
        # per-instance state the Describes above have already populated in this
        # process -- so the calls have to happen in a fresh one.
        $job = Start-Job -ScriptBlock {
            $env:YURUNA_RUNTIME_DIR = $using:dir
            Import-Module $using:mp -Force -DisableNameChecking
            $out = @{}
            try { Set-LastImageRefreshTime -Confirm:$false; $out.stamp = 'no-op' } catch { $out.stamp = "threw: $($_.Exception.Message)" }
            try { Write-StatusJson;                     $out.flush = 'no-op' } catch { $out.flush = "threw: $($_.Exception.Message)" }
            $out.files = @(Get-ChildItem -LiteralPath $using:dir -File).Count
            $out
        }
        $r = $job | Wait-Job -Timeout 90 | Receive-Job
        $job | Remove-Job -Force
        Assert-Equal -Expected 'no-op' -Actual $r.stamp -Because 'stamping the Save-YurunaVMImage refresh window with no document must not abort the cycle'
        Assert-Equal -Expected 'no-op' -Actual $r.flush -Because 'a flush with no document has nothing to serialize'
        Assert-Equal -Expected 0 -Actual $r.files -Because 'with no document there is no status path either, so nothing may be written'
        Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
    }

    It 'a document rebuilt from the shipped template is stampable (first cycle on a new host)' {
        $dir = New-TempStatusDir
        $env:YURUNA_RUNTIME_DIR = $dir
        $sf  = Join-Path $dir 'status.json'
        $tmpl = Join-Path -Path $here -ChildPath '..' -AdditionalChildPath 'status', 'status.json.template'
        Copy-Item -LiteralPath $tmpl -Destination $sf
        Reset-StatusDocumentForCycleStart -StatusFilePath $sf -Confirm:$false
        Set-LastImageRefreshTime -Confirm:$false
        # Assert on the raw text, not on ConvertFrom-Json output: the parser coerces
        # an ISO 8601 string into a [datetime] and re-renders it in the current
        # culture's format, which hides the shape actually written to disk.
        $raw = Get-Content -Raw $sf
        Assert-True ($raw -match '"lastGetImageAt"\s*:\s*"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z"') `
            'the rebuilt document must carry a stampable lastGetImageAt -- the template seeds it null'
        Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
    }
}

Describe 'status JSON collection shapes' {
    It 'keeps zero, one and multiple lab-hold areas as JSON arrays' {
        $dir = New-TempStatusDir
        $beforeRuntime = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        try {
            $env:YURUNA_RUNTIME_DIR = $dir
            $sf = Join-Path $dir 'status.json'
            Initialize-StatusDocument -StatusFilePath $sf -HostPlatform 'h' -Hostname 'host' -GitCommit 'abc' -GuestList @('guest.x') -StepNames @('Sequence')
            foreach ($text in @('', 'stash-service', 'stash-service,pool-storage')) {
                if ($text) { [IO.File]::WriteAllText((Join-Path $dir 'control.lab-hold'), $text) }
                else { Remove-Item (Join-Path $dir 'control.lab-hold') -ErrorAction SilentlyContinue }
                Write-StatusJson
                $doc = Get-Content -Raw $sf | ConvertFrom-Json
                Assert-True ($doc.labHoldAreas -is [array]) 'wire shape must be an array at every count'
                $expected = if ($text) { $text.Split(',').Count } else { 0 }
                Assert-Equal $expected $doc.labHoldAreas.Count
            }
            Complete-Run -OverallStatus 'pass' -MaxHistoryRuns 1
            $doc = Get-Content -Raw $sf | ConvertFrom-Json
            Assert-True ($doc.history -is [array]) 'one history row stays a JSON array'
            Assert-Equal 1 $doc.history.Count
        } finally {
            Restore-YurunaTestEnvironment -Saved $beforeRuntime
            Remove-Item -LiteralPath $dir -Recurse -Force
        }
    }
}

# A runner keeps the code it imported when it started until it exits, so a host
# that pulled a fix can still run the old code in its runner; the report says
# which commit that is.
Describe 'The resident runner''s report in status.json' {
    BeforeAll {
        $script:BlockEnvironment = Save-YurunaTestEnvironment -Name 'YURUNA_RUNTIME_DIR'
        $script:StringDates = @{}
        if ((Get-Command -Name ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $script:StringDates.DateKind = 'String' }
    }
    AfterAll { Restore-YurunaTestEnvironment -Saved $script:BlockEnvironment }

    It 'publishes the runner''s commit and start time without touching the rest of status.json' {
        $dir = New-TempStatusDir
        $sf = Join-Path $dir 'status.json'
        [IO.File]::WriteAllText($sf, ([ordered]@{ schemaVersion = 1; overallStatus = 'pass'; cycleStartTimeUtc = '2026-10-25T03:00:00Z'
            history = @(@{ cycleStartTimeUtc = '2026-10-24T03:00:00Z'; overallStatus = 'pass' }, @{ cycleStartTimeUtc = '2026-10-23T03:00:00Z'; overallStatus = 'fail' }) } | ConvertTo-Json -Depth 6))
        $started = [datetime]::new(2026, 10, 25, 3, 13, 8, [DateTimeKind]::Utc)
        Set-StatusRunnerResident -StatusPath $sf -CommitSha ('a' * 40) -StartedAtUtc $started -Confirm:$false | Should -BeTrue
        $stringDates = $script:StringDates
        $doc = [IO.File]::ReadAllText($sf) | ConvertFrom-Json -AsHashtable @stringDates
        $doc.runnerResident.commitSha | Should -BeExactly ('a' * 40)
        $doc.runnerResident.startedAtUtc | Should -BeExactly '2026-10-25T03:13:08.0000000Z'
        @($doc.history).Count | Should -Be 2
        $doc.overallStatus | Should -BeExactly 'pass'
        $doc.cycleStartTimeUtc | Should -BeExactly '2026-10-25T03:00:00Z' -Because 'every other field keeps the text it was written with'
        Test-Path -LiteralPath "$sf.lock" | Should -BeFalse -Because 'the shared status-file lock is released'
    }

    It 'creates a minimal status.json for a runner that starts on a new host' {
        $dir = New-TempStatusDir
        $sf = Join-Path $dir 'status.json'
        Set-StatusRunnerResident -StatusPath $sf -CommitSha ('b' * 40) -StartedAtUtc ([datetime]::UtcNow) -Confirm:$false | Should -BeTrue
        $doc = Get-Content -Raw -LiteralPath $sf | ConvertFrom-Json -AsHashtable
        $doc.schemaVersion | Should -Be 1
        $doc.Contains('overallStatus') | Should -BeFalse -Because 'no cycle has run yet, and the page reads a document without a verdict as idle'
        $doc.runnerResident.commitSha | Should -BeExactly ('b' * 40)
        $resumed = Join-Path $dir 'resumed.json'
        Set-StatusRunnerResident -StatusPath $resumed -CommitSha ('b' * 40) -StartedAtUtc ([datetime]::UtcNow) -ExistingOnly -Confirm:$false | Should -BeFalse
        Test-Path -LiteralPath $resumed | Should -BeFalse -Because 'a runner resumed by a host repair writes no new status document'
        $broken = Join-Path $dir 'broken.json'
        [IO.File]::WriteAllText($broken, '{ not json')
        Set-StatusRunnerResident -StatusPath $broken -CommitSha ('b' * 40) -StartedAtUtc ([datetime]::UtcNow) -Confirm:$false | Should -BeFalse
        [IO.File]::ReadAllText($broken) | Should -BeExactly '{ not json' -Because 'a document that does not parse is left for the cycle start to move aside'
    }

    It 'carries the runner''s report across a cycle start as ISO-8601 text' {
        $dir = New-TempStatusDir
        $env:YURUNA_RUNTIME_DIR = $dir
        $sf = Join-Path $dir 'status.json'
        [IO.File]::WriteAllText($sf, (@{ schemaVersion = 1; overallStatus = 'pass'; history = @()
            runnerResident = @{ commitSha = ('c' * 40); startedAtUtc = '2026-10-25T03:13:08.1234567Z' } } | ConvertTo-Json -Depth 6))
        Reset-StatusDocumentForCycleStart -StatusFilePath $sf -Confirm:$false
        Get-Content -Raw -LiteralPath $sf | Should -Match '"startedAtUtc":\s*"2026-10-25T03:13:08\.1234567Z"'
        Initialize-StatusDocument -StatusFilePath $sf -HostPlatform 'h' -Hostname 'host' -GitCommit 'abc' -GuestList @('guest.x') -StepNames @('Sequence')
        $raw = Get-Content -Raw -LiteralPath $sf
        $raw | Should -Match '"startedAtUtc":\s*"2026-10-25T03:13:08\.1234567Z"'
        $raw | Should -Match ('"commitSha":\s*"' + ('c' * 40) + '"')
    }

    It 'reads no report from a document without one' {
        Get-StatusRunnerResident -Document $null | Should -BeNullOrEmpty
        Get-StatusRunnerResident -Document @{} | Should -BeNullOrEmpty
        Get-StatusRunnerResident -Document ([pscustomobject]@{ overallStatus = 'pass' }) | Should -BeNullOrEmpty
        $parsed = '{"runnerResident":{"commitSha":"' + ('d' * 40) + '","startedAtUtc":"2026-10-25T03:13:08.1234567Z"}}' | ConvertFrom-Json
        $report = Get-StatusRunnerResident -Document $parsed
        $report.commitSha | Should -BeExactly ('d' * 40)
        $report.startedAtUtc | Should -BeExactly '2026-10-25T03:13:08.1234567Z' -Because 'a [datetime] read back is ISO-8601 text again, never the invariant short form'
    }
}

Describe 'Status listener host identity' {
    BeforeEach {
        $statusPath = Join-Path (New-TempStatusDir) 'status.json'
        $script:StatusIdentity = @{ StatusPath = $statusPath; HostID = '42' + ('a' * 30); HostPlatform = 'host.ubuntu.kvm'; Confirm = $false }
    }

    It 'publishes an idle status document when no runner has started' {
        Initialize-StatusHostIdentity @script:StatusIdentity | Should -BeTrue
        $doc = [IO.File]::ReadAllText($statusPath) | ConvertFrom-Json -AsHashtable
        $doc.schemaVersion | Should -Be 1
        $doc.hostID | Should -BeExactly $script:StatusIdentity.HostID
        $doc.host | Should -BeExactly $script:StatusIdentity.HostPlatform
        $doc.hostname | Should -BeExactly ([Environment]::MachineName)
        @($doc.guests).Count | Should -Be 0
        @($doc.gitCommits).Count | Should -Be 0
        @($doc.history).Count | Should -Be 0
        $doc.Contains('lastFailure') | Should -BeTrue
        $doc.lastFailure | Should -BeNullOrEmpty
        $doc.Contains('overallStatus') | Should -BeFalse
        Test-Path -LiteralPath "$statusPath.lock" | Should -BeFalse
    }

    It 'updates <OldIdentity> while retaining the existing status fields' -ForEach @(
        @{ OldIdentity = 'a missing host ID'; PreviousId = '' }
        @{ OldIdentity = 'a stale host ID'; PreviousId = '42' + ('b' * 30) }
    ) {
        $original = [ordered]@{
            schemaVersion = 1
            host          = 'host.windows.hyper-v'
            hostname      = 'existing-host'
            overallStatus = 'pass'
            guests        = @(@{ guestKey = 'guest.example'; status = 'pass' })
            gitCommits    = @(@{ sha = 'abcdef'; repoUrl = 'file:///example' })
            history       = @(@{ overallStatus = 'fail' })
            lastFailure   = $null
        }
        if ($PreviousID) { $original.hostID = $PreviousID }
        [IO.File]::WriteAllText($statusPath, ($original | ConvertTo-Json -Depth 6))

        Initialize-StatusHostIdentity @script:StatusIdentity | Should -BeTrue
        $doc = [IO.File]::ReadAllText($statusPath) | ConvertFrom-Json -AsHashtable
        $doc.hostID | Should -BeExactly $script:StatusIdentity.HostID
        $doc.schemaVersion | Should -Be 1
        $doc.host | Should -BeExactly $original.host
        $doc.hostname | Should -BeExactly $original.hostname
        $doc.overallStatus | Should -BeExactly $original.overallStatus
        $doc.guests[0].guestKey | Should -BeExactly 'guest.example'
        $doc.guests[0].status | Should -BeExactly 'pass'
        $doc.gitCommits[0].sha | Should -BeExactly 'abcdef'
        $doc.gitCommits[0].repoUrl | Should -BeExactly 'file:///example'
        $doc.history[0].overallStatus | Should -BeExactly 'fail'
        $doc.Contains('lastFailure') | Should -BeTrue
        $doc.lastFailure | Should -BeNullOrEmpty
    }

    It 'leaves the status file untouched when it already identifies this host' {
        $original = '{"hostID":"' + $script:StatusIdentity.HostID + '", "overallStatus":"running"}'
        [IO.File]::WriteAllText($statusPath, $original)
        [IO.File]::SetLastWriteTimeUtc($statusPath, [datetime]::new(2020, 1, 1, 0, 0, 0, [DateTimeKind]::Utc))
        $before = [IO.File]::GetLastWriteTimeUtc($statusPath)

        Initialize-StatusHostIdentity @script:StatusIdentity | Should -BeTrue
        [IO.File]::ReadAllText($statusPath) | Should -BeExactly $original
        [IO.File]::GetLastWriteTimeUtc($statusPath) | Should -Be $before
    }

    It 'preserves an unparseable status file for the runner to recover' {
        [IO.File]::WriteAllText($statusPath, '{ not json')

        Initialize-StatusHostIdentity @script:StatusIdentity | Should -BeFalse
        [IO.File]::ReadAllText($statusPath) | Should -BeExactly '{ not json'
        Test-Path -LiteralPath "$statusPath.lock" | Should -BeFalse
    }
}
