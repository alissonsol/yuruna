# Runner lifecycle state

Trace the resident runner, a guest VM and the recovery decisions that determine what runs next.

| What happened? | Follow the decision |
| --- | --- |
| A worker exited | [Persistent states](#persistent-outer-lifecycle) / [Cycle outcome](#cycle-outcome) |
| A guest restarted | [Provisioning](#vm-provisioning) / [Login retry](#startup-login-retry) / [Warm resume](#warm-resume) |
| A VM remains | [Cleanup](#validation-and-cleanup) / [Diagnostic hold](#durable-diagnostic-preservation) |
| Progress stopped | [Operator controls](#pause-restart-and-cancellation) / [Watchdog](#watchdog) / [Cycle guard](#resident-cycle-guard) |
| The host needs attention | [Recovery and repair](#recovery-and-host-repair) / [Host update](#host-update) |

## Persistent outer lifecycle

[Start-Runner](../../test/Start-Runner.ps1) launches
[Start-TestRunner](../../test/Start-TestRunner.ps1) in a separate PowerShell
process. After admission and configuration checks the resident supervisor
initializes `runner.state.json`. Each ordinary dispatch starts a
[cycle worker](../../test/modules/Invoke-CycleWorker.ps1), which arms the
[watchdog](#watchdog) and launches an
[inner runner](../../test/modules/Invoke-TestRunnerInnerLoop.ps1) for guest work.
The three processes share the [runtime directory](../../test/modules/Test.YurunaDir.psm1)
named by `YURUNA_RUNTIME_DIR`.

Only the six states in the [transition table](../../test/modules/Test.RunnerState.psm1)
persist. The arrows show all permitted pairs with examples from the
[outer loop](../../test/modules/Test.RunnerOuterLoop.psm1) and
[diagnostic hold](#durable-diagnostic-preservation). Later diagrams expand
individual decisions. State IDs use underscores so Mermaid can
parse the transitions. Labels preserve the on-disk spelling.

```mermaid
stateDiagram-v2
    state "cycle-start" as cycle_start
    state "in-cycle" as in_cycle
    state "cycle-end" as cycle_end
    [*] --> idle
    idle --> cycle_start: Dispatch
    idle --> fault: Preserved guest
    cycle_start --> in_cycle: Launch inner
    cycle_start --> paused: Pool, gate, pull
    cycle_start --> fault: Archive full
    in_cycle --> cycle_end: Pass, degraded, held
    in_cycle --> fault: Failure or timeout
    cycle_end --> idle: Close cycle
    fault --> paused: Backoff or inspection
    fault --> idle: Recovery applied
    paused --> idle: Hold released
    paused --> cycle_start: Recheck pool
```

The state writer records each transition and emits a
`runner_state_transition` event for [pool telemetry](03-data-flows.md#pool-telemetry).
An unexpected pair produces a warning but still reaches disk. At startup,
an unfinished run can produce synthetic transitions through `fault` to
`idle`. [Session and exit records](../../test/modules/Test.SingleInstance.psm1)
preserve process, signal and boot evidence separately.

The supervisor handles an exception escaping the outer loop as `script_error`.
It stops an owned orphan worker and retries after 30 seconds. Further escapes
within an hour double the delay up to 15 minutes. See the
[runner operating guide](../runner-outer-loop.md).

## Cycle outcome

The [worker](../../test/modules/Invoke-CycleWorker.ps1) publishes
`runner.cycle.outcome.json` before it exits. The
[resident](../../test/modules/Test.RunnerOuterLoop.psm1) then checks the
[record](../../test/modules/Test.RecoveryContract.psm1) against the generation
it assigned to this dispatch. A zero process exit alone cannot establish a
pass. This diagram follows an ordinary worker exit. The [resident cycle guard](#resident-cycle-guard)
can also stop the worker itself.

```mermaid
stateDiagram-v2
    state "Validate record" as read_cycle_outcome_record
    state "Use recorded outcome" as from_record
    state "Check early exit" as test_yuruna_cycle_aborted
    state "cycle-aborted" as cycle_aborted
    state "outcome-unrecorded" as outcome_unrecorded
    [*] --> read_cycle_outcome_record: Worker exited
    read_cycle_outcome_record --> from_record: Valid and current
    read_cycle_outcome_record --> test_yuruna_cycle_aborted: Missing, malformed, stale
    from_record --> [*]: Apply recorded result
    test_yuruna_cycle_aborted --> cycle_aborted: Early nonzero exit
    test_yuruna_cycle_aborted --> outcome_unrecorded: Other exit
    cycle_aborted --> [*]: Retry after delay
    outcome_unrecorded --> [*]: Record infrastructure fault
```

- A valid record supplies `outcome`, integer `exitCode` and matching
  `cycleGeneration`. A completed cycle with a skipped guest and no failures
  exits `75`. This degraded result returns to `idle` without a failure
  pause and leaves recovery budgets unchanged.
- Without a valid record, a nonzero exit in under 30 seconds counts as an
  aborted cycle. Otherwise the resident reports an unrecorded outcome,
  keeping a nonzero exit code or replacing zero with `70`. It tries to keep
  a rejected file as `runner.cycle.outcome.rejected.json` for diagnosis.
- Two consecutive unrecorded or aborted attempts on the same revision can
  trigger a framework update by the resident.
- A pool drain stops dispatch. [Invoke-TestProject](../../test/Invoke-TestProject.ps1) uses the same
  dispatch once with framework pulls disabled and returns `2` when controls
  prevent a verdict.

## VM provisioning

The [inner entry point](../../test/modules/Invoke-TestRunnerInnerLoop.ps1)
checks admission, networking and cache availability. The
[cycle body](../../test/modules/Test.RunnerInnerLoop.psm1) checks hypervisor
control and [OCR readiness](../../test/modules/Test.OcrEngine.psm1).
The [planner](../../test/modules/Test.SequencePlanner.psm1) expands each
supported guest's prerequisites into startup and workload sequences.
A plan error records `plan_invalid` before any guest starts.

[Quarantine](../../test/modules/Test.GuestQuarantine.psm1) can exclude a guest
before [image preparation](03-data-flows.md#download-agent-and-shared-images).
A failed refresh can use an existing image. A guest without a usable image
records a `GetImage` failure.

For each admitted guest, `Invoke-GuestProvisionIteration` removes a
same-name remnant and calls the [loaded driver](../../test/modules/Test.HostBootstrap.psm1)
through the [host contract](../../host/Yuruna.Host.Contract.psm1).
[Start-GuestOS](../../test/modules/Test.Start-GuestOS.psm1) runs the selected
startup sequences. `New-VM.Resource` is the runner's `Wait-VMRunning` check.

```mermaid
stateDiagram-v2
    state "New-VM" as new_vm
    state "Start-VM" as start_vm
    state "Start-GuestOS" as start_guest_os
    state "New-VM.Resource" as new_vm_resource
    state "Handle guest failure" as complete_guest_step_failure
    [*] --> new_vm
    new_vm --> start_vm: Created
    start_vm --> start_guest_os: Boot initiated
    start_guest_os --> new_vm_resource: Passed or skipped
    new_vm_resource --> [*]: Begin validation
    new_vm --> complete_guest_step_failure: Creation failed
    start_vm --> complete_guest_step_failure: Boot failed
    start_guest_os --> complete_guest_step_failure: Sequence failed
    new_vm_resource --> complete_guest_step_failure: Readiness timeout
    complete_guest_step_failure --> new_vm: Eligible kernel stall
    complete_guest_step_failure --> [*]: Apply failure policy
```

A [`guest_kernel_stalled` result](../../test/modules/Test.FailureTaxonomy.psm1)
during startup or workload execution permits **one fresh build per guest**
if the cycle was otherwise passing and `stopOnFailure` is off. The handler
copies evidence, removes the stalled VM and clears remembered addresses
before repeating `New-VM`. A [login retry](#startup-login-retry) keeps the VM.
A [warm resume](#warm-resume) repeats eligible workload steps.

Three startup paths explain why a guest can appear to stop during boot.

- If a guest ignores a requested shutdown and forced fallback is off,
  `Start-GuestOS` fails as `vm_not_stopped`. With `forceOnTimeout` enabled,
  the [handler](../../test/modules/Test.SequenceHandler.psm1) can force a
  power-off, record a degradation and continue.
- The UTM installer sequence for [Ubuntu 24](../../test/sequences/start.guest.ubuntu.server.24.macos.utm.yml)
  and [Ubuntu 26](../../test/sequences/start.guest.ubuntu.server.26.macos.utm.yml)
  expects the installer to power off on its own before a cold start.
  Under `installPowerOff` a timeout is `provisioning_failure`. A recognized
  installer error can fail sooner. See the [failure classification](../../test/modules/Test.SequenceFailureState.psm1).
- SSH startup for [Ubuntu 24](../../test/sequences/start.guest.ubuntu.server.24.ssh.yml)
  and [Ubuntu 26](../../test/sequences/start.guest.ubuntu.server.26.ssh.yml)
  confirms autoinstall by keyboard, waits for SSH and handles the initial
  password change. A shell command verifies the login before the sequence
  saves the password.

## Startup login retry

The [Ubuntu 24](../../test/sequences/start.guest.ubuntu.server.24.yml)
and [Ubuntu 26](../../test/sequences/start.guest.ubuntu.server.26.yml)
console sequences opt into `restartVmBeforeRetry: coldPowerCycle`.
The [retry handler](../../test/modules/Test.SequenceHandler.psm1) checks
the host and step shape first. It can restart the **same VM** only with
attempts left, saved evidence and an eligible prompt wait.

```mermaid
stateDiagram-v2
    state "Check restart policy" as test_sequence_cold_power_cycle_policy
    state "Run login attempt" as invoke_step_block
    state "Save attempt evidence" as save_step_failure_evidence
    state "Cold power cycle" as invoke_sequence_cold_power_cycle
    state "Optional recovery steps" as steps_after_vm_restart
    [*] --> test_sequence_cold_power_cycle_policy
    test_sequence_cold_power_cycle_policy --> [*]: Refused
    test_sequence_cold_power_cycle_policy --> invoke_step_block: Allowed
    invoke_step_block --> [*]: Passed
    invoke_step_block --> save_step_failure_evidence: Failed
    save_step_failure_evidence --> [*]: Suppressed or exhausted
    save_step_failure_evidence --> invoke_sequence_cold_power_cycle: Restart permitted
    invoke_sequence_cold_power_cycle --> [*]: Restart unconfirmed
    invoke_sequence_cold_power_cycle --> steps_after_vm_restart: Console refreshed
    steps_after_vm_restart --> invoke_step_block: Ready
    steps_after_vm_restart --> [*]: Recovery failed
```

A matched failure pattern or console flood suppresses this retry. The
[power cycle](03-data-flows.md#startup-stall-cold-restart) must confirm
stopped and running states and reconnect the console before
`stepsAfterVmRestart` can run. See the
[retry parameters](../test-sequences.md#428e4df6-001c).

## Validation and cleanup

The [guest iteration](../../test/modules/Test.RunnerInnerLoop.psm1) can
compare screenshots and run [workload sequences](../../test/modules/Test.Start-GuestWorkload.psm1).
Both checks are optional. The failure handler can return to
[provisioning](#vm-provisioning), preserve the VM or continue to another
guest. A passing guest must stop before the next one starts.

```mermaid
stateDiagram-v2
    state "Optional screenshots" as screenshots
    state "Optional workload" as start_guest_workload
    state "Handle guest failure" as complete_guest_step_failure
    state "Stop and remove" as remove_vm
    state "Record cleanup failure" as write_cycle_infra_failure
    [*] --> screenshots
    screenshots --> start_guest_workload: Passed or skipped
    screenshots --> complete_guest_step_failure: Mismatch
    start_guest_workload --> start_guest_workload: Optional warm resume
    start_guest_workload --> complete_guest_step_failure: Failed
    start_guest_workload --> remove_vm: Passed or skipped
    complete_guest_step_failure --> [*]: Continue, rebuild, preserve
    remove_vm --> [*]: Guest stopped
    remove_vm --> write_cycle_infra_failure: Still running
    write_cycle_infra_failure --> [*]: Stop guest loop
```

On success the runner attempts DHCP release, calls `Stop-VM -Force` and
removes the VM. It retries removal once if the VM still runs. A survivor
ends the guest loop with `provisioning_failure` at `Cleanup`. On a step
failure, `Complete-GuestStepFailure` copies artifacts before returning to
the guest loop. By default it removes the guest and continues.

## Warm resume

When a workload fails, the [inner runner](../../test/modules/Test.RunnerInnerLoop.psm1)
checks for a host network fault before considering a retry. The
[checkpoint reader](../../test/modules/Test.WarmResume.psm1) reads
`last_failure.json`, rejects stale failures and checks that the recorded
sequence belongs to this workload. The [class table](../../test/modules/Test.FailureTaxonomy.psm1)
allows a transient `network_timeout`, for example, but excludes
`host_network_degraded` and `web_step_failed`.

```mermaid
stateDiagram-v2
    state "Check checkpoint" as get_warm_resume_decision
    state "Choose replay step" as resolve_warm_resume_replay_plan
    state "Run workload" as start_guest_workload
    state "Keep failure" as complete_guest_step_failure
    [*] --> get_warm_resume_decision: Resume enabled
    get_warm_resume_decision --> complete_guest_step_failure: Ineligible or missing
    get_warm_resume_decision --> resolve_warm_resume_replay_plan: Eligible failure
    resolve_warm_resume_replay_plan --> complete_guest_step_failure: Unsafe replay
    resolve_warm_resume_replay_plan --> start_guest_workload: Safe starting step
    start_guest_workload --> get_warm_resume_decision: Failed, attempts remain
    start_guest_workload --> complete_guest_step_failure: Attempts exhausted
    start_guest_workload --> [*]: Passed
    complete_guest_step_failure --> [*]: Apply failure policy
```

The [replay decision](../../test/modules/Test.RecoveryContract.psm1) can
return to a preceding `loadDiskSnapshot`. Without a restore point the
runner checks that repeating the step is safe. A handler can also prove it
made no change with `stepEffect: none-proven`. A step that needs an expired
[browser session](03-data-flows.md#page-steps) still cannot resume.
The [configuration template](../../config/template/test.config.yml.template)
allows two attempts. Cycle events distinguish `warm_resume` from
`warm_resume_declined`.

### Selecting a baseline snapshot

The [website orchestration](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/website.ubuntu26.warm.yml)
illustrates a separate decision made **before** running a sequence.
Its [workload](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/workload.guest.ubuntu.server.26.k8s.website.warm.ssh.yml)
declares `requiresSnapshot.id` and a 24-hour age limit. The
[sequence runner](../../test/modules/Test.SequenceRunner.psm1) probes the
snapshot and checks its [manifest](../../test/modules/Test.SnapshotManifest.psm1)
before deciding whether to run the [baseline prerequisite](https://github.com/alissonsol/yuruna-project/blob/main/example/website/test/workload.guest.ubuntu.server.26.k8s.website.baseline.ssh.yml).

```mermaid
stateDiagram-v2
    state "Probe snapshot" as test_vm_disk_snapshot
    state "Check reuse policy" as test_snapshot_reuse_policy
    state "Save baseline" as save_disk_snapshot
    state "Load baseline" as load_disk_snapshot
    state "Reject plan" as resolve_failed
    [*] --> test_vm_disk_snapshot
    test_vm_disk_snapshot --> test_snapshot_reuse_policy: Present
    test_vm_disk_snapshot --> save_disk_snapshot: Absent
    test_vm_disk_snapshot --> resolve_failed: Three probe errors
    test_snapshot_reuse_policy --> load_disk_snapshot: Reusable
    test_snapshot_reuse_policy --> save_disk_snapshot: Stale snapshot removed
    test_snapshot_reuse_policy --> resolve_failed: Unsafe to replace
    save_disk_snapshot --> load_disk_snapshot: Baseline saved
    save_disk_snapshot --> [*]: Build failed
    load_disk_snapshot --> [*]: Restored or failed
    resolve_failed --> [*]: Stop sequence
```

A reusable snapshot skips all prerequisites. When a stale managed snapshot
can be removed under `rebuildOnMismatch`, the full chain builds a new one.
An inconclusive probe stops the plan so the build cannot overwrite a
snapshot whose presence the runner could not establish.

## Durable diagnostic preservation

With `cycle.stopOnFailure` enabled the [failure handler](../../test/modules/Test.RunnerInnerLoop.psm1)
writes `diagnostic-preserve.json` **before** collecting diagnostics and
leaves the guest available for inspection. The [outer loop](../../test/modules/Test.RunnerOuterLoop.psm1)
checks the [durable hold](../../test/modules/Test.DiagnosticPreservation.psm1)
before dispatch and again before recovery.

```mermaid
stateDiagram-v2
    state "Preserve failed VM" as set_diagnostic_vm_preservation
    state "Copy evidence" as copy_failure_artifacts_to_status_log
    state "Hold runner" as wait_diagnostic_vm_preservation
    state "Resume supervision" as invoke_runner_outer_loop
    [*] --> set_diagnostic_vm_preservation: stopOnFailure enabled
    set_diagnostic_vm_preservation --> copy_failure_artifacts_to_status_log
    copy_failure_artifacts_to_status_log --> wait_diagnostic_vm_preservation: Inner exits
    wait_diagnostic_vm_preservation --> wait_diagnostic_vm_preservation: Marker remains
    wait_diagnostic_vm_preservation --> [*]: Shutdown
    wait_diagnostic_vm_preservation --> invoke_runner_outer_loop: Operator releases
    invoke_runner_outer_loop --> [*]: Apply outcome policy
```

Removing the marker or explicitly setting `stopOnFailure` to Boolean
`false` releases the hold. An unreadable configuration, corrupt marker,
new commit or runner restart alone leaves it in place. A failed cycle
missing its marker can receive an unknown-VM hold. If that fallback write
fails, the supervisor requests shutdown. Release can still lead to normal
failure backoff.

## Pause, restart, and cancellation

The [host service](../../test/service/Invoke-HostServiceRuntime.ps1)
publishes control files. Its [start-cycle worker](../../test/modules/Invoke-StartCycleWorker.ps1)
clears pause and lab-hold controls under the host-operation lock and
signals `control.cycle-restart`. The [sequence engine](../../test/modules/Test.SequenceEngine.psm1)
checks for restart and step pause at action boundaries. The
[inner cycle](../../test/modules/Test.RunnerInnerLoop.psm1) handles the
resulting abort separately from a crash.

```mermaid
stateDiagram-v2
    state "Run sequence" as invoke_sequence
    state "Abort and finalize" as remove_guest_vm_quietly
    state "Check cycle pause" as wait_cycle_pause_flag
    state "Wait cycle delay" as wait_with_progress
    state "Honor late pause" as wait_cycle_pause_flag_after_delay
    [*] --> invoke_sequence
    invoke_sequence --> invoke_sequence: Step pause
    invoke_sequence --> remove_guest_vm_quietly: Restart or exception
    invoke_sequence --> wait_cycle_pause_flag: Ordinary completion
    invoke_sequence --> [*]: Preserve failure
    remove_guest_vm_quietly --> wait_cycle_pause_flag: Cleanup complete
    remove_guest_vm_quietly --> [*]: Crash limit
    wait_cycle_pause_flag --> wait_with_progress: Clear or resumed
    wait_cycle_pause_flag --> [*]: Shutdown
    wait_with_progress --> wait_cycle_pause_flag_after_delay: Pause during delay
    wait_with_progress --> [*]: Finished or interrupted
    wait_cycle_pause_flag_after_delay --> [*]: Resume or shutdown
```

Abort cleanup spares a preserved VM and finalizes the run at most once.
A restart interrupts the delay. A pause requested during the countdown
takes effect after it ends, so resume does not repeat the delay.
Step pauses refresh the heartbeat. A sequence [`breakpoint` action](../../test/modules/Test.SequenceHandler.psm1)
has its own deadline. A supervisor shutdown stops the active cycle tree
and ends dispatch.

## Watchdog

The [cycle worker's watchdog](../../test/modules/Test.RunnerWatchdog.psm1)
runs in a separate PowerShell job. It waits up to 180 seconds for
`inner.pid` and records the process start time to detect PID reuse.
It watches `runner.stepHeartbeat` for progress independently of the
[process heartbeat](../../test/modules/Test.RunnerHeartbeat.psm1).
The [outer loop](../../test/modules/Test.RunnerOuterLoop.psm1) defaults to
30-second polls, a 600-second preamble timeout when `runner.phase` names
a phase and a 2,700-second step timeout otherwise.

```mermaid
stateDiagram-v2
    state "Arm watchdog" as start_watchdog
    state "Monitor step heartbeat" as runner_step_heartbeat
    state "Verify inner identity" as get_watchdog_inner_identity_script
    state "Stop inner tree" as stop_yuruna_process_tree
    state "Disarm watchdog" as stop_watchdog
    [*] --> start_watchdog
    start_watchdog --> runner_step_heartbeat: PID and start time
    start_watchdog --> [*]: Report arm lapse
    runner_step_heartbeat --> stop_watchdog: Inner exited
    runner_step_heartbeat --> get_watchdog_inner_identity_script: Heartbeat stale
    get_watchdog_inner_identity_script --> runner_step_heartbeat: Inconclusive
    get_watchdog_inner_identity_script --> stop_watchdog: Identity changed
    get_watchdog_inner_identity_script --> stop_yuruna_process_tree: Identity confirmed
    stop_yuruna_process_tree --> stop_watchdog
    stop_watchdog --> [*]
```

The watchdog attempts to write `runner.watchdog-kill.json` before stopping
the inner runner and its descendants. The record names the attempt and
distinguishes `preamble_stall` from `wait_timeout`.

### Resident cycle guard

[`Invoke-OuterCycleDispatch`](../../test/modules/Test.RunnerOuterLoop.psm1)
owns the cycle worker. A fresh `runner.watchdog.lapsed` file activates its
backup step timer. Separately, the resident can enforce a working-time
ceiling even when the inner watchdog is healthy.

```mermaid
stateDiagram-v2
    state "Watch cycle worker" as invoke_outer_cycle_dispatch
    state "Guard step heartbeat" as step_outer_heartbeat_guard
    state "Record stop" as write_outer_stop_record
    state "Stop cycle tree" as stop_yuruna_process_tree
    [*] --> invoke_outer_cycle_dispatch
    invoke_outer_cycle_dispatch --> step_outer_heartbeat_guard: Watchdog lapse
    invoke_outer_cycle_dispatch --> write_outer_stop_record: Ceiling exceeded
    invoke_outer_cycle_dispatch --> [*]: Worker exited
    step_outer_heartbeat_guard --> [*]: Worker exited
    step_outer_heartbeat_guard --> write_outer_stop_record: Stall or ceiling
    write_outer_stop_record --> stop_yuruna_process_tree
    stop_yuruna_process_tree --> [*]: Outcome unrecorded
```

The ceiling defaults to 21,600 seconds. Once the worker publishes its plan,
the effective ceiling is the larger of `maxCycleSeconds` and twice the step
timeout per planned run. Zero disables that ceiling. Operator pauses, lab
holds and active breakpoints suspend its clock. The step timer continues
independently. Both guards use `runner.watchdog-kill.json` to tie a stop to
its dispatch. A ceiling stop records `cycle_killed`, while a resident
heartbeat stop retains `preamble_stall` or `wait_timeout`. Either yields
`outcome-unrecorded` for this cycle.

## Recovery and host repair

The [failure pause](../../test/modules/Test.RunnerOuterLoop.psm1) can end
on a new revision, configuration change, operator restart or timeout.
When enabled, [recovery probes](../../test/modules/Test.RecoveryProbe.psm1)
run in a [bounded child process](../../test/modules/Invoke-RecoveryProbe.ps1).
The [recovery ledger](../../test/modules/Test.RecoveryLedger.psm1) and
[action policy](../../test/modules/Test.RecoveryActions.psm1) limit early
retries by failure class.

```mermaid
stateDiagram-v2
    state "Failure pause" as failure_pause
    state "Run optional probe" as invoke_recovery_probe
    state "Check recovery budget" as invoke_recovery_action
    state "Resume supervision" as invoke_runner_outer_loop
    [*] --> failure_pause
    failure_pause --> invoke_runner_outer_loop: Trigger or timeout
    failure_pause --> invoke_recovery_probe: Probe due
    invoke_recovery_probe --> failure_pause: Unresolved or inconclusive
    invoke_recovery_probe --> invoke_recovery_action: Cleared
    invoke_recovery_action --> failure_pause: Refused or exhausted
    invoke_recovery_action --> invoke_runner_outer_loop: Applied
    invoke_runner_outer_loop --> [*]
```

The network and hypervisor probes run at five-minute intervals and the
storage probe at ten-minute intervals. Each has a three-minute deadline.
Only a completed exit zero confirms recovery.

[Host repair](../../test/lab/Invoke-HostRepair.ps1) and host updates use
a different path. The [outer gate](../../test/modules/Test.RunnerOuterLoop.psm1)
selects dispatch mode. A valid handoff admits a restricted
[preflight inner](../../test/modules/Invoke-TestRunnerInnerLoop.ps1)
to prove readiness before ordinary VM operations resume.

```mermaid
stateDiagram-v2
    state "Resolve dispatch" as resolve_outer_runner_gate_dispatch
    state "Hold dispatch" as write_outer_runner_gate_hold
    state "Handoff preflight" as invoke_yuruna_handoff_preflight
    state "Check held controls" as wait_yuruna_held_control_barrier
    state "Ordinary cycle" as invoke_runner_inner_cycle
    [*] --> resolve_outer_runner_gate_dispatch
    resolve_outer_runner_gate_dispatch --> write_outer_runner_gate_hold: Closed or unreadable
    write_outer_runner_gate_hold --> resolve_outer_runner_gate_dispatch: Recheck
    resolve_outer_runner_gate_dispatch --> invoke_yuruna_handoff_preflight: Valid handoff
    invoke_yuruna_handoff_preflight --> write_outer_runner_gate_hold: Readiness failed
    invoke_yuruna_handoff_preflight --> wait_yuruna_held_control_barrier: Verified release
    resolve_outer_runner_gate_dispatch --> wait_yuruna_held_control_barrier: Barrier pending
    resolve_outer_runner_gate_dispatch --> invoke_runner_inner_cycle: Open
    wait_yuruna_held_control_barrier --> invoke_runner_inner_cycle: Controls released
    wait_yuruna_held_control_barrier --> [*]: Shutdown or exhaustion
    invoke_runner_inner_cycle --> [*]
```

Preflight and the [held-control barrier](../../test/modules/Test.RunnerInnerLoop.psm1)
run in separate process chains. The first ordinary chain honors existing
operator pauses before mutating VMs. The [qualification table](../../test/modules/Test.HostRepairTrigger.psm1)
currently disables unattended host repair on all three providers.

## Host update

The [host service](../../test/service/Invoke-HostServiceRuntime.ps1) and
[local update command](../../test/lab/Invoke-HostUpdate.ps1) queue requests
in the [host operation journal](../../test/modules/Test.HostOperationJournal.psm1).
A [controller](../../test/lab/Invoke-HostUpdateController.ps1) claims the
request and follows the [phase table](../../test/modules/Test.HostUpdate.psm1).
The diagram groups drain with stop, source with installation, and listener
startup with runner startup.

```mermaid
stateDiagram-v2
    state "Drain and stop" as stop_runner
    state "Update source" as update_source
    state "Start services" as start_runner
    state "Restore services" as restore
    state "Retry recovery" as recover
    [*] --> stop_runner: Preflight passed
    stop_runner --> [*]: Timeout or refusal
    stop_runner --> update_source: Stopped
    update_source --> start_runner: Updated
    update_source --> restore: Update failed
    restore --> [*]: Restored
    restore --> recover: Restore failed
    start_runner --> [*]: Started or deferred
    start_runner --> recover: Start failed
    recover --> recover: Retry after backoff
    recover --> [*]: Started, released, superseded
```

A refused preflight, drain timeout or failed stop ends the request before
source changes. `full` adds installation, a Windows-only PowerShell upgrade
phase and automation enablement. The [step worker](../../test/lab/Invoke-HostUpdateStep.ps1)
starts the listener before a planned runner restart. A successful restore
after a failed update yields `failed_restored`. Recovery waits 5, then 10,
then 15 minutes between attempts until success, release or supersession.
A required Windows reboot can end the operation as `reboot_required`.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.13

[Architecture](../architecture.md) | [Design overview](README.md)
