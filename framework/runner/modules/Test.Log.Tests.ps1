<#PSScriptInfo
.VERSION 2026.12.18
.GUID 4246d32b-8525-4736-8ed7-b3883787ca97
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test telemetry degradation resilience pester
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
    Pester coverage for the graceful-degradation contract in
    Test.Log.psm1: New-YurunaDegradationRecord (the pure event-record
    builder) and its schema validity against Test.EventSchema.
.DESCRIPTION
    Throw-based assertions (Pester 5+). The builder
    is pure, so no cycle event stream / disk is involved; a fixed -Timestamp
    keeps the assertions deterministic. The schema-validity case proves a
    `degradation` event passes Get-CycleEventSchemaViolation with zero violations.
#>

BeforeAll {
$here       = Split-Path -Parent $PSCommandPath
$modulePath = Join-Path $here 'Test.Log.psm1'
$evtPath    = Join-Path $here 'Test.EventSchema.psm1'
Import-Module $modulePath -Force -DisableNameChecking -ErrorAction SilentlyContinue
Import-Module $evtPath    -Force -DisableNameChecking -ErrorAction SilentlyContinue

Import-Module (Join-Path (Split-Path -Parent $PSCommandPath) 'Test.Assert.psm1') -Force -Global -DisableNameChecking

# --- REGION: Fixture helpers
# See https://yuruna.link/42e220c4-0014
function New-ArchiveFixture {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test fixture: temp dir + seed files + saves globals; no production state.')]
    [OutputType([hashtable])]
    param([string]$RootFailureJson)
    $saved = @{ Globals = (Save-YurunaTestGlobal -Name '__YurunaCycleFolder', '__YurunaLogFile', '__YurunaRunId'); Environment = (Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR') }
    $tmp = New-YurunaTestTempDir -Prefix 'yrn-archive'
    $env:YURUNA_LOG_DIR = $tmp
    if ($RootFailureJson) {
        [System.IO.File]::WriteAllText((Join-Path $tmp 'last_failure.json'), $RootFailureJson, [System.Text.UTF8Encoding]::new($false))
    }
    $cycle = Join-Path $tmp '000001.2026-06-08.00-00-00.4253419c1f0b45a08260f36a1521a857.incomplete'
    New-Item -ItemType Directory -Path $cycle -Force | Out-Null
    # The remediation archive matches on the run id, so a fixture without one
    # cannot tell "produced by this cycle" from "left by an earlier one".
    $runID = [guid]::NewGuid().ToString()
    Set-YurunaTestGlobal -Value @{ __YurunaCycleFolder = $cycle; __YurunaLogFile = $null; __YurunaRunId = $runID }
    return @{ Tmp = $tmp; Saved = $saved; Cycle = $cycle; Final = ($cycle -replace '\.incomplete$', ''); RunId = $runID }
}

# The cycle-folder handle is the mirror's default destination, so proving the
# "no handle" branch means unsetting it; that is the only reason to touch the
# global outside the fixture pair.
function Clear-CycleFolderHandle {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test helper: clears one in-memory global that Restore-ArchiveFixture puts back; no production state.')]
    param()
    Set-YurunaTestGlobal -Value @{ __YurunaCycleFolder = $null }
}

# The failure index skips a root record older than the cycle start, so its
# tests set and restore the start handle Start-LogFile publishes.
function Set-CycleStartHandle {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test helper: sets an in-process handle; no system state.')]
    param([AllowEmptyString()][AllowNull()][string]$Value)
    Set-YurunaTestGlobal -Value @{ __YurunaCycleStartTimeUtc = $Value }
}

function Restore-ArchiveFixture {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Test teardown: restores saved globals/env and removes the temp dir.')]
    param([Parameter(Mandatory)][hashtable]$Fixture)
    Restore-YurunaTestGlobal -Saved $Fixture.Saved.Globals
    Restore-YurunaTestEnvironment -Saved $Fixture.Saved.Environment
    Remove-YurunaTestTempDir $Fixture.Tmp
}

}

Describe 'New-YurunaDegradationRecord' {

    It 'builds the degradation event with all contract fields' {
        $r = New-YurunaDegradationRecord -Dependency 'keystroke-mechanism' `
            -Primary 'ssh-sequence' -Fallback 'gui-sequence' `
            -Reason 'no ssh variant for start.ubuntu.yml' -Severity 'soft' `
            -Timestamp '2026-06-08T12:00:00Z'
        Assert-Equal -Expected 'degradation'          -Actual $r.event       -Because 'event name'
        Assert-Equal -Expected 'keystroke-mechanism'  -Actual $r.dependency  -Because 'dependency'
        Assert-Equal -Expected 'ssh-sequence'         -Actual $r.primary     -Because 'primary'
        Assert-Equal -Expected 'gui-sequence'         -Actual $r.fallback    -Because 'fallback'
        Assert-Equal -Expected 'no ssh variant for start.ubuntu.yml' -Actual $r.reason -Because 'reason'
        Assert-Equal -Expected 'soft'                 -Actual $r.severity    -Because 'severity'
        Assert-Equal -Expected '2026-06-08T12:00:00Z' -Actual $r.timestamp   -Because 'timestamp passthrough'
    }

    It 'defaults severity to soft and reason to empty' {
        $r = New-YurunaDegradationRecord -Dependency 'caching-proxy-service' -Primary 'squid' -Fallback 'direct-internet' -Timestamp '2026-06-08T12:00:00Z'
        Assert-Equal -Expected 'soft' -Actual $r.severity -Because 'default severity'
        Assert-Equal -Expected ''     -Actual $r.reason   -Because 'default reason'
    }

    It 'stamps a UTC Z timestamp when none is supplied' {
        $r = New-YurunaDegradationRecord -Dependency 'd' -Primary 'p' -Fallback 'f'
        Assert-True ($r.timestamp -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$') "timestamp shape: $($r.timestamp)"
    }

    It 'produces a record that passes the cycle-event schema with zero violations' {
        $r = New-YurunaDegradationRecord -Dependency 'capture-feed' -Primary 'live-framebuffer' `
            -Fallback 'console-restart' -Reason 'frozen feed' -Severity 'soft' -Timestamp '2026-06-08T12:00:00Z'
        $violations = @(Get-CycleEventSchemaViolation -Record $r)
        Assert-Equal -Expected 0 -Actual $violations.Count -Because "schema violations: $($violations -join '; ')"
    }

    It 'rejects an out-of-set severity at the parameter binder' {
        $threw = $false
        try { [void](New-YurunaDegradationRecord -Dependency 'd' -Primary 'p' -Fallback 'f' -Severity 'bogus') }
        catch { $threw = $true }
        Assert-True $threw 'ValidateSet should reject severity=bogus'
    }

    It 'names the guest a degradation concerns, and only when there is one' {
        $r = New-YurunaDegradationRecord -Dependency 'dhcp-capture' -Primary 'armed-window' -Fallback 'none' `
            -Reason 'the window could not be armed' -VMName 'test-guest-01' -Timestamp '2026-06-08T12:00:00Z'
        Assert-Equal -Expected 'test-guest-01' -Actual $r.vmName -Because 'a pool query has to say which guest lost the evidence'
        $violations = @(Get-CycleEventSchemaViolation -Record $r)
        Assert-Equal -Expected 0 -Actual $violations.Count -Because "schema violations: $($violations -join '; ')"
        $hostWide = New-YurunaDegradationRecord -Dependency 'caching-proxy-service' -Primary 'squid' -Fallback 'direct-internet'
        Assert-False ($hostWide.Contains('vmName')) 'a degradation about no guest keeps its shape'
    }

    It 'passes the guest name from Send-YurunaDegradation into the emitted record' {
        Mock -ModuleName 'Test.Log' Send-CycleEventSafely { }
        Send-YurunaDegradation -Dependency 'dhcp-capture' -Primary 'armed-window' -Fallback 'none' `
            -Reason 'r' -VMName 'test-guest-01' -InformationAction SilentlyContinue
        Should -Invoke -ModuleName 'Test.Log' Send-CycleEventSafely -Times 1 -Exactly -ParameterFilter {
            $EventRecord['vmName'] -eq 'test-guest-01' -and $EventRecord['dependency'] -eq 'dhcp-capture'
        }
    }
}

Describe 'Stop-LogFile last_failure.json archiving' {

    It 'retains the cycle outcome and marks passes that skipped quarantined guests' {
        $fx = New-ArchiveFixture
        try {
            Stop-LogFile -Outcome 'pass' -QuarantinedGuestCount 2 -Confirm:$false
            $endRecord = Get-Content -LiteralPath (Join-Path $fx.Final 'cycle.events.ndjson') | ConvertFrom-Json | Where-Object event -EQ 'cycle_end'
            $endRecord.outcome | Should -Be 'pass'
            $endRecord.degraded | Should -BeTrue
            $endRecord.quarantinedGuestCount | Should -Be 2
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }

    It 'archives the cycle last_failure.json + manifests it as kind=failure on a non-pass outcome' {
        $fx = New-ArchiveFixture -RootFailureJson '{"schemaVersion":2,"failureClass":"ocr_timeout","context":{"causeDetail":{"ocrTail":"yt2sqluser@host:~$"}}}'
        try {
            Stop-LogFile -Outcome 'fail' -Reason 'archive-test' -Confirm:$false
            Assert-True (Test-Path (Join-Path $fx.Final 'last_failure.json')) 'last_failure.json archived into the cycle folder'
            $man = Get-Content -Raw (Join-Path $fx.Final 'manifest.json') | ConvertFrom-Json
            $entry = @($man.artifacts | Where-Object { $_.path -eq 'last_failure.json' })
            Assert-Equal -Expected 1 -Actual $entry.Count -Because 'manifest lists last_failure.json exactly once'
            Assert-Equal -Expected 'failure' -Actual $entry[0].kind -Because 'manifest classifies it as kind=failure'
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }

    It 'archives last_remediation.json + manifests it as kind=remediation on a non-pass outcome' {
        $fx = New-ArchiveFixture -RootFailureJson '{"schemaVersion":2,"failureClass":"ocr_timeout"}'
        try {
            [System.IO.File]::WriteAllText(
                (Join-Path $fx.Tmp 'last_remediation.json'),
                ('{"schemaVersion":1,"runID":"' + $fx.RunId + '","failureClass":"ocr_timeout","recommendation":"restart_from_snapshot","autoApply":false}'),
                [System.Text.UTF8Encoding]::new($false))
            Stop-LogFile -Outcome 'fail' -Reason 'remediation-archive-test' -Confirm:$false
            Assert-True (Test-Path (Join-Path $fx.Final 'last_remediation.json')) 'last_remediation.json archived into the cycle folder'
            $man = Get-Content -Raw (Join-Path $fx.Final 'manifest.json') | ConvertFrom-Json
            $entry = @($man.artifacts | Where-Object { $_.path -eq 'last_remediation.json' })
            Assert-Equal -Expected 1 -Actual $entry.Count -Because 'manifest lists last_remediation.json exactly once'
            Assert-Equal -Expected 'remediation' -Actual $entry[0].kind -Because 'manifest classifies it as kind=remediation'
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }

    # The log root outlives the cycle, and the dispatcher does not run for every
    # failure -- one that stops before classification leaves the root file
    # untouched. Archiving on presence then gives this cycle the PREVIOUS
    # cycle's recommendation, which reads as a diagnosis of a failure it never
    # saw. A non-pass outcome is not evidence of ownership; the run stamp is.
    It 'does NOT archive a last_remediation.json left by an earlier run, even on a non-pass outcome' {
        $fx = New-ArchiveFixture -RootFailureJson '{"schemaVersion":2,"failureClass":"unknown"}'
        try {
            [System.IO.File]::WriteAllText(
                (Join-Path $fx.Tmp 'last_remediation.json'),
                '{"schemaVersion":1,"runID":"11111111-2222-3333-4444-555555555555","failureClass":"unknown","recommendation":"pause_and_inspect","autoApply":false}',
                [System.Text.UTF8Encoding]::new($false))
            Stop-LogFile -Outcome 'fail' -Reason 'inherited-remediation-test' -Confirm:$false
            Assert-True (-not (Test-Path (Join-Path $fx.Final 'last_remediation.json'))) 'a remediation stamped with another run must not be archived'
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }

    It 'does NOT archive an unstamped last_remediation.json (predates the run stamp)' {
        $fx = New-ArchiveFixture -RootFailureJson '{"schemaVersion":2,"failureClass":"unknown"}'
        try {
            [System.IO.File]::WriteAllText(
                (Join-Path $fx.Tmp 'last_remediation.json'),
                '{"schemaVersion":1,"failureClass":"unknown","recommendation":"pause_and_inspect","autoApply":false}',
                [System.Text.UTF8Encoding]::new($false))
            Stop-LogFile -Outcome 'fail' -Reason 'unstamped-remediation-test' -Confirm:$false
            Assert-True (-not (Test-Path (Join-Path $fx.Final 'last_remediation.json'))) 'an unstamped remediation cannot be shown to belong to this cycle'
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }

    It 'does NOT archive a (stale) last_remediation.json on a pass outcome' {
        $fx = New-ArchiveFixture -RootFailureJson '{"schemaVersion":2,"failureClass":"unknown"}'
        try {
            [System.IO.File]::WriteAllText(
                (Join-Path $fx.Tmp 'last_remediation.json'),
                '{"schemaVersion":1,"failureClass":"unknown","recommendation":"pause_and_inspect","autoApply":false}',
                [System.Text.UTF8Encoding]::new($false))
            Stop-LogFile -Outcome 'pass' -Reason 'clean' -Confirm:$false
            Assert-True (-not (Test-Path (Join-Path $fx.Final 'last_remediation.json'))) 'a passing cycle must not archive a stale last_remediation.json'
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }

    It 'does NOT archive a (stale) last_failure.json on a pass outcome' {
        $fx = New-ArchiveFixture -RootFailureJson '{"schemaVersion":2,"failureClass":"unknown"}'
        try {
            Stop-LogFile -Outcome 'pass' -Reason 'clean' -Confirm:$false
            Assert-True (-not (Test-Path (Join-Path $fx.Final 'last_failure.json'))) 'a passing cycle must not archive a stale last_failure.json'
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }

    # The record a cycle actually failed on is routinely gone from the log root
    # by the time the cycle ends: every sequence start clears it there, so a host
    # running several guests per cycle loses a non-final guest's record before
    # anything reads it. The mirror the writers take at classification time is
    # then the only copy, and the cycle-end sweep must keep it rather than
    # conclude from an empty log root that nothing failed.
    It 'keeps a mirror written during the cycle when the root copy has since been cleared' {
        $fx = New-ArchiveFixture
        try {
            [System.IO.File]::WriteAllText(
                (Join-Path $fx.Cycle 'last_failure.json'),
                '{"schemaVersion":2,"guestKey":"guest.mirrored","failureClass":"provisioning_failure"}',
                [System.Text.UTF8Encoding]::new($false))
            Stop-LogFile -Outcome 'fail' -Reason 'cleared-root-test' -Confirm:$false
            $archived = Join-Path $fx.Final 'last_failure.json'
            Assert-True (Test-Path $archived) 'the mirror is the only copy of this cycle failure and must survive the cycle end'
            Assert-Match 'guest.mirrored' (Get-Content -Raw $archived) 'the surviving record must be the one this cycle wrote'
            $man = Get-Content -Raw (Join-Path $fx.Final 'manifest.json') | ConvertFrom-Json
            $entry = @($man.artifacts | Where-Object { $_.path -eq 'last_failure.json' })
            Assert-Equal -Expected 1 -Actual $entry.Count -Because 'manifest lists last_failure.json exactly once, so a re-copy cannot double-list it'
            Assert-Equal -Expected 'failure' -Actual $entry[0].kind -Because 'manifest classifies the surviving record as kind=failure'
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }

    # A cycle that recovered -- a warm resume re-ran the failed sequence and it
    # passed -- still holds the first attempt's mirror. A record in the cycle
    # folder means "this cycle failed", so a pass has to clear it or every
    # recovery is filed as a failure.
    It 'clears a mirror on a pass outcome' {
        $fx = New-ArchiveFixture
        try {
            [System.IO.File]::WriteAllText(
                (Join-Path $fx.Cycle 'last_failure.json'),
                '{"schemaVersion":2,"guestKey":"guest.recovered","failureClass":"ocr_timeout"}',
                [System.Text.UTF8Encoding]::new($false))
            Stop-LogFile -Outcome 'pass' -Reason 'recovered' -Confirm:$false
            Assert-True (-not (Test-Path (Join-Path $fx.Final 'last_failure.json'))) 'a recovered cycle must not be left looking failed'
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }
}

# The root last_failure.json is cleared by every sequence start, so a cycle
# that ran on past a failure ended with the first failure's record gone and
# the recovery decision read nothing, or a later guest's record.
Describe 'The cycle failure index' {
    BeforeEach {
        $script:SavedIndexEnv = @{ Generation = (Save-YurunaTestEnvironment -Name 'YURUNA_CYCLE_GENERATION'); Globals = (Save-YurunaTestGlobal -Name '__YurunaCycleStartTimeUtc') }
        $env:YURUNA_CYCLE_GENERATION = ('a' * 32) + ':7'
        Set-CycleStartHandle -Value ([datetime]::UtcNow.AddMinutes(-1).ToString('o'))
        $script:WriteRoot = {
            param($Fixture, [string]$Json)
            [System.IO.File]::WriteAllText((Join-Path $Fixture.Tmp 'last_failure.json'), $Json, [System.Text.UTF8Encoding]::new($false))
        }
        $script:ReadIndex = { param($Fixture) Get-Content -LiteralPath (Join-Path $Fixture.Tmp 'cycle_failures.json') -Raw | ConvertFrom-Json -AsHashtable }
    }
    AfterEach {
        Restore-YurunaTestEnvironment -Saved $script:SavedIndexEnv.Generation
        Restore-YurunaTestGlobal -Saved $script:SavedIndexEnv.Globals
    }

    It 'keeps every failing guest in the order it failed, after the root record is cleared' {
        $fx = New-ArchiveFixture
        try {
            & $script:WriteRoot $fx '{"schemaVersion":2,"failureClass":"provisioning_failure","vmName":"vm-a","guestKey":"guest.a"}'
            $null = Copy-CycleFailureRecord
            Remove-Item -LiteralPath (Join-Path $fx.Tmp 'last_failure.json') -Force
            & $script:WriteRoot $fx '{"schemaVersion":2,"failureClass":"lab_dependency_down","vmName":"vm-b","guestKey":"guest.b"}'
            $null = Copy-CycleFailureRecord
            Remove-Item -LiteralPath (Join-Path $fx.Tmp 'last_failure.json') -Force
            $index = & $script:ReadIndex $fx
            Assert-Equal -Expected $env:YURUNA_CYCLE_GENERATION -Actual $index.identity
            Assert-Equal -Expected 'vm:vm-a,vm:vm-b' -Actual (@($index.rows | ForEach-Object { $_.key }) -join ',')
            Assert-Equal -Expected 'provisioning_failure' -Actual $index.rows[0].record.failureClass -Because 'the first failure leads'
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }
    It 'replaces a guest row with its newer record in place, and starts over for another cycle' {
        $fx = New-ArchiveFixture
        try {
            & $script:WriteRoot $fx '{"schemaVersion":2,"failureClass":"wait_timeout","vmName":"vm-a"}'
            $null = Copy-CycleFailureRecord
            & $script:WriteRoot $fx '{"schemaVersion":2,"failureClass":"script_error","vmName":"vm-b"}'
            $null = Copy-CycleFailureRecord
            & $script:WriteRoot $fx '{"schemaVersion":2,"failureClass":"ocr_timeout","vmName":"vm-a"}'
            $null = Copy-CycleFailureRecord
            $index = & $script:ReadIndex $fx
            Assert-Equal -Expected 'vm:vm-a,vm:vm-b' -Actual (@($index.rows | ForEach-Object { $_.key }) -join ',') -Because 'the enrichment keeps its place'
            Assert-Equal -Expected 'ocr_timeout' -Actual $index.rows[0].record.failureClass
            $env:YURUNA_CYCLE_GENERATION = ('b' * 32) + ':8'
            $null = Copy-CycleFailureRecord
            $index = & $script:ReadIndex $fx
            Assert-Equal -Expected 1 -Actual @($index.rows).Count -Because 'another cycle does not inherit the rows'
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }
    It 'does not index a root record written before the cycle started' {
        $fx = New-ArchiveFixture -RootFailureJson '{"schemaVersion":2,"failureClass":"script_error","vmName":"vm-old"}'
        try {
            [System.IO.File]::SetLastWriteTimeUtc((Join-Path $fx.Tmp 'last_failure.json'), [datetime]::UtcNow.AddHours(-3))
            $null = Copy-CycleFailureRecord
            Assert-False (Test-Path -LiteralPath (Join-Path $fx.Tmp 'cycle_failures.json')) 'an earlier run left that record'
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }
    It 'travels with the cycle as failures.json' {
        $fx = New-ArchiveFixture
        try {
            & $script:WriteRoot $fx '{"schemaVersion":2,"failureClass":"wait_timeout","vmName":"vm-a"}'
            $null = Copy-CycleFailureRecord
            Stop-LogFile -Outcome 'fail' -Reason 'failure-index-test' -Confirm:$false
            $archived = Join-Path $fx.Final 'failures.json'
            Assert-True (Test-Path -LiteralPath $archived) 'the index is archived into the cycle folder'
            $man = Get-Content -Raw (Join-Path $fx.Final 'manifest.json') | ConvertFrom-Json
            Assert-Equal -Expected 'failures' -Actual (@($man.artifacts | Where-Object { $_.path -eq 'failures.json' })[0].kind)
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }
}

Describe 'Copy-CycleFailureRecord' {

    It 'mirrors the log root record into the cycle folder' {
        $fx = New-ArchiveFixture -RootFailureJson '{"schemaVersion":2,"failureClass":"ssh_timeout","vmName":"","guestKey":""}'
        try {
            $cycle = "$($fx.Final).incomplete"
            Assert-True (Copy-CycleFailureRecord) 'a fresh record must be mirrored'
            Assert-True (Test-Path (Join-Path $cycle 'last_failure.json')) 'the cycle-folder copy is what makes the cycle self-describing'
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }

    It 'also mirrors into the folder of the guest the record names' {
        $fx = New-ArchiveFixture -RootFailureJson '{"schemaVersion":2,"failureClass":"ssh_timeout","vmName":"vm-a","guestKey":"guest.a"}'
        try {
            $cycle = "$($fx.Final).incomplete"
            $null = Copy-CycleFailureRecord
            $guestCopy = Join-Path $cycle 'vm-a/last_failure.json'
            Assert-True (Test-Path $guestCopy) 'the guest copy is the one that cannot be attributed to the wrong guest'
            $rec = Get-Content -LiteralPath $guestCopy -Raw | ConvertFrom-Json
            Assert-Equal -Expected 'ssh_timeout' -Actual $rec.failureClass
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }

    It 'keeps two guests of one cycle in separate records' {
        $fx = New-ArchiveFixture -RootFailureJson '{"schemaVersion":2,"failureClass":"provisioning_failure","vmName":"vm-a","guestKey":"guest.a"}'
        try {
            $cycle = "$($fx.Final).incomplete"
            $null = Copy-CycleFailureRecord
            # The next guest's sequence start clears the root, then its own
            # failure writes a record naming it.
            $rootRecord = Join-Path $fx.Tmp 'last_failure.json'
            Remove-Item -LiteralPath $rootRecord -Force
            [System.IO.File]::WriteAllText($rootRecord, '{"schemaVersion":2,"failureClass":"lab_dependency_down","vmName":"vm-b","guestKey":"guest.b"}', [System.Text.UTF8Encoding]::new($false))
            $null = Copy-CycleFailureRecord
            $a = Get-Content -LiteralPath (Join-Path $cycle 'vm-a/last_failure.json') -Raw | ConvertFrom-Json
            $b = Get-Content -LiteralPath (Join-Path $cycle 'vm-b/last_failure.json') -Raw | ConvertFrom-Json
            Assert-Equal -Expected 'provisioning_failure' -Actual $a.failureClass -Because 'the first guest keeps its own cause'
            Assert-Equal -Expected 'lab_dependency_down'  -Actual $b.failureClass
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }

    It 'leaves a record that names no guest in the cycle folder alone' {
        $fx = New-ArchiveFixture -RootFailureJson '{"schemaVersion":2,"failureClass":"host_condition_unmet","vmName":"","guestKey":""}'
        try {
            $cycle = "$($fx.Final).incomplete"
            $null = Copy-CycleFailureRecord
            Assert-True (Test-Path (Join-Path $cycle 'last_failure.json')) 'a host-level failure still describes the cycle'
            Assert-Equal -Expected 0 -Actual @(Get-ChildItem -LiteralPath $cycle -Directory -ErrorAction SilentlyContinue).Count -Because 'no guest is named, so no per-guest folder is invented'
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }

    It 'refuses a root copy older than the mirror it would overwrite' {
        $fx = New-ArchiveFixture -RootFailureJson '{"schemaVersion":2,"failureClass":"ssh_timeout","vmName":"vm-a","guestKey":"guest.a"}'
        try {
            $cycle = "$($fx.Final).incomplete"
            $null = Copy-CycleFailureRecord
            # An earlier RUN's record nothing wiped: older than this cycle's own.
            $rootRecord = Join-Path $fx.Tmp 'last_failure.json'
            [System.IO.File]::WriteAllText($rootRecord, '{"schemaVersion":2,"failureClass":"from_an_earlier_run","vmName":"vm-a","guestKey":"guest.a"}', [System.Text.UTF8Encoding]::new($false))
            (Get-Item -LiteralPath $rootRecord).LastWriteTimeUtc = (Get-Date).ToUniversalTime().AddHours(-4)
            Assert-True (-not (Copy-CycleFailureRecord)) 'an older root copy is not this cycle evidence'
            foreach ($copy in @((Join-Path $cycle 'last_failure.json'), (Join-Path $cycle 'vm-a/last_failure.json'))) {
                $rec = Get-Content -LiteralPath $copy -Raw | ConvertFrom-Json
                Assert-Equal -Expected 'ssh_timeout' -Actual $rec.failureClass -Because "$copy must keep this cycle's own record"
            }
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }

    It 'returns false without throwing when the record already IS the cycle-folder copy' {
        # Bootstrap stages run before Start-LogFile and write straight into the
        # cycle folder; copying a file onto itself throws.
        $fx = New-ArchiveFixture -RootFailureJson ''
        try {
            $cycle = "$($fx.Final).incomplete"
            [System.IO.File]::WriteAllText((Join-Path $cycle 'last_failure.json'), '{"schemaVersion":2,"failureClass":"bootstrap_sync","vmName":"","guestKey":""}', [System.Text.UTF8Encoding]::new($false))
            Assert-True (-not (Copy-CycleFailureRecord -LogDir $cycle)) 'same source and destination is a no-op, not a crash'
            Assert-True (Test-Path (Join-Path $cycle 'last_failure.json')) 'and the record is still there'
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }

    It 'returns false when there is no record and when there is no log directory' {
        $fx = New-ArchiveFixture -RootFailureJson ''
        try {
            Assert-True (-not (Copy-CycleFailureRecord)) 'nothing to mirror'
            $env:YURUNA_LOG_DIR = ''
            Assert-True (-not (Copy-CycleFailureRecord)) 'nowhere to mirror from'
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }

    It 'catalogs both copies in the cycle manifest, each with its own kind' {
        $fx = New-ArchiveFixture -RootFailureJson '{"schemaVersion":2,"failureClass":"ssh_timeout","vmName":"vm-a","guestKey":"guest.a"}'
        try {
            Stop-LogFile -Outcome 'fail' -Reason 'guest failure' -Confirm:$false
            $manifest = Get-Content -LiteralPath (Join-Path $fx.Final 'manifest.json') -Raw | ConvertFrom-Json
            $cycleEntry = @($manifest.artifacts | Where-Object { $_.path -eq 'last_failure.json' })
            $guestEntry = @($manifest.artifacts | Where-Object { $_.path -eq 'vm-a/last_failure.json' })
            Assert-Equal -Expected 1 -Actual $cycleEntry.Count -Because 'exactly one cycle-level record, never several competing for the answer'
            Assert-Equal -Expected 'failure' -Actual $cycleEntry[0].kind
            Assert-Equal -Expected 1 -Actual $guestEntry.Count
            Assert-Equal -Expected 'failure-guest' -Actual $guestEntry[0].kind -Because 'a per-guest copy is not the cycle verdict'
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }

    It 'clears every copy on a pass outcome, the per-guest one included' {
        # A warm resume re-ran the failed sequence and it passed: the cycle has
        # no failure of its own, so nothing under its folder may claim one.
        $fx = New-ArchiveFixture -RootFailureJson '{"schemaVersion":2,"failureClass":"ssh_timeout","vmName":"vm-a","guestKey":"guest.a"}'
        try {
            $null = Copy-CycleFailureRecord
            Remove-Item -LiteralPath (Join-Path $fx.Tmp 'last_failure.json') -Force
            Stop-LogFile -Outcome 'pass' -Reason 'recovered' -Confirm:$false
            Assert-True (-not (Test-Path (Join-Path $fx.Final 'last_failure.json'))) 'a recovered cycle must not look failed'
            Assert-True (-not (Test-Path (Join-Path $fx.Final 'vm-a/last_failure.json'))) 'nor may the guest folder still hold the first attempt'
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }

    It 'reports no copy when no cycle folder is open' {
        $fx = New-ArchiveFixture -RootFailureJson '{"schemaVersion":2,"guestKey":"guest.a"}'
        try {
            Clear-CycleFolderHandle
            Assert-False (Copy-CycleFailureRecord) 'a stage running outside a cycle has nowhere to mirror to'
        } finally { Restore-ArchiveFixture -Fixture $fx }
    }
}


Describe 'Format-CycleFolderBaseName (hostname-free cycle folder)' {

    It 'uses the opaque hostID as the 4th segment, not the hostname' {
        $name = Format-CycleFolderBaseName -CycleNumber 1058 -CycleStartTimeUtc '2026-06-10T15:46:13Z' -HostID '4253419c1f0b45a08260f36a1521a857'
        Assert-Equal -Expected '001058.2026-06-10.15-46-13.4253419c1f0b45a08260f36a1521a857' -Actual $name -Because 'hostID in the 4th segment, zero-padded cycle number'
    }

    It 'keeps the 4-segment shape the rotation/recovery patterns require' {
        $name = Format-CycleFolderBaseName -CycleNumber 1 -CycleStartTimeUtc '2026-06-10T15:46:13Z' -HostID '4253419c1f0b45a08260f36a1521a857'
        Assert-True ($name -match '^\d{6}\..+\..+\..+$') "must satisfy the recovery glob: $name"
    }

    It 'falls back to a placeholder (never empty / never the hostname) when no hostID is established' {
        $name = Format-CycleFolderBaseName -CycleNumber 1 -CycleStartTimeUtc '2026-06-10T15:46:13Z' -HostID ''
        Assert-Equal -Expected '000001.2026-06-10.15-46-13.unknown-host' -Actual $name -Because 'empty hostID -> unknown-host placeholder'
        Assert-True ($name -match '^\d{6}\..+\..+\..+$') 'placeholder still satisfies the 4-segment pattern'
    }
}

Describe 'Add-OcrHistoryFrame keeps the earliest frames of a guest' {
    BeforeAll {
        function Add-ScriptedFrame {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test helper: writes fixture frames under the test drive.')]
            param([string]$Directory, [Collections.Generic.Queue[string]]$Queue, [int]$Index, [int]$KeepEarliest)
            $path = Join-Path $Directory ('raw_{0:d3}.png' -f $Index)
            [IO.File]::WriteAllText($path, 'frame')
            [IO.File]::WriteAllText([IO.Path]::ChangeExtension($path, '.txt'), 'ocr')
            Add-OcrHistoryFrame -Queue $Queue -Path $path -Limit 2 -KeepEarliest $KeepEarliest
        }
        function Invoke-InCycleFolder {
            param([string]$CycleFolder, [string]$LogDir, [scriptblock]$Action)
            $saved = @{ Globals = (Save-YurunaTestGlobal -Name '__YurunaCycleFolder'); Environment = (Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR') }
            try {
                Set-YurunaTestGlobal -Value @{ __YurunaCycleFolder = $CycleFolder }
                $env:YURUNA_LOG_DIR = $LogDir
                $null = New-Item -ItemType Directory $LogDir -Force
                & $Action
            } finally {
                Restore-YurunaTestGlobal -Saved $saved.Globals
                Restore-YurunaTestEnvironment -Saved $saved.Environment
            }
        }
    }
    It 'moves the first evicted frames aside with their OCR sidecars and deletes the rest' {
        $ring = Join-Path $TestDrive 'ring-keep'
        $null = New-Item -ItemType Directory $ring -Force
        $queue = [Collections.Generic.Queue[string]]::new()
        foreach ($index in 1..7) { Add-ScriptedFrame -Directory $ring -Queue $queue -Index $index -KeepEarliest 3 }
        @(Get-ChildItem $ring -Filter 'raw_*.png' -File).Name | Should -Be @('raw_006.png', 'raw_007.png')
        @(Get-ChildItem (Join-Path $ring 'earliest') -Filter 'raw_*.png' -File | Sort-Object Name).Name | Should -Be @('raw_001.png', 'raw_002.png', 'raw_003.png')
        Test-Path (Join-Path $ring 'earliest/raw_001.txt') | Should -BeTrue
        Test-Path (Join-Path $ring 'raw_004.png') | Should -BeFalse
        Test-Path (Join-Path $ring 'raw_004.txt') | Should -BeFalse
    }
    It 'keeps nothing aside when asked to keep nothing' {
        $ring = Join-Path $TestDrive 'ring-none'
        $null = New-Item -ItemType Directory $ring -Force
        $queue = [Collections.Generic.Queue[string]]::new()
        foreach ($index in 1..4) { Add-ScriptedFrame -Directory $ring -Queue $queue -Index $index -KeepEarliest 0 }
        Test-Path (Join-Path $ring 'earliest') | Should -BeFalse
    }
    It 'copies the earliest frames into the per-attempt failure evidence' {
        $cycle = Join-Path $TestDrive 'cycle'
        $earliest = Join-Path $cycle 'screens_vm-01/earliest'
        $null = New-Item -ItemType Directory $earliest -Force
        [IO.File]::WriteAllText((Join-Path $earliest 'raw_001.png'), 'frame')
        $relative = Invoke-InCycleFolder -CycleFolder $cycle -LogDir (Join-Path $TestDrive 'log') -Action {
            Save-StepFailureEvidence -VMName 'vm-01' -Label 'step1-attempt1' -Confirm:$false
        }
        $relative | Should -Be 'vm-01/failed_step1-attempt1'
        Test-Path (Join-Path $cycle 'vm-01/failed_step1-attempt1/earliest/raw_001.png') | Should -BeTrue
    }
    It 'retains VM observations when no screenshot was available' {
        $cycle = Join-Path $TestDrive 'diagnostic-only'
        $relative = Invoke-InCycleFolder -CycleFolder $cycle -LogDir (Join-Path $TestDrive 'diagnostic-log') -Action {
            Save-StepFailureEvidence -VMName 'vm-01' -Label 'step2-attempt1' -Confirm:$false -DiagnosticRecord @{
                vmName = 'vm-01'; hostPlatform = 'host.ubuntu.kvm'; architecture = 'Arm64'; vmState = 'running'; unrelatedSecret = 'fixture-secret-value'
                consoleSecondOpinion = @{ Verdict = 'guest-wedged'; QemuPid = 12; CpuPercent = 782; FramesChanged = $false; unrelatedSecret = 'fixture-secret-value' }
            }
        }
        $relative | Should -Be 'vm-01/failed_step2-attempt1'
        $record = Get-Content -Raw -LiteralPath (Join-Path $cycle "$relative/vm-diagnostics.json") | ConvertFrom-Json
        $record.vmName | Should -Be 'vm-01'
        $record.hostPlatform | Should -Be 'host.ubuntu.kvm'
        $record.architecture | Should -Be 'Arm64'
        $record.vmState | Should -Be 'running'
        $record.consoleSecondOpinion.Verdict | Should -Be 'guest-wedged'
        $record.consoleSecondOpinion.FramesChanged | Should -BeFalse
        (Get-Content -Raw -LiteralPath (Join-Path $cycle "$relative/vm-diagnostics.json")) | Should -Not -Match 'fixture-secret-value|unrelatedSecret'
    }
    It 'captures bounded UTM control evidence beside the failed attempt before returning it' {
        . (Get-Module Test.Log) {
            function New-YurunaDeadline {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                    Justification = 'Test stub: returns an in-memory deadline marker; no external state.')]
                param($TotalMs)
                @{ Budget = $TotalMs }
            }
            function Save-UtmControlSnapshot {
                [CmdletBinding(SupportsShouldProcess)]
                param($OutputDirectory, $Trigger, $VMName, $LogTimeoutSeconds, $LogWindowMinutes, $Deadline, [switch]$SkipScreenshot)
                $null = $PSCmdlet.ShouldProcess($OutputDirectory, 'Fixture snapshot')
                $script:SnapshotArguments = @{ Directory = $OutputDirectory; Trigger = $Trigger; VMName = $VMName; LogTimeout = $LogTimeoutSeconds; LogWindow = $LogWindowMinutes; Budget = $Deadline.Budget; SkipScreenshot = [bool]$SkipScreenshot }
                [IO.File]::WriteAllText((Join-Path $OutputDirectory 'utm-control-snapshot.startup-timeout.json'), '{"captured":true}')
                [pscustomobject]@{ Written = $true; Reason = 'written'; Path = (Join-Path $OutputDirectory 'utm-control-snapshot.startup-timeout.json') }
            }
        }
        $cycle = Join-Path $TestDrive 'utm-diagnostic'
        $relative = Invoke-InCycleFolder -CycleFolder $cycle -LogDir (Join-Path $TestDrive 'utm-log') -Action {
            Save-StepFailureEvidence -VMName 'vm-01' -Label 'step2-attempt1' -Confirm:$false -DiagnosticRecord @{
                vmName = 'vm-01'; hostPlatform = 'host.macos.utm'; architecture = 'Arm64'; vmState = 'running'; captureStartupSnapshot = $true
                consoleSecondOpinion = @{ Verdict = 'guest-wedged'; CpuPercent = 782 }
            }
        }
        $arguments = & (Get-Module Test.Log) { $script:SnapshotArguments }
        $arguments.VMName | Should -Be 'vm-01'
        $arguments.Trigger | Should -Be 'startup-timeout'
        $arguments.LogTimeout | Should -Be 10
        $arguments.LogWindow | Should -Be 60 -Because 'the first startup wait can exceed forty minutes before evidence is collected'
        $arguments.Budget | Should -Be 30000
        $arguments.SkipScreenshot | Should -BeTrue -Because 'the native screenshot API does not consume the shared deadline'
        Test-Path (Join-Path $cycle "$relative/utm-control-snapshot.startup-timeout.json") | Should -BeTrue
        $record = Get-Content -Raw -LiteralPath (Join-Path $cycle "$relative/vm-diagnostics.json") | ConvertFrom-Json
        $record.controlSnapshot.written | Should -BeTrue
    }
    It 'keeps the observation record when optional native evidence capture fails' {
        . (Get-Module Test.Log) {
            function Save-UtmControlSnapshot {
                [CmdletBinding(SupportsShouldProcess)]
                param($OutputDirectory, $Trigger, $VMName, $LogTimeoutSeconds, $LogWindowMinutes, $Deadline, [switch]$SkipScreenshot)
                $null = @($OutputDirectory, $Trigger, $VMName, $LogTimeoutSeconds, $LogWindowMinutes, $Deadline, $SkipScreenshot)
                $null = $PSCmdlet.ShouldProcess('fixture', 'Snapshot failure')
                throw 'fixture diagnostic failure'
            }
        }
        $cycle = Join-Path $TestDrive 'utm-diagnostic-failure'
        $relative = Invoke-InCycleFolder -CycleFolder $cycle -LogDir (Join-Path $TestDrive 'utm-failed-log') -Action {
            Save-StepFailureEvidence -VMName 'vm-01' -Label 'step2-attempt1' -Confirm:$false -DiagnosticRecord @{
                vmName = 'vm-01'; hostPlatform = 'host.macos.utm'; captureStartupSnapshot = $true; consoleSecondOpinion = @{ Verdict = 'guest-wedged' }
            }
        }
        $relative | Should -Be 'vm-01/failed_step2-attempt1'
        $record = Get-Content -Raw -LiteralPath (Join-Path $cycle "$relative/vm-diagnostics.json") | ConvertFrom-Json
        $record.consoleSecondOpinion.Verdict | Should -Be 'guest-wedged'
        $record.controlSnapshot.written | Should -BeFalse
        $record.controlSnapshot.reason | Should -Match 'fixture diagnostic failure'
    }
    It 'does not collect native evidence or write files during WhatIf' {
        . (Get-Module Test.Log) {
            $script:SnapshotArguments = $null
            function Save-UtmControlSnapshot {
                [CmdletBinding(SupportsShouldProcess)]
                param()
                $null = $PSCmdlet.ShouldProcess('fixture', 'Forbidden preview snapshot')
                throw 'WhatIf must not invoke this capability'
            }
        }
        $cycle = Join-Path $TestDrive 'diagnostic-preview'
        $relative = Invoke-InCycleFolder -CycleFolder $cycle -LogDir (Join-Path $TestDrive 'preview-log') -Action {
            Save-StepFailureEvidence -VMName 'vm-01' -Label 'step2-attempt1' -WhatIf -DiagnosticRecord @{ vmName = 'vm-01'; hostPlatform = 'host.macos.utm'; captureStartupSnapshot = $true }
        }
        $relative | Should -BeNullOrEmpty
        Test-Path $cycle | Should -BeFalse
        & (Get-Module Test.Log) { $script:SnapshotArguments } | Should -BeNullOrEmpty
    }
    It 'retains an ordinary wait observation without collecting startup-only native evidence' {
        . (Get-Module Test.Log) {
            $script:OrdinarySnapshotCalls = 0
            function New-YurunaDeadline {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                    Justification = 'Test stub: returns an in-memory deadline marker; no external state.')]
                param($TotalMs)
                @{ Budget = $TotalMs }
            }
            function Save-UtmControlSnapshot {
                [CmdletBinding(SupportsShouldProcess)]
                param($OutputDirectory, $Trigger, $VMName, $LogTimeoutSeconds, $Deadline)
                $null = @($Trigger, $VMName, $LogTimeoutSeconds, $Deadline)
                $null = $PSCmdlet.ShouldProcess($OutputDirectory, 'Fixture snapshot')
                $script:OrdinarySnapshotCalls++
                [pscustomobject]@{ Written = $true; Reason = 'written'; Path = 'fixture-native.json' }
            }
        }
        $cycle = Join-Path $TestDrive 'ordinary-wait'
        $relative = Invoke-InCycleFolder -CycleFolder $cycle -LogDir (Join-Path $TestDrive 'ordinary-log') -Action {
            Save-StepFailureEvidence -VMName 'vm-01' -Label 'step8-attempt1' -Confirm:$false -DiagnosticRecord @{
                vmName = 'vm-01'; hostPlatform = 'host.macos.utm'; consoleSecondOpinion = @{ Verdict = 'guest-wedged' }
            }
        }
        $relative | Should -Be 'vm-01/failed_step8-attempt1'
        $record = Get-Content -Raw -LiteralPath (Join-Path $cycle "$relative/vm-diagnostics.json") | ConvertFrom-Json
        $record.consoleSecondOpinion.Verdict | Should -Be 'guest-wedged'
        & (Get-Module Test.Log) { $script:OrdinarySnapshotCalls } | Should -Be 0
        $record.controlSnapshot | Should -BeNullOrEmpty
    }
}

Describe 'Save-StepFailureEvidence keeps only what the failed attempt itself left' {
    BeforeAll {
        function Invoke-InEvidenceCycle {
            param([string]$CycleFolder, [string]$LogDir, [scriptblock]$Action)
            $saved = @{ Globals = (Save-YurunaTestGlobal -Name '__YurunaCycleFolder'); Environment = (Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR') }
            try {
                Set-YurunaTestGlobal -Value @{ __YurunaCycleFolder = $CycleFolder }
                $env:YURUNA_LOG_DIR = $LogDir
                $null = New-Item -ItemType Directory $LogDir -Force
                & $Action
            } finally {
                Restore-YurunaTestGlobal -Saved $saved.Globals
                Restore-YurunaTestEnvironment -Saved $saved.Environment
            }
        }
        # The log root's OCR text as an earlier or the current wait left it.
        function Set-RootOcrFixture {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
                Justification = 'Test helper: writes a fixture file under the test drive.')]
            param([string]$LogDir, [string]$Text, [datetime]$WrittenUtc)
            $null = New-Item -ItemType Directory $LogDir -Force
            $path = Join-Path $LogDir 'failure_ocr_vm-01.txt'
            Set-Content -LiteralPath $path -Value $Text
            [IO.File]::SetLastWriteTimeUtc($path, $WrittenUtc)
        }
    }
    It 'copies OCR text written since the failed step began' {
        $cycle = Join-Path $TestDrive 'ocr-fresh'
        $log = Join-Path $TestDrive 'ocr-fresh-log'
        $started = [DateTime]::UtcNow.AddMinutes(-2)
        Set-RootOcrFixture -LogDir $log -Text 'yuhost26 login:' -WrittenUtc $started.AddSeconds(90)
        $relative = Invoke-InEvidenceCycle -CycleFolder $cycle -LogDir $log -Action {
            Save-StepFailureEvidence -VMName 'vm-01' -Label 'step2-attempt1' -StepStartedUtc $started -Confirm:$false
        }
        (Get-Content -Raw -LiteralPath (Join-Path $cycle "$relative/failure_ocr.txt")).Trim() | Should -BeExactly 'yuhost26 login:'
    }
    It 'writes a one-line note in place of the text an earlier wait left' {
        $cycle = Join-Path $TestDrive 'ocr-stale'
        $log = Join-Path $TestDrive 'ocr-stale-log'
        $started = [datetime]::new(2026, 1, 2, 8, 5, 38, [DateTimeKind]::Utc)
        Set-RootOcrFixture -LogDir $log -Text 'start: subiquity/Install/install/curtin_install' -WrittenUtc ([datetime]::new(2026, 1, 2, 7, 44, 49, [DateTimeKind]::Utc))
        $relative = Invoke-InEvidenceCycle -CycleFolder $cycle -LogDir $log -Action {
            Save-StepFailureEvidence -VMName 'vm-01' -Label 'step18-attempt1' -StepStartedUtc $started -Confirm:$false
        }
        $lines = @(Get-Content -LiteralPath (Join-Path $cycle "$relative/failure_ocr.txt"))
        $lines.Count | Should -Be 1
        $lines[0] | Should -Not -Match 'curtin_install' -Because 'the earlier wait''s screen is not this attempt''s evidence'
        $lines[0] | Should -Match '^No OCR text from this attempt'
        $lines[0] | Should -Match '2026-01-02T07:44:49Z' -Because 'the note dates the file it did not copy'
        $lines[0] | Should -Match '2026-01-02T08:05:38Z'
        Test-Path -LiteralPath (Join-Path $log 'failure_ocr_vm-01.txt') | Should -BeTrue -Because 'the log root keeps its file for the failure record to judge'
    }
    It 'allows the two seconds of slack the failure record''s own check allows' {
        $cycle = Join-Path $TestDrive 'ocr-slack'
        $log = Join-Path $TestDrive 'ocr-slack-log'
        $started = [DateTime]::UtcNow.AddMinutes(-1)
        Set-RootOcrFixture -LogDir $log -Text 'Password:' -WrittenUtc $started.AddSeconds(-1)
        $relative = Invoke-InEvidenceCycle -CycleFolder $cycle -LogDir $log -Action {
            Save-StepFailureEvidence -VMName 'vm-01' -Label 'step3-attempt1' -StepStartedUtc $started -Confirm:$false
        }
        (Get-Content -Raw -LiteralPath (Join-Path $cycle "$relative/failure_ocr.txt")).Trim() | Should -BeExactly 'Password:'
    }
    It 'copies the text as found when no step start is known' {
        $cycle = Join-Path $TestDrive 'ocr-unbounded'
        $log = Join-Path $TestDrive 'ocr-unbounded-log'
        Set-RootOcrFixture -LogDir $log -Text 'earlier text' -WrittenUtc ([DateTime]::UtcNow.AddHours(-1))
        $relative = Invoke-InEvidenceCycle -CycleFolder $cycle -LogDir $log -Action {
            Save-StepFailureEvidence -VMName 'vm-01' -Label 'step4-attempt1' -Confirm:$false
        }
        (Get-Content -Raw -LiteralPath (Join-Path $cycle "$relative/failure_ocr.txt")).Trim() | Should -BeExactly 'earlier text'
    }
}

Describe 'Save-StepFailureEvidence keeps the serial console a cold restart would delete' {
    BeforeAll {
        function Invoke-InSerialCycle {
            param([string]$CycleFolder, [scriptblock]$Action)
            $saved = @{ Globals = (Save-YurunaTestGlobal -Name '__YurunaCycleFolder'); Environment = (Save-YurunaTestEnvironment -Name 'YURUNA_LOG_DIR') }
            try {
                Set-YurunaTestGlobal -Value @{ __YurunaCycleFolder = $CycleFolder }
                $env:YURUNA_LOG_DIR = Join-Path $CycleFolder 'log'
                $null = New-Item -ItemType Directory $env:YURUNA_LOG_DIR -Force
                & $Action
            } finally {
                Restore-YurunaTestGlobal -Saved $saved.Globals
                Restore-YurunaTestEnvironment -Saved $saved.Environment
            }
        }
        # The attempt's vm-diagnostics.json with its times kept as the text they
        # were written with: ConvertFrom-Json turns ISO text into dates unless
        # told not to (-DateKind String, PowerShell 7.5 and later).
        $script:StringDates = @{}
        if ((Get-Command -Name ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $script:StringDates.DateKind = 'String' }
        function Read-AttemptDiagnostic {
            param([string]$Folder)
            $stringDates = $script:StringDates
            [IO.File]::ReadAllText((Join-Path $Folder 'vm-diagnostics.json')) | ConvertFrom-Json -AsHashtable @stringDates
        }
        $script:SerialText = "[    2.335000] Booting Linux on physical CPU 0x0000000000 [0x512f0010]`n[   59.952000] systemd-logind[1]: New session '2' of user 'testuser'.`n"
        $script:SerialWrittenUtc = [datetime]::new(2026, 1, 2, 9, 55, 22, [DateTimeKind]::Utc)
    }
    BeforeEach {
        # The Hyper-V driver's verb and the failure path's kernel reading, as
        # the evidence writer finds them by name.
        . (Get-Module Test.Log) {
            $script:SerialFixture = @{ Path = $null; KernelReads = [Collections.Generic.List[string]]::new() }
            function Get-VMSerialCaptureLogPath {
                param([string]$VMName)
                $null = $VMName
                return $script:SerialFixture.Path
            }
            function Save-SerialConsoleKernelFault {
                param([string]$OutputDirectory)
                $script:SerialFixture.KernelReads.Add($OutputDirectory)
            }
        }
    }
    AfterEach {
        . (Get-Module Test.Log) {
            Remove-Item -LiteralPath function:\Get-VMSerialCaptureLogPath, function:\Save-SerialConsoleKernelFault -ErrorAction SilentlyContinue
            Remove-Variable -Name SerialFixture -Scope Script -ErrorAction SilentlyContinue
        }
    }
    It 'copies the live capture while its reader still holds it, keeps its write time, and reads the kernel''s reports from the copy' {
        $capture = Join-Path $TestDrive 'temp/yuruna-serial-vm-01.log'
        $null = New-Item -ItemType Directory (Split-Path -Parent $capture) -Force
        [IO.File]::WriteAllText($capture, $script:SerialText)
        [IO.File]::SetLastWriteTimeUtc($capture, $script:SerialWrittenUtc)
        & (Get-Module Test.Log) { param($p) $script:SerialFixture.Path = $p } $capture
        $cycle = Join-Path $TestDrive 'serial-kept'
        # Held open for appending with the sharing the reader job uses.
        $reader = [IO.FileStream]::new($capture, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
        try {
            $relative = Invoke-InSerialCycle -CycleFolder $cycle -Action {
                Save-StepFailureEvidence -VMName 'vm-01' -Label 'step18-attempt1' -Confirm:$false -DiagnosticRecord @{
                    vmName = 'vm-01'; hostPlatform = 'host.windows.hyper-v'; architecture = 'Arm64'; vmState = 'running'; captureStartupSnapshot = $true }
            }
        } finally { $reader.Dispose() }
        $relative | Should -Be 'vm-01/failed_step18-attempt1'
        $kept = Join-Path $cycle "$relative/serial-console.log"
        [IO.File]::ReadAllText($kept) | Should -BeExactly $script:SerialText
        [IO.File]::GetLastWriteTimeUtc($kept) | Should -Be $script:SerialWrittenUtc -Because 'the copy dates the console''s last byte'
        @(& (Get-Module Test.Log) { $script:SerialFixture.KernelReads }) | Should -Be @((Join-Path $cycle $relative))
        Test-Path -LiteralPath (Join-Path $cycle "$relative/vm-diagnostics.json") | Should -BeTrue
        $outcome = (Read-AttemptDiagnostic -Folder (Join-Path $cycle $relative)).serialCapture
        $outcome.written | Should -BeTrue
        $outcome.reason | Should -BeExactly 'copied'
        $outcome.bytes | Should -Be ([Text.Encoding]::UTF8.GetByteCount($script:SerialText))
        $outcome.lastByteUtc | Should -BeExactly $script:SerialWrittenUtc.ToString('o', [Globalization.CultureInfo]::InvariantCulture) -Because 'the record dates the console''s last byte as the step''s kernel reading does'
    }
    It 'keeps no serial copy for <Case>, and records the outcome' -ForEach @(
        @{ Case = 'a retry that restarts nothing'; Snapshot = $false; Content = 'boot text'; Recorded = 'null' }
        @{ Case = 'an empty capture'; Snapshot = $true; Content = ''; Recorded = '{"written":false,"reason":"empty","bytes":0,"lastByteUtc":null}' }
        @{ Case = 'a reader that made no file'; Snapshot = $true; Content = $null; Recorded = '{"written":false,"reason":"no-capture-file","bytes":0,"lastByteUtc":null}' }
    ) {
        $capture = Join-Path $TestDrive "temp/yuruna-serial-$([guid]::NewGuid().ToString('N')).log"
        $null = New-Item -ItemType Directory (Split-Path -Parent $capture) -Force
        if ($null -ne $Content) {
            [IO.File]::WriteAllText($capture, $Content)
            & (Get-Module Test.Log) { param($p) $script:SerialFixture.Path = $p } $capture
        }
        $cycle = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $relative = Invoke-InSerialCycle -CycleFolder $cycle -Action {
            Save-StepFailureEvidence -VMName 'vm-01' -Label 'step2-attempt1' -Confirm:$false -DiagnosticRecord @{
                vmName = 'vm-01'; hostPlatform = 'host.windows.hyper-v'; captureStartupSnapshot = $Snapshot; consoleSecondOpinion = @{ Verdict = 'guest-static' } }
        }
        $relative | Should -Be 'vm-01/failed_step2-attempt1'
        Test-Path -LiteralPath (Join-Path $cycle "$relative/serial-console.log") | Should -BeFalse
        @(& (Get-Module Test.Log) { $script:SerialFixture.KernelReads }).Count | Should -Be 0
        $outcome = (Read-AttemptDiagnostic -Folder (Join-Path $cycle $relative)).serialCapture
        (ConvertTo-Json -InputObject $outcome -Compress) | Should -BeExactly $Recorded -Because 'a folder without the copy says why it has none'
    }
    It 'keeps no serial copy on a host that names no live capture' {
        . (Get-Module Test.Log) { Remove-Item -LiteralPath function:\Get-VMSerialCaptureLogPath -ErrorAction SilentlyContinue }
        $cycle = Join-Path $TestDrive 'serial-no-verb'
        $relative = Invoke-InSerialCycle -CycleFolder $cycle -Action {
            Save-StepFailureEvidence -VMName 'vm-01' -Label 'step2-attempt1' -Confirm:$false -DiagnosticRecord @{ vmName = 'vm-01'; hostPlatform = 'host.ubuntu.kvm'; captureStartupSnapshot = $true }
        }
        @(Get-ChildItem -LiteralPath (Join-Path $cycle $relative) -Name) | Should -Be @('vm-diagnostics.json')
        (Read-AttemptDiagnostic -Folder (Join-Path $cycle $relative)).serialCapture | Should -BeNullOrEmpty -Because 'a host without a live capture records nothing'
    }
    It 'keeps the attempt''s other evidence when the capture cannot be read' {
        $unreadable = Join-Path $TestDrive 'temp/a-folder-not-a-capture'
        $null = New-Item -ItemType Directory $unreadable -Force
        & (Get-Module Test.Log) { param($p) $script:SerialFixture.Path = $p } $unreadable
        $cycle = Join-Path $TestDrive 'serial-unreadable'
        $relative = Invoke-InSerialCycle -CycleFolder $cycle -Action {
            Save-StepFailureEvidence -VMName 'vm-01' -Label 'step2-attempt1' -Confirm:$false -DiagnosticRecord @{ vmName = 'vm-01'; hostPlatform = 'host.windows.hyper-v'; captureStartupSnapshot = $true }
        }
        $relative | Should -Be 'vm-01/failed_step2-attempt1'
        Test-Path -LiteralPath (Join-Path $cycle "$relative/vm-diagnostics.json") | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $cycle "$relative/serial-console.log") | Should -BeFalse
        $outcome = (Read-AttemptDiagnostic -Folder (Join-Path $cycle $relative)).serialCapture
        $outcome.written | Should -BeFalse
        $outcome.reason | Should -Not -BeNullOrEmpty
        $outcome.reason | Should -Not -BeIn @('copied', 'empty', 'no-capture-file') -Because 'the reason is the error that stopped the copy'
        $outcome.reason | Should -Match 'a-folder-not-a-capture' -Because 'the error names what could not be read'
    }
}

Describe 'A sealed cycle folder names the records it is missing' {
    It 'finds nothing missing in a complete folder' {
        $folder = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path (Join-Path $folder 'vm1') -Force
        Set-Content -LiteralPath (Join-Path $folder 'cycle.events.ndjson') -Value '{"event":"cycle_end"}'
        Set-Content -LiteralPath (Join-Path $folder 'vm1/last_failure.json') -Value '{}'
        @(Get-CycleTelemetryGap -CycleFolder $folder -Outcome fail).Count | Should -Be 0
    }
    It 'names an empty or absent event stream, and a failed cycle with no failure record' {
        $folder = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $folder -Force
        @(Get-CycleTelemetryGap -CycleFolder $folder -Outcome pass) | Should -Be @('cycle.events.ndjson')
        New-Item -ItemType File -Path (Join-Path $folder 'cycle.events.ndjson') -Force | Out-Null
        @(Get-CycleTelemetryGap -CycleFolder $folder -Outcome fail) | Should -Be @('cycle.events.ndjson', 'last_failure.json')
        Set-Content -LiteralPath (Join-Path $folder 'failures.json') -Value '{}'
        Set-Content -LiteralPath (Join-Path $folder 'cycle.events.ndjson') -Value '{}'
        @(Get-CycleTelemetryGap -CycleFolder $folder -Outcome fail).Count | Should -Be 0 -Because 'the cycle failure index is a record of what failed'
    }
    It 'is checked and recorded before the manifest seals the folder' {
        $src = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'Test.Log.psm1')
        $check = $src.IndexOf('$telemetryGaps = @(Get-CycleTelemetryGap -CycleFolder $global:__YurunaCycleFolder -Outcome $Outcome)', [StringComparison]::Ordinal)
        $manifest = $src.IndexOf('Write-CycleManifest -CycleFolder $global:__YurunaCycleFolder -Confirm:$false', $check, [StringComparison]::Ordinal)
        $check | Should -BeGreaterThan 0
        $manifest | Should -BeGreaterThan $check -Because 'telemetry_gaps.json must be in the manifest it describes'
        $src | Should -Match "'telemetry_gaps\.json'\s+\{ 'telemetry-gaps'; break \}"
    }
}
