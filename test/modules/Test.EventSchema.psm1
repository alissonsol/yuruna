<#PSScriptInfo
.VERSION 2026.12.14
.GUID 42d40efa-2d27-4f91-93ff-3707aaa44c6b
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna telemetry schema ndjson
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
    Schema validator for cycle.events.ndjson records, applied at the
    emit site so drift is caught before it lands on disk.

.DESCRIPTION
    Every NDJSON record goes through Send-CycleEventSafely in
    Test.Log.psm1. Without validation, a typo in a field name
    (`stpNumber` instead of `stepNumber`) or a bad type
    (`stepNumber = "5"` instead of int 5) lands in the stream and
    only surfaces when a downstream consumer's joins start returning
    zero rows. The validator catches both classes immediately:

      * Required fields missing -> the event is malformed at the source
      * Typed fields with wrong type -> the consumer's schema-on-read
        will reject silently; we surface here loudly.

    Policy: NEVER REJECT a bad record. The cycle never fails because
    its telemetry was malformed. On a violation, the validator:

      1. Logs a Write-Warning naming the bad fields + event type.
      2. Emits a synthetic `schema_violation` NDJSON event carrying
         the violation list + the offending record's `event` name
         (NOT the full payload, to avoid duplicating the suspect data
         in two places on disk).

    Both writes go through Write-CycleNdjsonEvent so a consumer that
    polls cycle.events.ndjson sees:

      {"event":"schema_violation","violations":[...],"badEvent":"step_end"}
      {"event":"step_end","stpNumber":5,...}     <-- the original, as-emitted

    Schema scope: cross-cutting envelope fields only (timestamp +
    event, plus per-cycle correlation keys). Event-specific payload
    fields (durationMs, actionVerb, etc.) are typed when present but
    optional -- this keeps the schema small and lets new events add
    fields without a schema migration.
#>

# The canonical FailureClass/Severity enums live in the leaf taxonomy module so
# a new class lands in exactly one place. This validator derives its enum
# mirrors from it; the Register-SequenceAction ValidateSet keeps a guarded
# literal copy only because a ValidateSet attribute arg must be a constant
# expression.
Import-Module (Join-Path $PSScriptRoot 'Test.FailureTaxonomy.psm1') -Force -DisableNameChecking -Global

# Required envelope fields. Every NDJSON record MUST carry these or
# the entire row is unparseable by a streaming consumer.
$script:RequiredField = @('timestamp', 'event')

# Per-field type expectations. Keys are field names; values declare
# the expected type ('string', 'int', 'bool', 'array', 'int-or-null',
# 'hashtable'). Fields absent from this table are accepted as-is
# (event-specific payload fields don't need to enroll).
$script:TypedField = @{
    timestamp           = 'string'
    event               = 'string'
    cycleStartTimeUtc       = 'string'
    runID               = 'string'
    cycleFolder         = 'string'
    cycleNumber         = 'int'
    stepNumber          = 'int'
    totalSteps          = 'int'
    actionVerb          = 'string'
    ok                  = 'bool'
    durationMs          = 'int-or-null'
    failureClass        = 'string'
    severity            = 'string'
    suggestedRecoveries = 'array'
    # The verb registry's own registration, carried on a step row that failed:
    # what the verb WOULD call a failure of itself, never a reading of this one.
    # Same value space as the three above, so the enum check follows them here.
    verbDefaultFailureClass        = 'string'
    verbDefaultSeverity            = 'string'
    verbDefaultSuggestedRecoveries = 'array'
    vmName              = 'string'
    guestKey            = 'string'
    hostPlatform            = 'string'
    action              = 'string'
    description         = 'string'
    sequenceName        = 'string'
    sequencePath        = 'string'
    classificationSource = 'string'
    reproCommand        = 'string'
    causeOcrTail        = 'string'
    causePatternsSought = 'array'
    causeInstallerStage = 'string'
    causeInstallerStageUnchangedSeconds = 'int'
    causeBlankScreenSeconds = 'int'
    causeGuestLivelocked = 'bool'
    causeGuestLivelockedSeconds = 'int'
    causeVmState        = 'string'
    causeVmStateWaitedSeconds = 'int'
    causeLauncherRejection = 'string'
    causeAptIndexMismatch = 'string'
    causeAptUpdateStall = 'string'
    # The nested run a host action's stage failed in, on that stage's infra event.
    nestedNode          = 'string'
    causeInstallerFailure = 'string'
    causeLoginEcho      = 'string'
    causeHostInputFault = 'string'
    causeGuestKernelFault = 'string'
    causeHostAddressChange = 'string'
    # The kind of a page step's causeDetail.web; '' for any other step.
    causeWeb            = 'string'
    firstGuestSilenceUtc = 'string'
    firstGuestSilenceSource = 'string'
    staleEvidence       = 'array'
    error               = 'string'
    reason              = 'string'
    pid                 = 'int'
    hostname            = 'string'
    handler             = 'string'
    snapshotId          = 'string'
    # The cycle-start VM sweep's record of what it is about to delete
    # (leftover_vms_found): one {name, state, uptimeSeconds, createdUtc,
    # stoppedByAdmission} per VM.
    leftoverVms         = 'array'
    leftoverVmCount     = 'int'
    runnerState         = 'string'
    fromState           = 'string'
    toState             = 'string'
    # The startup recovery's account of a cycle whose runner was ended from outside
    # (host_restart, runner_ended_by_signal): what ended it (signal or
    # host-restart), the signal the runner's exit record named and when, how
    # long the host then ran without a runner, how the runner was
    # started, and the Windows build on each side of a restart; and why
    # boot_recovery_completed carries no previousRunner.
    endedBy             = 'string'
    signal              = 'string'
    signalAtUtc         = 'string'
    silentSeconds       = 'int'
    terminalProgram     = 'string'
    sshSession          = 'bool'
    osBuildBefore       = 'string'
    osBuildAfter        = 'string'
    previousRunnerAbsent = 'string'
    # Retry telemetry (the retry_attempt / retry_recovered / retry_exhausted
    # events from the three retry stacks: the bash lib via the SSH-marker path,
    # Yuruna.Retry, and the sequence retry verb). basis says why a failed
    # attempt ended a retry as a success (already-applied).
    stack               = 'string'
    attempt             = 'int'
    maxAttempts         = 'int'
    basis               = 'string'
    # A guest retry's record, published by the host with origin 'guest': the
    # URL a curl or wget wrapper fetched (scheme, host and path), the status
    # its re-probe got (0 for no answer), and the seconds since the call's
    # first attempt against its window. causeRetryExhausted lifts the last
    # guest retry that gave up during a failed step onto
    # remediation_recommended.
    origin              = 'string'
    url                 = 'string'
    httpStatus          = 'int'
    elapsedSeconds      = 'int'
    windowSeconds       = 'int'
    causeRetryExhausted = 'hashtable'
    configuredMaxAttempts = 'int'
    permittedMaxAttempts = 'int'
    retrySuppressionReason = 'string'
    guestLivelocked     = 'bool'
    guestLivelockedSeconds = 'int'
    # A sequence retry attempt's processors as its wait last read them, null
    # when no host recording read them, and the installer stage its OCR showed.
    stormedProcessors   = 'array'
    noInterruptsServicedProcessors = 'array'
    longestNoInterruptsServicedSeconds = 'int-or-null'
    installerStage      = 'string'
    installerStageUnchangedSeconds = 'int'
    # Warm resume. resumeFromStep is the step actually restarted; checkpointStep
    # and rewoundSteps appear only when that differs from the recorded
    # checkpoint, i.e. when the resume was pulled back to a restore boundary and
    # work was deliberately replayed.
    resumeFromStep      = 'int'
    checkpointStep      = 'int'
    rewoundSteps        = 'int'
    # Operator holds (sequence_paused / sequence_resumed, and the cycle-boundary
    # pair). These share heldSeconds with the lab-health gate below -- both
    # measure a hold, and one type for one name is what keeps a consumer's
    # schema-on-read working across the two.
    pauseScope          = 'string'
    requestedAtUtc      = 'string'
    label               = 'string'
    transient           = 'bool'
    permanent           = 'bool'
    sleepSeconds        = 'int-or-null'
    exitCode            = 'int'
    # Lab-health gate. `areas` is the list of extension areas the record is
    # about; `armed` says the gate had seen them healthy, which is what
    # separates a hold from a service that was never there.
    fromVerdict         = 'string'
    toVerdict           = 'string'
    areas               = 'array'
    armed               = 'bool'
    attempts            = 'int'
    heldSeconds         = 'int'
    releasedBy          = 'string'
    # Provenance carried on the cycle-boundary opening event: the same
    # {sha, repoUrl} array status.json publishes, framework entry first.
    gitCommits          = 'array'
    # The runner's PowerShell release on the same event, as $PSVersionTable
    # prints it.
    runnerPowerShellVersion = 'string'
    # boot_recovery_completed: one { name, recordedAtUtc, fileWrittenAtUtc }
    # record per pause or lab-hold flag the sweep cleared.
    clearedPauseFlags   = 'array'
    # A host stage that could measure the machine it failed on states what that
    # machine held: physical memory available, and the system commit charge
    # against its limit. Byte counts are Int64 and enroll under 'int', which
    # accepts [long] as well as [int].
    hostAvailableMb          = 'int'
    hostCommittedBytes       = 'int'
    hostCommitLimitBytes     = 'int'
    hostCommitAvailableBytes = 'int'
    # An event raised outside a cycle reaches the stream through the pending
    # queue, which names it so a consumer can drop a copy delivered twice.
    eventId                  = 'string'
}

# FailureClass / Severity enums, sourced from the canonical Test.FailureTaxonomy
# module (not redeclared here). A failureClass value outside this set is flagged
# because every downstream consumer (last_failure.json schema v2, the remediation
# dispatcher) routes on the enum and a typo would silently fall through to
# 'unknown'.
$script:FailureClassEnum = Get-FailureClassEnum
$script:SeverityEnum     = Get-SeverityEnum

# Runner fault classes -- kept in sync with RunnerFaultClassEnum in
# Test.RecoveryContract.psm1, which loads after this module. A runner_fault
# event carries the class status.json publishes, and the runner names some of
# its own faults outside the shared taxonomy; on that event alone they are
# valid values of failureClass.
$script:RunnerFaultClassEnum = @(
    'config_gate_failed', 'inner_exited', 'outcome_unrecorded', 'vm_admission_occupied',
    'vm_admission_unknown', 'preamble_stall', 'cycle_killed', 'cycle_spawn_failed'
)

# Runner-state enum mirror -- kept in sync with the StateEnum in
# Test.RunnerState.psm1's $script:StateEnum. A value outside this
# set on `runnerState` / `fromState` / `toState` is flagged because
# downstream consumers (state-machine dashboards, watchdog logic)
# branch on the enum and would silently mis-classify on drift.
$script:RunnerStateEnum = @(
    'idle', 'cycle-start', 'in-cycle', 'cycle-end', 'fault', 'paused'
)

function Get-CycleEventSchemaViolation {
    <#
    .SYNOPSIS
        Validate a single NDJSON event record. Returns the violations
        as an array of strings (empty when the record passes).
    .DESCRIPTION
        Checks (a) required fields present, (b) typed fields match
        expected types, (c) enum-valued fields (failureClass, severity)
        match the canonical set. Unknown fields are accepted -- the
        schema is intentionally OPEN so a new event type can introduce
        fields without amending this file in lockstep.
    .OUTPUTS
        [string[]] Empty array when the record is valid; otherwise one
        line per violation, formatted for Write-Warning consumption.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][hashtable]$Record
    )
    $violations = @()
    foreach ($req in $script:RequiredField) {
        if (-not $Record.Contains($req)) {
            $violations += "missing required field '$req'"
        }
    }
    foreach ($key in $Record.Keys) {
        if (-not $script:TypedField.ContainsKey($key)) { continue }
        $expected = $script:TypedField[$key]
        $value    = $Record[$key]
        $ok = switch ($expected) {
            'string'       { $value -is [string] }
            'int'          { ($value -is [int]) -or ($value -is [long]) }
            'bool'         { $value -is [bool] }
            # See https://yuruna.link/4213a0b3-0054
            'array'        { ($null -eq $value) -or ($value -is [array]) -or ($value -is [System.Collections.IList]) }
            'hashtable'    { $value -is [System.Collections.IDictionary] }
            'int-or-null'  { ($null -eq $value) -or ($value -is [int]) -or ($value -is [long]) }
            default        { $true }
        }
        if (-not $ok) {
            $actual = if ($null -eq $value) { 'null' } else { $value.GetType().Name }
            $violations += "field '$key' expected $expected but got $actual"
        }
    }
    # Checked by value space, not by key: a verb's registered default is drawn
    # from the same enum as a classified one, and only the name says which is
    # which -- so a typo in the registry has to be caught under either name.
    foreach ($classField in @('failureClass', 'verbDefaultFailureClass')) {
        if ($Record.Contains($classField) -and ($Record[$classField] -is [string])) {
            $classEnum = $script:FailureClassEnum
            if ($classField -eq 'failureClass' -and [string]$Record['event'] -ceq 'runner_fault') { $classEnum = $classEnum + $script:RunnerFaultClassEnum }
            if (-not ($classEnum -contains [string]$Record[$classField])) {
                $violations += "$classField '$($Record[$classField])' is not in the canonical enum"
            }
        }
    }
    foreach ($severityField in @('severity', 'verbDefaultSeverity')) {
        if ($Record.Contains($severityField) -and ($Record[$severityField] -is [string])) {
            if (-not ($script:SeverityEnum -contains [string]$Record[$severityField])) {
                $violations += "$severityField '$($Record[$severityField])' is not one of: $($script:SeverityEnum -join ', ')"
            }
        }
    }
    foreach ($stateField in @('runnerState', 'fromState', 'toState')) {
        if ($Record.Contains($stateField) -and ($Record[$stateField] -is [string])) {
            if (-not ($script:RunnerStateEnum -contains [string]$Record[$stateField])) {
                $violations += "$stateField '$($Record[$stateField])' is not one of: $($script:RunnerStateEnum -join ', ')"
            }
        }
    }
    return $violations
}

function Get-CycleEventSchemaDescriptor {
    <#
    .SYNOPSIS
        Returns the live schema definition as a hashtable. Read-only
        contract for dashboards / CI / introspection tooling that
        wants to know which fields are required and what the typed
        contract is, without re-deriving it from Get-CycleEventSchemaViolation's
        switch.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    return @{
        RequiredField        = @($script:RequiredField)
        TypedField           = $script:TypedField.Clone()
        FailureClassEnum     = @($script:FailureClassEnum)
        SeverityEnum         = @($script:SeverityEnum)
        RunnerStateEnum      = @($script:RunnerStateEnum)
        RunnerFaultClassEnum = @($script:RunnerFaultClassEnum)
    }
}

Export-ModuleMember -Function Get-CycleEventSchemaViolation, Get-CycleEventSchemaDescriptor
